import Foundation

/// Gallery drops that have not reached the server yet, so they continue after a quit,
/// crash or restart. Holds where each original is and leave to read it, never a copy.
/// One small file per entry: a drop of thousands must not rewrite a list for each upload.
struct UploadQueueStore: Sendable {
    struct Entry: Codable, Sendable {
        let id: UUID
        /// Files are only ever sent to the connection they were dropped for.
        let connectionID: String
        let path: String
        var bookmark: Data
        let addedAt: Date
        /// Place within its drop.
        let index: Int

        var filename: String { (path as NSString).lastPathComponent }
    }

    /// Security-scoped bookmarks need a signed, sandboxed app; tests use plain ones.
    struct Bookmarks: Sendable {
        var make: @Sendable (URL) throws -> Data
        var resolve: @Sendable (Data) throws -> (url: URL, isStale: Bool)
        /// Starts access; the caller ends it.
        var access: @Sendable (URL) -> Bool = { $0.startAccessingSecurityScopedResource() }

        static let securityScoped = Bookmarks(
            make: { try $0.bookmarkData(options: .withSecurityScope) },
            resolve: {
                var stale = false
                let url = try URL(resolvingBookmarkData: $0, options: [.withSecurityScope, .withoutUI],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                return (url, stale)
            })
    }

    let directory: URL
    var bookmarks = Bookmarks.securityScoped

    static var standard: UploadQueueStore {
        UploadQueueStore(directory: FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ImmichDesktop/UploadQueue", isDirectory: true))
    }

    /// Nil when the file cannot be remembered; it still uploads while the app runs.
    func add(_ url: URL, connectionID: String, index: Int, at date: Date) -> Entry? {
        do {
            let entry = Entry(id: UUID(), connectionID: connectionID, path: url.path,
                              bookmark: try bookmarks.make(url), addedAt: date, index: index)
            try save(entry)
            return entry
        } catch {
            fpLog.error("Upload will not survive a restart: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func save(_ entry: Entry) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(entry).write(to: file(entry.id), options: .atomic)
    }

    func remove(_ id: UUID) { try? FileManager.default.removeItem(at: file(id)) }

    /// In the order they were dropped.
    func entries() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Entry.self, from: Data(contentsOf: $0)) }
            .sorted { ($0.addedAt, $0.index) < ($1.addedAt, $1.index) }
    }

    private func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString + ".json") }
}
