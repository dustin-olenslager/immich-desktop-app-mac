import CoreServices
import Foundation
import Observation

/// Owns the watched-folder list, FSEvents streams and the hand-off to `UploadBatch`.
///
/// Only files directly inside a chosen folder are uploaded unless its subfolders are
/// included, so a Downloads folder does not pull in every unpacked archive. Files that
/// were there before are uploaded only when asked for.
@MainActor
@Observable
final class WatchedFolderBackup {
    private(set) var folders: [WatchedFolder]
    /// Folders whose bookmark no longer resolves; the user must add them again.
    private(set) var inaccessible: Set<UUID> = []
    private(set) var lastError: String?
    /// Progress of uploading files that were already there.
    private(set) var existing: [UUID: ExistingFiles] = [:]

    private final class Sink {
        let folderID: UUID
        let root: String
        let handler: @MainActor (UUID, String, [Event]) -> Void
        init(folderID: UUID, root: String, handler: @escaping @MainActor (UUID, String, [Event]) -> Void) {
            self.folderID = folderID; self.root = root; self.handler = handler
        }
    }

    private struct Event {
        let path: String
        let flags: Int

        private func has(_ flag: Int) -> Bool { flags & flag != 0 }
        /// A folder that was moved or copied in; its files get no events of their own.
        var isNewFolder: Bool {
            has(kFSEventStreamEventFlagItemIsDir)
                && (has(kFSEventStreamEventFlagItemRenamed) || has(kFSEventStreamEventFlagItemCreated))
        }
        /// Too much changed at once for single events.
        var needsScan: Bool { has(kFSEventStreamEventFlagMustScanSubDirs) }
    }

    private struct Active {
        let url: URL
        let stream: FSEventStreamRef
        let sink: Sink
        let since: Date
    }

    private struct QueuedFile {
        let folderID: UUID
        let url: URL
        let snapshot: FileSnapshot
    }

    @ObservationIgnored private let store: WatchedFolderStore
    @ObservationIgnored private let uploadBatch: UploadBatch
    @ObservationIgnored private let bookmarks: UploadQueueStore.Bookmarks
    @ObservationIgnored private var active: [UUID: Active] = [:]
    @ObservationIgnored private var tracker = StabilityTracker()
    @ObservationIgnored private var pendingFolder: [String: UUID] = [:]
    @ObservationIgnored private var queued: [QueuedFile] = []
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var pumpTask: Task<Void, Never>?
    @ObservationIgnored private var stopped = true
    @ObservationIgnored private var scans: [UUID: [Task<Void, Never>]] = [:]

    init(store: WatchedFolderStore = .standard, uploadBatch: UploadBatch,
         bookmarks: UploadQueueStore.Bookmarks = .securityScoped) {
        self.bookmarks = bookmarks
        self.store = store
        self.uploadBatch = uploadBatch
        self.folders = store.load()
    }

    // MARK: - Lifecycle

    func start() {
        stopped = false
        for folder in folders where folder.isEnabled { activate(folder) }
    }

    /// Stops watching and prevents further batches; a running batch is left alone.
    func stop() {
        stopped = true
        for id in Array(active.keys) { deactivate(id) }
        tickTask?.cancel(); tickTask = nil
        queued = []
        fpLog.info("Watched folders stopped")
    }

    // MARK: - Editing

    @discardableResult
    func add(_ url: URL, includingSubfolders: Bool = false) -> UUID? {
        guard !folders.contains(where: { $0.path == url.path }) else { return nil }
        do {
            let bookmark = try bookmarks.make(url)
            // Only files that appear from now on are backed up, unless `uploadExisting` is called.
            let folder = WatchedFolder(id: UUID(), path: url.path, bookmark: bookmark,
                                       isEnabled: true, watermark: Date(),
                                       includesSubfolders: includingSubfolders)
            folders.append(folder)
            lastError = nil
            persist()
            if stopped { start() } else { activate(folder) }
            return folder.id
        } catch {
            lastError = "Could not keep access to \(url.lastPathComponent): \(error.localizedDescription)"
            fpLog.error("Watched folder bookmark failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func setIncludesSubfolders(_ included: Bool, for id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        // Pending files are judged by the new rule; an upload of existing files starts over.
        deactivate(id)
        queued.removeAll { $0.folderID == id }
        folders[index].includesSubfolders = included
        // What lies in the subfolders now counts as existing, not new.
        if included { folders[index].watermark = Date() }
        if folders[index].existingDoneUntil != nil { folders[index].existingDoneUntil = .distantPast }
        persist()
        if !stopped, folders[index].isEnabled { activate(folders[index]) }
    }

    /// Photos and videos in the folder now, to say what `uploadExisting` would upload.
    func countExisting(in id: UUID) async -> Int {
        guard let folder = folders.first(where: { $0.id == id }), let url = active[id]?.url else { return 0 }
        let recursive = folder.includesSubfolders == true
        return await Task.detached(priority: .userInitiated) {
            FolderScanner.candidates(in: url, modifiedAfter: .distantPast, includingSubfolders: recursive).count
        }.value
    }

    /// Uploads what the folder already holds. The server skips what it has.
    func uploadExisting(in id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }), folders[index].existingDoneUntil == nil else { return }
        folders[index].existingDoneUntil = .distantPast
        persist()
        if active[id] != nil { findExisting(folders[index]) }
    }

    func stopUploadingExisting(in id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].existingDoneUntil = nil
        existing[id] = nil
        persist()
    }

    private func findExisting(_ folder: WatchedFolder) {
        guard let doneUntil = folder.existingDoneUntil else { return }
        scan(folder, modifiedAfter: doneUntil) { [weak self] found in
            guard let self, let index = self.folders.firstIndex(where: { $0.id == folder.id }),
                  self.folders[index].existingDoneUntil != nil else { return }
            if found.isEmpty {
                self.stopUploadingExisting(in: folder.id)
            } else {
                self.existing[folder.id] = ExistingFiles(found)
                self.pump()
            }
        }
    }

    /// Reads the folder off the main thread; a large tree takes a while.
    private func scan(_ folder: WatchedFolder, at url: URL? = nil, modifiedAfter date: Date,
                      then handle: @escaping @MainActor ([FolderScanner.Candidate]) -> Void) {
        guard let root = active[folder.id]?.url else { return }
        let recursive = folder.includesSubfolders == true
        scans[folder.id, default: []].append(Task {
            let work = Task.detached(priority: .utility) {
                FolderScanner.candidates(in: url ?? root, modifiedAfter: date, includingSubfolders: recursive)
            }
            let found = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { handle(found) }
        })
    }

    func remove(_ id: UUID) {
        deactivate(id)
        folders.removeAll { $0.id == id }
        inaccessible.remove(id)
        queued.removeAll { $0.folderID == id }
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[index].isEnabled = enabled
        if enabled {
            // Do not back up everything created while it was switched off.
            folders[index].watermark = Date()
            persist()
            if !stopped { activate(folders[index]) }
        } else {
            deactivate(id)
            queued.removeAll { $0.folderID == id }
            persist()
        }
    }

    // MARK: - Watching

    private func activate(_ folder: WatchedFolder) {
        guard active[folder.id] == nil else { return }
        guard let (resolved, isStale) = try? bookmarks.resolve(folder.bookmark), bookmarks.access(resolved) else {
            inaccessible.insert(folder.id)
            fpLog.error("Watched folder access lost: \(folder.displayName, privacy: .public)")
            return
        }
        inaccessible.remove(folder.id)
        if isStale, let fresh = try? bookmarks.make(resolved),
           let index = folders.firstIndex(where: { $0.id == folder.id }) {
            folders[index].bookmark = fresh
            folders[index].path = resolved.path
            persist()
        }

        // Events carry the real path; Foundation's own resolving drops a leading /private.
        let root = resolved.withUnsafeFileSystemRepresentation { path -> String? in
            guard let real = path.flatMap({ realpath($0, nil) }) else { return nil }
            defer { free(real) }
            return String(cString: real)
        } ?? resolved.path
        let sink = Sink(folderID: folder.id, root: root) { [weak self] id, root, events in
            self?.handleEvents(folderID: id, root: root, events: events)
        }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(sink).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, eventPaths, eventFlags, _ in
            guard let info else { return }
            let sink = Unmanaged<Sink>.fromOpaque(info).takeUnretainedValue()
            let paths = Unmanaged<CFArray>.fromOpaque(eventPaths).takeUnretainedValue() as? [String] ?? []
            let events = paths.prefix(count).enumerated().map { Event(path: $1, flags: Int(eventFlags[$0])) }
            MainActor.assumeIsolated { sink.handler(sink.folderID, sink.root, events) }
        }
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents
                                             | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(nil, callback, &context, [root] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               0.5, flags) else {
            resolved.stopAccessingSecurityScopedResource()
            fpLog.error("FSEventStreamCreate failed for \(folder.displayName, privacy: .public)")
            return
        }
        let since = Date()
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        active[folder.id] = Active(url: resolved, stream: stream, sink: sink, since: since)
        fpLog.info("Watching \(folder.displayName, privacy: .public)")

        scan(folder, modifiedAfter: folder.watermark) { [weak self] found in
            for candidate in found { self?.note(candidate.url.path, folderID: folder.id) }
        }
        findExisting(folder)
    }

    private func deactivate(_ id: UUID) {
        guard let entry = active.removeValue(forKey: id) else { return }
        scans.removeValue(forKey: id)?.forEach { $0.cancel() }
        existing[id] = nil
        FSEventStreamStop(entry.stream)
        FSEventStreamInvalidate(entry.stream)
        FSEventStreamRelease(entry.stream)
        entry.url.stopAccessingSecurityScopedResource()
        for (path, folderID) in pendingFolder where folderID == id {
            tracker.forget(path); pendingFolder[path] = nil
        }
        fpLog.info("Stopped watching \(entry.url.lastPathComponent, privacy: .public)")
    }

    private func handleEvents(folderID: UUID, root: String, events: [Event]) {
        guard let folder = folders.first(where: { $0.id == folderID }), let since = active[folderID]?.since else { return }
        let recursive = folder.includesSubfolders == true
        for event in events {
            if event.needsScan {
                scan(folder, modifiedAfter: folder.watermark) { [weak self] found in
                    for candidate in found { self?.note(candidate.url.path, folderID: folderID) }
                }
            } else if FolderScanner.covers(event.path, root: root, includingSubfolders: recursive),
                      FolderScanner.changed(event.path, since: since) {
                if event.isNewFolder {
                    guard recursive, FileManager.default.fileExists(atPath: event.path),
                          FolderScanner.covers(event.path + "/x", root: root, includingSubfolders: true) else { continue }
                    scan(folder, at: URL(fileURLWithPath: event.path), modifiedAfter: .distantPast) { [weak self] found in
                        for candidate in found { self?.note(candidate.url.path, folderID: folderID) }
                    }
                } else {
                    note(event.path, folderID: folderID)
                }
            }
        }
    }

    private func note(_ path: String, folderID: UUID) {
        let url = URL(fileURLWithPath: path)
        guard MediaFileFilter.qualifies(filename: url.lastPathComponent),
              let snapshot = FileSnapshot.read(url) else {
            tracker.forget(path); pendingFolder[path] = nil
            return
        }
        pendingFolder[path] = folderID
        tracker.observe(path, snapshot: snapshot, at: Date())
        startTicking()
    }

    /// Re-stat pending files once a second so growth restarts their settle timer.
    private func startTicking() {
        guard tickTask == nil else { return }
        tickTask = Task { @MainActor [weak self] in
            while let self, !self.tracker.isEmpty, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self.tick()
            }
            self?.tickTask = nil
        }
    }

    private func tick() {
        let now = Date()
        for path in tracker.pendingPaths {
            if let snapshot = FileSnapshot.read(URL(fileURLWithPath: path)) {
                tracker.observe(path, snapshot: snapshot, at: now)
            } else {
                tracker.forget(path); pendingFolder[path] = nil
            }
        }
        for ready in tracker.takeStable(at: now) {
            guard let folderID = pendingFolder.removeValue(forKey: ready.path) else { continue }
            queued.append(QueuedFile(folderID: folderID, url: URL(fileURLWithPath: ready.path),
                                     snapshot: ready.snapshot))
        }
        if !queued.isEmpty { pump() }
    }

    // MARK: - Upload hand-off

    private func pump() {
        guard pumpTask == nil else { return }
        pumpTask = Task { @MainActor [weak self] in
            while let self, !self.stopped, !self.queued.isEmpty || !self.existing.isEmpty {
                // A gallery drop or earlier batch may be running: wait, then take everything queued.
                while self.uploadBatch.isRunning, !self.stopped {
                    try? await Task.sleep(for: .seconds(2))
                }
                if self.stopped { break }
                // New files go first; what was already there can wait.
                if self.queued.isEmpty {
                    if await !self.uploadNextExisting() { try? await Task.sleep(for: .seconds(60)) }
                    continue
                }
                let files = self.queued
                self.queued = []
                let started = self.uploadBatch.start(urls: files.map(\.url), callerResumes: true)
                await self.uploadBatch.waitForCompletion()
                if !started {
                    // The batch never started (not configured or server unreachable): retry later.
                    fpLog.error("Watched folder upload could not start; retrying in 60s")
                    self.queued = files + self.queued
                    try? await Task.sleep(for: .seconds(60))
                    continue
                }
                self.finish(files)
            }
            self?.pumpTask = nil
        }
    }

    /// False when the batch could not start.
    private func uploadNextExisting() async -> Bool {
        guard let (id, files) = existing.first else { return true }
        let part = files.nextPart()
        guard uploadBatch.start(urls: part.map(\.url), callerResumes: true) else { return false }
        await uploadBatch.waitForCompletion()
        // Switched off, removed or restarted with other rules meanwhile.
        guard existing[id]?.doneCount == files.doneCount, !stopped,
              let index = folders.firstIndex(where: { $0.id == id }) else { return true }
        if uploadBatch.wasCancelled {
            if uploadBatch.keepsUnfinished { existing[id] = nil } else { stopUploadingExisting(in: id) }
            return true
        }
        let uploaded = part.filter { uploadBatch.uploadedBySource[$0.url.path] != nil }.count
        guard uploaded > 0 || !uploadBatch.failures.contains(where: \.mayBeEveryFile) else {
            // Likely the key or the server, not the files: keep the place, try at next launch.
            existing[id] = nil
            lastError = "Uploading the existing files in \(folders[index].displayName) was paused. It continues the next time the app opens."
            return true
        }
        existing[id]?.finish(part)
        folders[index].existingDoneUntil = part.last?.modified
        if existing[id]?.remaining.isEmpty == true { stopUploadingExisting(in: id) } else { persist() }
        return true
    }

    private func finish(_ files: [QueuedFile]) {
        guard !uploadBatch.wasCancelled else { return }
        for file in files { tracker.markHandled(file.url.path, snapshot: file.snapshot) }
        guard uploadBatch.failures.isEmpty else {
            fpLog.error("Watched folder batch had \(self.uploadBatch.failures.count) failures; watermark kept")
            return
        }
        var ledger = WatermarkLedger()
        for file in files { ledger.record(folderID: file.folderID, modified: file.snapshot.modified) }
        for (id, date) in ledger.newest {
            if let index = folders.firstIndex(where: { $0.id == id }), date > folders[index].watermark {
                folders[index].watermark = date
            }
        }
        persist()
        fpLog.info("Watched folder batch uploaded \(files.count) files")
    }

    private func persist() {
        do { try store.save(folders) }
        catch { fpLog.error("Saving watched folders failed: \(error.localizedDescription, privacy: .public)") }
    }
}
