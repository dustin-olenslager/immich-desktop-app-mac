import AppKit
import Foundation
import Observation
import UniformTypeIdentifiers

/// Owns only access to original sources, never copies. Gallery drops are also noted in an
/// `UploadQueueStore` until they are uploaded; other callers keep their own progress.
@MainActor
@Observable
final class UploadBatch {
    struct Failure: Identifiable {
        let id = UUID()
        let filename: String
        let message: String
        fileprivate let source: Source?
        /// Local path of the file, when known; lets a caller tell same-named files apart.
        var sourcePath: String?
        /// The server refused for a reason that would stop any file, such as a bad key.
        var mayBeEveryFile = false
        /// Set while the file would be tried again after a relaunch.
        fileprivate var entryID: UUID?
    }

    /// What the batch needs from outside, so tests can run without a server.
    struct Environment {
        var client: () -> ImmichClient? = { ImmichClient() }
        var begin: (ImmichClient) throws -> UploadActivity.Lease? = { try UploadActivity.begin(client: $0) }
        var upload: (ImmichClient, URL, Progress, Date?) async throws -> AssetUploadResult = {
            try await $0.uploadFile(at: $1, progress: $2, dateFallback: $3)
        }
        var recordCompletion: (ImmichClient, ImmichAsset) -> Void = {
            UploadActivity.recordCompletion(client: $0, asset: $1)
        }
    }

    /// What the server answered for one source file, keyed by its local path.
    struct UploadedSource {
        let asset: ImmichAsset
        let alreadyExisted: Bool
    }

    fileprivate final class Source {
        let url: URL
        /// Capture date to use when the file carries none of its own (see `uploadFile`).
        let dateFallback: Date?
        /// The note that survives a relaunch; only gallery drops have one.
        let entry: UploadQueueStore.Entry?
        /// The caller starts this file again itself after a relaunch.
        let callerResumes: Bool
        private let scoped: Bool
        /// `remember` runs once access has started: a bookmark needs it.
        init(_ url: URL, dateFallback: Date? = nil, callerResumes: Bool = false,
             remember: (URL) -> UploadQueueStore.Entry? = { _ in nil }) {
            self.url = url
            self.dateFallback = dateFallback
            self.callerResumes = callerResumes
            scoped = url.startAccessingSecurityScopedResource()
            entry = remember(url)
        }
        deinit { if scoped { url.stopAccessingSecurityScopedResource() } }
    }

    private(set) var isRunning = false
    private(set) var hasResult = false
    private(set) var failures: [Failure] = []
    private(set) var revision = 0
    private(set) var completedCount = 0
    private(set) var totalCount = 0
    private(set) var alreadyExistedCount = 0
    private(set) var currentFilename: String?
    private(set) var fractionCompleted: Double = 0
    private(set) var retrying = false
    private(set) var wasCancelled = false
    private(set) var uploadedAssets: [ImmichAsset] = []
    /// Source file to resulting asset, so callers can map their own files to Immich ids.
    private(set) var uploadedAssetsByURL: [URL: ImmichAsset] = [:]
    private(set) var uploadedBySource: [String: UploadedSource] = [:]
    private(set) var connectionID: String?

    var summary: String {
        if isRunning {
            let action = retrying ? "Retrying" : "Uploading"
            let current = currentFilename.map { " — \($0) (\(Int(fractionCompleted * 100))%)" } ?? ""
            return "\(action) \(completedCount) of \(totalCount)\(current)"
        }
        let added = completedCount - alreadyExistedCount
        let cancelled = wasCancelled ? "Uploads stopped. " : ""
        return "\(cancelled)\(added) uploaded, \(alreadyExistedCount) already in library, \(failures.count) failed."
    }

    var canRetry: Bool { !isRunning && failures.contains { $0.source != nil } }

    private var queue: [Source?] = []
    private var nextIndex = 0
    private var pendingProviders = 0
    private var pendingNames: [UUID: String] = [:]
    private var configurationVersion: Int?
    private var client: ImmichClient?
    private var lease: UploadActivity.Lease?
    private var task: Task<Void, Never>?
    private var cancelRequested = false
    /// The batch was cancelled to quit, not because the user is done with its files.
    private(set) var keepsUnfinished = false
    private var dropGeneration = UUID()
    private let store: UploadQueueStore
    private let environment: Environment
    private let createdAt = Date()
    private var hasResumed = false

    init(store: UploadQueueStore = .standard, environment: Environment = Environment()) {
        self.store = store
        self.environment = environment
    }

    /// Nothing is lost by quitting now: everything unfinished continues after a relaunch.
    var resumesAfterRelaunch: Bool {
        pendingProviders == 0 && queue.allSatisfy { $0 == nil || $0?.entry != nil || $0?.callerResumes == true }
    }

    /// Continues gallery drops an earlier run of the app did not finish. Call once, after
    /// the Finder domain is active: activation and uploads exclude each other.
    func resumeUnfinished() {
        guard !hasResumed, let current = environment.client() else { return }
        // Files dropped since launch are already queued.
        let entries = store.entries().filter { $0.addedAt < createdAt }
        guard !entries.isEmpty, prepare(filenames: []) else { return }
        hasResumed = true
        fpLog.info("Resuming \(entries.count, privacy: .public) unfinished upload(s)")
        var sources: [Source] = []
        for entry in entries {
            guard entry.connectionID == current.connectionID else {
                store.remove(entry.id)
                failures.append(Failure(filename: entry.filename,
                    message: "The connection changed. Drop the original file again.", source: nil, sourcePath: entry.path))
                continue
            }
            do {
                let (url, isStale) = try store.bookmarks.resolve(entry.bookmark)
                sources.append(Source(url) { url in
                    guard isStale, let bookmark = try? store.bookmarks.make(url) else { return entry }
                    var fresh = entry
                    fresh.bookmark = bookmark
                    try? store.save(fresh)
                    return fresh
                })
            } catch {
                failures.append(Failure(filename: entry.filename,
                    message: "The original file was not found. Reconnect its disk and reopen Immich Desktop, or drop it again.",
                    source: nil, sourcePath: entry.path, entryID: entry.id))
            }
        }
        totalCount += entries.count - sources.count
        enqueue(sources)
    }

    /// `dateFallbacks` (by local path) supply a capture date for files that have no
    /// embedded one; embedded dates always win.
    /// False when nothing was accepted, so the caller can try again later.
    @discardableResult
    func start(urls: [URL], dateFallbacks: [String: Date] = [:], callerResumes: Bool = false) -> Bool {
        guard !urls.isEmpty else { return false }
        let sources = urls.filter(\.isFileURL).map {
            Source($0, dateFallback: dateFallbacks[$0.path], callerResumes: callerResumes)
        }
        guard prepare(filenames: urls.map(\.lastPathComponent)) else { return false }
        failures += urls.filter { !$0.isFileURL }.map {
            Failure(filename: $0.lastPathComponent,
                    message: "Only local files can be uploaded. Drop the original file again.", source: nil)
        }
        enqueue(sources)
        return true
    }

    /// Reserve the connection before resolving providers. Start security-scoped
    /// access in each provider callback, before its temporary grant can disappear.
    @discardableResult
    func start(providers: [NSItemProvider]) -> Bool {
        let providers = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !providers.isEmpty, prepare(filenames: providers.map { $0.suggestedName ?? "Dropped file" }) else {
            return false
        }
        totalCount += providers.count
        pendingProviders += providers.count
        let generation = dropGeneration
        let (store, connectionID, droppedAt) = (store, connectionID, Date())
        for (index, provider) in providers.enumerated() {
            let name = provider.suggestedName ?? "Dropped file"
            let providerID = UUID()
            pendingNames[providerID] = name
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                let url: URL?
                if let value = item as? URL { url = value }
                else if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
                else if let string = item as? String { url = URL(string: string) }
                else { url = nil }
                let source = url.flatMap {
                    $0.isFileURL ? Source($0, remember: { url in
                        connectionID.flatMap { store.add(url, connectionID: $0, index: index, at: droppedAt) }
                    }) : nil
                }
                let message = error?.localizedDescription ?? "Source unavailable. Drop the original file again."
                Task { @MainActor in
                    guard generation == self.dropGeneration else { return }
                    guard !self.cancelRequested else { return }
                    self.pendingProviders -= 1
                    self.pendingNames.removeValue(forKey: providerID)
                    if let source { self.queue.append(source) }
                    else { self.failures.append(Failure(filename: name, message: message, source: nil)) }
                }
            }
        }
        return true
    }

    /// Stopping is a decision, so nothing comes back later. Quitting keeps unfinished
    /// gallery drops for the next launch.
    func cancel(keepingUnfinished: Bool = false) {
        guard isRunning else { return }
        keepsUnfinished = keepingUnfinished
        cancelRequested = true
        task?.cancel()
    }

    func waitForCompletion() async { await task?.value }

    func retryFailures() {
        guard canRetry else { return }
        guard let current = environment.client(), current.connectionID == connectionID,
              current.configurationVersion == configurationVersion else {
            failures = failures.map {
                Failure(filename: $0.filename,
                        message: "The connection changed. Drop the original file again.", source: nil)
            }
            return
        }
        let sources = failures.compactMap(\.source)
        // Unavailable sources are intentionally not retried; retain their explanation.
        let unavailable = failures.filter { $0.source == nil }
        guard prepare(filenames: sources.map { $0.url.lastPathComponent },
                      expectedConnectionID: connectionID,
                      expectedConfigurationVersion: configurationVersion) else { return }
        failures = unavailable
        // A stopped batch forgot its files; they matter again now.
        for entry in sources.compactMap(\.entry) { try? store.save(entry) }
        enqueue(sources)
    }

    /// `forgettingFailures` is the user's word that the failed files need no other try.
    func dismissResult(forgettingFailures: Bool = false) {
        guard !isRunning else { return }
        if forgettingFailures { failures.compactMap(\.entryID).forEach(store.remove) }
        failures = []
        hasResult = false
        queue = []
    }

    private func prepare(filenames: [String], expectedConnectionID: String? = nil,
                         expectedConfigurationVersion: Int? = nil) -> Bool {
        if isRunning {
            // A cancellation has a short settling interval. Do not silently accept
            // a drop whose sources would immediately be discarded.
            return !cancelRequested
        }
        do {
            guard let snapshot = environment.client() else { throw URLError(.userAuthenticationRequired) }
            let lease = try environment.begin(snapshot)
            if let expectedConnectionID,
               snapshot.connectionID != expectedConnectionID || snapshot.configurationVersion != expectedConfigurationVersion {
                lease?.finish()
                throw UploadActivity.ActivityError.connectionChanged
            }
            self.client = snapshot
            self.connectionID = snapshot.connectionID
            self.configurationVersion = snapshot.configurationVersion
            self.lease = lease
        } catch {
            failures += filenames.map { Failure(filename: $0, message: error.localizedDescription, source: nil) }
            hasResult = true
            return false
        }
        failures = []
        uploadedAssets = []
        uploadedAssetsByURL = [:]
        uploadedBySource = [:]
        queue = []
        nextIndex = 0
        pendingProviders = 0
        dropGeneration = UUID()
        pendingNames = [:]
        totalCount = 0
        completedCount = 0
        alreadyExistedCount = 0
        wasCancelled = false
        cancelRequested = false
        keepsUnfinished = false
        hasResult = false
        isRunning = true
        task = Task { await self.run() }
        return true
    }

    private func enqueue(_ sources: [Source]) {
        totalCount += sources.count
        queue.append(contentsOf: sources.map(Optional.some))
    }

    private func run() async {
        guard let client else { return }
        while !cancelRequested {
            guard nextIndex < queue.count else {
                if pendingProviders == 0 { break }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
                continue
            }
            guard let source = queue[nextIndex] else { nextIndex += 1; continue }
            nextIndex += 1
            currentFilename = source.url.lastPathComponent
            var attempt = 0
            var sourceCompleted = false
            while !cancelRequested {
                let progress = Progress(totalUnitCount: 1)
                fractionCompleted = 0
                let observer = Task { @MainActor in
                    while !Task.isCancelled {
                        self.fractionCompleted = progress.fractionCompleted
                        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                    }
                }
                do {
                    let result = try await environment.upload(client, source.url, progress, source.dateFallback)
                    observer.cancel()
                    sourceCompleted = true
                    completedCount += 1
                    if result.alreadyExisted { alreadyExistedCount += 1 }
                    uploadedAssets.append(result.asset)
                    uploadedAssetsByURL[source.url] = result.asset
                    uploadedBySource[source.url.path] = UploadedSource(asset: result.asset,
                                                                       alreadyExisted: result.alreadyExisted)
                    environment.recordCompletion(client, result.asset)
                    if let entry = source.entry { store.remove(entry.id) }
                    revision += 1
                    break
                } catch {
                    observer.cancel()
                    if cancelRequested || Task.isCancelled { break }
                    if ImmichClient.isTransientUploadError(error) {
                        retrying = true
                        let delay = min(30, 1 << min(attempt, 5))
                        attempt = min(attempt + 1, 5)
                        do { try await Task.sleep(for: .seconds(delay)) }
                        catch { break }
                        retrying = false
                        continue
                    }
                    let unavailable: Bool
                    if case AssetUploadError.sourceUnavailable = error { unavailable = true }
                    else { unavailable = !FileManager.default.isReadableFile(atPath: source.url.path) }
                    // The answer for these cannot change; anything else is worth another try.
                    var entryID = source.entry?.id
                    switch error {
                    case AssetUploadError.unsupportedFile, AssetUploadError.trashedDuplicate:
                        entryID.map(store.remove)
                        entryID = nil
                    default: break
                    }
                    var isGeneral = false
                    if case AssetUploadError.rejected(let code, _) = error { isGeneral = [401, 403, 404].contains(code) }
                    failures.append(Failure(filename: source.url.lastPathComponent,
                        message: unavailable ? "Source unavailable. Drop the original file again." : error.localizedDescription,
                        source: unavailable ? nil : source, sourcePath: source.url.path,
                        mayBeEveryFile: isGeneral, entryID: entryID))
                    break
                }
            }
            // Release successful grants immediately; failed sources alone retain
            // access for explicit retry, without shifting all remaining entries.
            if !cancelRequested || sourceCompleted {
                queue[nextIndex - 1] = nil
            }
        }
        wasCancelled = cancelRequested
        if cancelRequested {
            for name in pendingNames.values {
                failures.append(Failure(filename: name,
                    message: "Source access was cancelled. Drop the original file again.", source: nil))
            }
            // Includes the uncertain active source, which is safe to retry through
            // the client's checksum handling. Never remove any original.
            for source in queue.compactMap({ $0 }) {
                if !keepsUnfinished, let entry = source.entry { store.remove(entry.id) }
                failures.append(Failure(filename: source.url.lastPathComponent,
                    message: "Not completed. Retry this file, or drop it again if unavailable.", source: source,
                    sourcePath: source.url.path))
            }
        }
        queue = []
        dropGeneration = UUID()
        pendingProviders = 0
        pendingNames = [:]
        nextIndex = 0
        currentFilename = nil
        retrying = false
        lease?.finish()
        lease = nil
        self.client = nil
        isRunning = false
        hasResult = true
        task = nil
    }
}
