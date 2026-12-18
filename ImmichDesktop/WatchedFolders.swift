import Foundation
import UniformTypeIdentifiers

/// A user-chosen folder whose new media is uploaded automatically.
struct WatchedFolder: Codable, Identifiable, Equatable {
    let id: UUID
    /// Display only; access always goes through `bookmark`.
    var path: String
    var bookmark: Data
    var isEnabled: Bool
    /// Files modified after this moment still need uploading. Advances only after
    /// a fully successful batch, so a failed or interrupted batch is retried on
    /// the next launch (the server dedupes anything that did get through).
    var watermark: Date
    /// Optional so folders saved by earlier versions still load.
    var includesSubfolders: Bool? = nil
    /// Set while files that were already there are being uploaded: everything modified
    /// up to this moment is done, and the rest continues after a relaunch.
    var existingDoneUntil: Date? = nil

    var displayName: String { URL(fileURLWithPath: path).lastPathComponent }
}

/// App-only persistence for watched folders.
///
/// Kept out of `AppConfig` on purpose: security-scoped app-scope bookmarks are only
/// valid in the process that made them, so the File Provider extension can never use
/// them, and watermarks are rewritten after every batch. `AppConfig`'s JSON is a
/// read-modify-write file shared with the extension, which would invite races.
struct WatchedFolderStore {
    private struct Stored: Codable { var folders: [WatchedFolder] = [] }

    let fileURL: URL

    static var standard: WatchedFolderStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return WatchedFolderStore(fileURL: base
            .appendingPathComponent("ImmichDesktop", isDirectory: true)
            .appendingPathComponent("watched-folders.json"))
    }

    func load() -> [WatchedFolder] {
        guard let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return [] }
        return stored.folders
    }

    func save(_ folders: [WatchedFolder]) throws {
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(Stored(folders: folders))
        try data.write(to: fileURL, options: .atomic)
    }
}

struct FileSnapshot: Equatable {
    var size: Int64
    var modified: Date

    /// Nil unless `url` is a regular, non-package file.
    static func read(_ url: URL) -> FileSnapshot? {
        guard let values = try? url.resourceValues(forKeys: [
            .isRegularFileKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true, values.isPackage != true,
              let size = values.fileSize, let modified = values.contentModificationDate
        else { return nil }
        return FileSnapshot(size: Int64(size), modified: modified)
    }
}

enum MediaFileFilter {
    /// Hidden files and non-image/non-video types never qualify. Audio-only files
    /// are excluded because Immich does not accept them.
    static func qualifies(filename: String) -> Bool {
        guard !filename.hasPrefix("."),
              let type = UTType(filenameExtension: (filename as NSString).pathExtension.lowercased())
        else { return false }
        return type.conforms(to: .image) || type.conforms(to: .movie)
    }
}

/// Finds the media in a watched folder, oldest change first.
enum FolderScanner {
    struct Candidate: Equatable, Sendable {
        let url: URL
        let modified: Date
    }

    /// Hidden items, linked folders and packages such as a Photos library are skipped.
    static func candidates(in folder: URL, modifiedAfter watermark: Date,
                           includingSubfolders: Bool = false) -> [Candidate] {
        var options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
        if !includingSubfolders { options.insert(.skipsSubdirectoryDescendants) }
        guard let entries = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: options, errorHandler: { _, _ in true }) else { return [] }
        var found: [Candidate] = []
        for case let url as URL in entries {
            if Task.isCancelled { break }
            guard MediaFileFilter.qualifies(filename: url.lastPathComponent),
                  let snapshot = FileSnapshot.read(url), snapshot.modified > watermark else { continue }
            found.append(Candidate(url: url, modified: snapshot.modified))
        }
        return found.sorted { $0.modified < $1.modified }
    }

    /// Events may tell of changes from just before watching began, and keep calling a
    /// folder new long after it was made. Arriving in its folder counts as a change.
    static func changed(_ path: String, since date: Date) -> Bool {
        guard let values = try? URL(fileURLWithPath: path).resourceValues(forKeys: [
            .isDirectoryKey, .contentModificationDateKey, .addedToDirectoryDateKey]) else { return true }
        guard let added = values.addedToDirectoryDate else { return true }
        // A folder is modified whenever anything in it is; that does not make it new.
        let modified = values.isDirectory == true ? nil : values.contentModificationDate
        return max(added, modified ?? added) >= date
    }

    /// Whether a changed path belongs to the watched folder, by the same rules as a scan.
    static func covers(_ path: String, root: String, includingSubfolders: Bool) -> Bool {
        guard path.hasPrefix(root + "/") else { return false }
        let parts = path.dropFirst(root.count + 1).split(separator: "/")
        guard !parts.isEmpty, includingSubfolders || parts.count == 1,
              !parts.contains(where: { $0.hasPrefix(".") }) else { return false }
        var folder = URL(fileURLWithPath: root)
        for part in parts.dropLast() {
            folder.appendPathComponent(String(part))
            let values = try? folder.resourceValues(forKeys: [.isPackageKey, .isSymbolicLinkKey])
            if values?.isPackage == true || values?.isSymbolicLink == true { return false }
        }
        return true
    }
}

/// Files that were in a folder before it was watched, uploaded a part at a time.
struct ExistingFiles {
    static let partSize = 200

    private(set) var remaining: ArraySlice<FolderScanner.Candidate>
    let total: Int
    var doneCount: Int { total - remaining.count }

    init(_ candidates: [FolderScanner.Candidate]) {
        remaining = candidates[...]
        total = candidates.count
    }

    /// Ends where the modification date changes: progress is remembered as a date, so
    /// files sharing one must not be split.
    func nextPart(size: Int = partSize) -> ArraySlice<FolderScanner.Candidate> {
        guard remaining.count > size else { return remaining }
        var end = remaining.startIndex + size
        while end < remaining.endIndex, remaining[end].modified == remaining[end - 1].modified { end += 1 }
        return remaining[..<end]
    }

    mutating func finish(_ part: ArraySlice<FolderScanner.Candidate>) { remaining = remaining[part.endIndex...] }
}

/// Debounce state: a file is released only after its size and modification date
/// have stayed unchanged for `settle` seconds, so partial writes are never uploaded.
struct StabilityTracker {
    private struct Entry {
        var snapshot: FileSnapshot
        var since: Date
    }

    let settle: TimeInterval
    private var entries: [String: Entry] = [:]
    private var handled: [String: FileSnapshot] = [:]

    init(settle: TimeInterval = 2) { self.settle = settle }

    var pendingPaths: [String] { Array(entries.keys) }
    var isEmpty: Bool { entries.isEmpty }

    mutating func observe(_ path: String, snapshot: FileSnapshot, at now: Date) {
        if handled[path] == snapshot { return }
        if let entry = entries[path], entry.snapshot == snapshot { return }
        entries[path] = Entry(snapshot: snapshot, since: now)
    }

    /// File vanished or is no longer eligible.
    mutating func forget(_ path: String) { entries[path] = nil }

    /// Removes and returns the paths whose snapshot has been stable long enough.
    mutating func takeStable(at now: Date) -> [(path: String, snapshot: FileSnapshot)] {
        let ready = entries.filter { now.timeIntervalSince($0.value.since) >= settle }
        for key in ready.keys { entries[key] = nil }
        return ready.map { ($0.key, $0.value.snapshot) }.sorted { $0.path < $1.path }
    }

    /// Prevents the same unchanged file from being queued again (a later edit still is).
    mutating func markHandled(_ path: String, snapshot: FileSnapshot) { handled[path] = snapshot }
}

/// Which watermark each folder may advance to once a batch fully succeeds.
struct WatermarkLedger {
    private(set) var newest: [UUID: Date] = [:]

    mutating func record(folderID: UUID, modified: Date) {
        newest[folderID] = max(newest[folderID] ?? .distantPast, modified)
    }
}
