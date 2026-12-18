import FileProvider
import Foundation

/// Connection-scoped metadata in SQLite. One atomic transaction contains receipts,
/// occurrences, cache generations and changes, so a receipt is never committed ahead
/// of its deletions. Each operation writes only its own rows: large libraries have
/// hundreds of thousands, and Finder waits for the write before it opens a file.
actor AssetMetadataCache {
    private static let registryLock = NSLock()
    private static var registry: [String: AssetMetadataCache] = [:]

    static func shared(for client: ImmichClient) -> AssetMetadataCache {
        registryLock.withLock {
            let key = "\(client.connectionID):\(client.configurationVersion)"
            if let cache = registry[key] { return cache }
            let cache = AssetMetadataCache(connectionID: client.connectionID,
                                           configurationVersion: client.configurationVersion)
            registry[key] = cache
            return cache
        }
    }

    struct CachedSnapshot: Codable {
        let generation: String
        let createdAt: Date
        let assets: [ImmichAsset]
    }

    struct CachedUpdate {
        let parent: NSFileProviderItemIdentifier
        let asset: ImmichAsset
    }

    struct ChangeBatch {
        let updates: [CachedUpdate]
        let folderUpdates: [FileProviderItem]
        let deletedIdentifiers: [NSFileProviderItemIdentifier]
        let anchor: Int64
        let moreComing: Bool
        let anchorExpired: Bool
    }

    struct WorkingSetPage {
        let items: [FileProviderItem]
        /// Position to resume from, or nil after the last page.
        let nextCursor: Int64?
    }

    /// The single JSON file used before SQLite; decoded once to import it.
    /// Its unfinished enumerations are deliberately not read.
    private struct LegacyState: Decodable {
        struct Occurrence: Decodable {
            let parent: String
            let asset: ImmichAsset
        }

        struct Change: Decodable {
            let sequence: Int64
            let parent: String
            let asset: ImmichAsset?
            let deleted: String?
            let folder: String?
        }

        let epoch: String
        let receipts: Set<UUID>
        let deletedAssetIDs: Set<String>
        let snapshots: [String: CachedSnapshot]
        let occurrences: [String: Occurrence]
        let containers: Set<String>
        let changes: [Change]
        let sequence: Int64
        let lastDeletionSequence: Int64
        let pendingSignals: Set<String>
        let uploadRevision: String?
        let uploadHierarchyRevision: String?
        let appliedUploadAssetIDs: Set<String>?
    }

    /// An enumeration still being paged in. A restarted extension answers its next
    /// page with `pageExpired`, and the system starts that enumeration again.
    private struct Draft {
        let epoch: String
        var assets: [ImmichAsset] = []
        var known: Set<String> = []
        var touchedAt = Date()
    }

    private struct SnapshotKey: Hashable {
        let container: String
        let generation: String
    }

    enum Membership: String {
        case receipt, deletedAsset, container, pendingSignal, appliedUpload
        /// Folders whose contents Finder has asked for.
        case opened
    }

    enum Setting: String {
        case epoch, sequence, lastDeletionSequence, uploadRevision, uploadHierarchyRevision, syncedUntil
    }

    private static let schema = """
        CREATE TABLE IF NOT EXISTS settings (
            name TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS members (
            kind TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (kind, value)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS occurrences (
            position INTEGER PRIMARY KEY AUTOINCREMENT, identifier TEXT NOT NULL UNIQUE,
            parent TEXT NOT NULL, asset_id TEXT NOT NULL, asset BLOB NOT NULL);
        CREATE INDEX IF NOT EXISTS occurrences_parent ON occurrences (parent);
        CREATE INDEX IF NOT EXISTS occurrences_asset ON occurrences (asset_id);
        CREATE TABLE IF NOT EXISTS changes (
            sequence INTEGER PRIMARY KEY, parent TEXT NOT NULL, asset_id TEXT,
            asset BLOB, deleted TEXT, folder TEXT);
        CREATE INDEX IF NOT EXISTS changes_parent ON changes (parent, sequence);
        CREATE INDEX IF NOT EXISTS changes_asset ON changes (asset_id);
        CREATE TABLE IF NOT EXISTS snapshots (
            container TEXT PRIMARY KEY, generation TEXT NOT NULL, created_at TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS snapshot_assets (
            container TEXT NOT NULL, position INTEGER NOT NULL, asset_id TEXT NOT NULL,
            asset BLOB NOT NULL, PRIMARY KEY (container, position)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS snapshot_assets_asset ON snapshot_assets (container, asset_id);
        CREATE TABLE IF NOT EXISTS folder_names (
            container TEXT PRIMARY KEY, name TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sync_marks (
            container TEXT PRIMARY KEY, mark TEXT NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS sync_jobs (
            position INTEGER PRIMARY KEY AUTOINCREMENT, container TEXT NOT NULL UNIQUE,
            page INTEGER NOT NULL, taken_before TEXT, mark TEXT);
        CREATE TABLE IF NOT EXISTS sync_seen (
            container TEXT NOT NULL, asset_id TEXT NOT NULL,
            PRIMARY KEY (container, asset_id)) WITHOUT ROWID;
        """

    private static let maximumChanges = 200_000
    private static let retainedChanges = 100_000
    private static let draftLifetime: TimeInterval = 30 * 60
    private static let maximumDecodedSnapshots = 4

    @TaskLocal private static var requestEpoch: String?
    private let connectionID: String
    private let configurationVersion: Int
    private let directory: URL?
    private let legacyDirectory: URL?
    private let isCurrentConnection: @Sendable () -> Bool
    private let uploadRevision: @Sendable () -> String
    private let signal: @Sendable (String) async throws -> Void
    private let journal: DeletionJournal
    private var openDatabase: SQLiteDatabase?
    private var drafts: [SnapshotKey: Draft] = [:]
    /// Paging a snapshot reads it once per page; most recently used last.
    private var decodedSnapshots: [(key: SnapshotKey, snapshot: CachedSnapshot)] = []

    /// Sorted keys make equal Assets equal bytes, so a comparison needs no decoding.
    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }()
    private let decoder = JSONDecoder()

    /// Explicit storage and journal seams permit isolated crash/restart scenarios.
    init(connectionID: String, configurationVersion: Int,
         directory: URL? = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: AppConfig.appGroup),
         journal: DeletionJournal = DeletionJournal(),
         isCurrentConnection: (@Sendable () -> Bool)? = nil,
         uploadRevision: @escaping @Sendable () -> String = { UploadActivity.revision },
         signal: (@Sendable (String) async throws -> Void)? = nil) {
        self.connectionID = connectionID
        self.configurationVersion = configurationVersion
        self.directory = directory?.appendingPathComponent(
            "file-provider-deletions-v2/\(connectionID)/\(configurationVersion)",
            isDirectory: true)
        self.legacyDirectory = directory?.appendingPathComponent("file-provider-metadata-v1", isDirectory: true)
        self.isCurrentConnection = isCurrentConnection ?? {
            guard let client = ImmichClient() else { return false }
            return client.connectionID == connectionID && client.configurationVersion == configurationVersion
        }
        self.uploadRevision = uploadRevision
        self.signal = signal ?? { raw in
            let domain = NSFileProviderDomain(
                identifier: NSFileProviderDomainIdentifier(rawValue: AppConfig.domainIdentifier),
                displayName: AppConfig.domainDisplayName)
            guard let manager = NSFileProviderManager(for: domain) else {
                throw CocoaError(.fileNoSuchFile)
            }
            try await manager.signalEnumerator(for: NSFileProviderItemIdentifier(rawValue: raw))
        }
        self.journal = journal
    }

    nonisolated func withRequest<T>(
        _ operation: () async throws -> T
    ) async throws -> T {
        try await signalPendingChanges()
        let epoch = try await reconcile()
        do {
            let result = try await Self.$requestEpoch.withValue(epoch, operation: operation)
            await flushSignalsAfterRequest()
            return result
        } catch {
            await flushSignalsAfterRequest()
            throw error
        }
    }

    /// Callback data was already durably recorded. A later wake/receipt failure
    /// must not invoke that callback twice; retain the pending work and log it.
    private func flushSignalsAfterRequest() async {
        do { try await signalPendingChanges() }
        catch { fpLog.error("Finder deletion propagation remains pending: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: - Consistency

    /// Every entry point rereads the immutable app journal. Old network requests
    /// fail rather than publishing a page (or local draft) across a deletion fence.
    func checkedDatabase() throws -> SQLiteDatabase {
        let epoch = try reconcile()
        guard Self.requestEpoch == epoch else {
            throw NSFileProviderError(.pageExpired)
        }
        return try database()
    }

    private func database() throws -> SQLiteDatabase {
        if let openDatabase { return openDatabase }
        guard let directory else { throw CocoaError(.fileNoSuchFile) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try SQLiteDatabase(url: directory.appendingPathComponent("metadata.sqlite"))
        try db.execute(Self.schema)
        let legacyURL = directory.appendingPathComponent("state.json")
        try db.transaction {
            guard try setting(.epoch, in: db) == nil else { return }
            if FileManager.default.fileExists(atPath: legacyURL.path) {
                try importState(at: legacyURL, into: db)
            } else {
                try set(.epoch, UUID().uuidString, in: db)
                try importLegacyOccurrences(into: db)
            }
        }
        if FileManager.default.fileExists(atPath: legacyURL.path) {
            do { try FileManager.default.removeItem(at: legacyURL) }
            catch { fpLog.error("Imported Finder metadata was not removed: \(error.localizedDescription, privacy: .public)") }
        }
        openDatabase = db
        return db
    }

    @discardableResult
    private func reconcile() throws -> String {
        guard isCurrentConnection() else {
            throw NSFileProviderError(.notAuthenticated)
        }
        let db = try database()
        let revision = uploadRevision()
        let storedRevision = try setting(.uploadRevision, in: db)
        if storedRevision != revision {
            try db.transaction {
                try set(.uploadRevision, revision, in: db)
                if storedRevision == nil && revision.isEmpty { return }
                try invalidateStructure(in: db)
                try insert(.pendingSignal, [ItemID.timeline.rawValue], in: db)
            }
        }
        let records = try journal.confirmedDeletions(connectionID: connectionID)
        let pending = try records.filter { try !contains(.receipt, $0.id.uuidString, in: db) }
        if !pending.isEmpty {
            try db.transaction {
                for assetID in Set(pending.map(\.assetID)) {
                    try db.run("DELETE FROM changes WHERE asset_id = ?", [.text(assetID)])
                    let occurrences = try db.query(
                        "SELECT identifier, parent FROM occurrences WHERE asset_id = ?", [.text(assetID)]
                    ) { ($0.text(0)!, $0.text(1)!) }
                    for (raw, parent) in occurrences {
                        try removeOccurrence(raw, parent: parent, in: db)
                    }
                    try insert(.deletedAsset, [assetID], in: db)
                }
                try insert(.receipt, pending.map(\.id.uuidString), in: db)
                // Invalidate every generation: deletion shifts server page boundaries and
                // can change grouping at the threshold even in an unfinished enumeration.
                try invalidateStructure(in: db)
            }
        }
        guard let epoch = try setting(.epoch, in: db) else { throw CocoaError(.fileReadCorruptFile) }
        return epoch
    }

    /// Structural invalidation fence, needed even with no known files.
    private func invalidateStructure(in db: SQLiteDatabase) throws {
        try db.run("DELETE FROM snapshots")
        try db.run("DELETE FROM snapshot_assets")
        try set(.epoch, UUID().uuidString, in: db)
        try set(.lastDeletionSequence, String(try nextSequence(in: db)), in: db)
        try db.run("INSERT OR IGNORE INTO members SELECT ?, value FROM members WHERE kind = ?",
                   [.text(Membership.pendingSignal.rawValue), .text(Membership.container.rawValue)])
        try insert(.pendingSignal, [
            NSFileProviderItemIdentifier.workingSet.rawValue,
            NSFileProviderItemIdentifier.rootContainer.rawValue
        ], in: db)
    }

    // MARK: - Imports

    private func importState(at url: URL, into db: SQLiteDatabase) throws {
        let startedAt = Date()
        let state = try decoder.decode(LegacyState.self, from: Data(contentsOf: url, options: .mappedIfSafe))
        try set(.epoch, state.epoch, in: db)
        try set(.sequence, String(state.sequence), in: db)
        try set(.lastDeletionSequence, String(state.lastDeletionSequence), in: db)
        if let revision = state.uploadRevision { try set(.uploadRevision, revision, in: db) }
        if let revision = state.uploadHierarchyRevision {
            try set(.uploadHierarchyRevision, revision, in: db)
        }
        try insert(.receipt, state.receipts.map(\.uuidString), in: db)
        try insert(.deletedAsset, state.deletedAssetIDs, in: db)
        try insert(.container, state.containers, in: db)
        try insert(.pendingSignal, state.pendingSignals, in: db)
        try insert(.appliedUpload, state.appliedUploadAssetIDs ?? [], in: db)
        for (raw, occurrence) in state.occurrences {
            try saveOccurrence(raw, parent: occurrence.parent, assetID: occurrence.asset.id,
                               asset: encoder.encode(occurrence.asset), in: db)
        }
        for change in state.changes {
            try insertChange(change.sequence, parent: change.parent, assetID: change.asset?.id,
                             asset: change.asset.map { try encoder.encode($0) },
                             deleted: change.deleted, folder: change.folder, in: db)
        }
        for (container, snapshot) in state.snapshots {
            try saveSnapshot(snapshot, for: container, in: db)
        }
        fpLog.info("imported Finder metadata: \(state.occurrences.count, privacy: .public) item(s) in \(Date().timeIntervalSince(startedAt), format: .fixed(precision: 1), privacy: .public)s")
    }

    /// v1 had no reverse index. Import both complete snapshots and interrupted
    /// drafts, conservatively expanding every possible grouped projection.
    /// Only the current configuration may be attributed to this connection.
    private func importLegacyOccurrences(into db: SQLiteDatabase) throws {
        struct LegacySnapshot: Decodable {
            let configurationVersion: Int
            let containerRawValue: String
            let assets: [ImmichAsset]
        }
        guard let legacyDirectory,
              FileManager.default.fileExists(atPath: legacyDirectory.path) else { return }
        for url in try FileManager.default.contentsOfDirectory(
            at: legacyDirectory, includingPropertiesForKeys: nil) {
            guard url.lastPathComponent.hasSuffix(".snapshot.json")
                || url.lastPathComponent.hasSuffix(".draft.json") else { continue }
            let legacy = try decoder.decode(LegacySnapshot.self, from: Data(contentsOf: url))
            guard legacy.configurationVersion == configurationVersion else { continue }
            let base = NSFileProviderItemIdentifier(rawValue: legacy.containerRawValue)
            let kind = ItemID(base).kind
            for asset in legacy.assets {
                var parents = [base]
                if kind == .album || kind == .person || kind == .city {
                    let month = ItemEnumerator.monthKey(for: asset)
                    let year = month == "unknown" ? "unknown" : String(month.prefix(4))
                    parents.append(year == "unknown"
                        ? ItemID.groupedYear(base: base, year: year)
                        : ItemID.groupedMonth(base: base, month: month))
                }
                let data = try encoder.encode(asset)
                for parent in parents {
                    try saveOccurrence(ItemID.asset(asset.id, parent: parent).rawValue,
                                       parent: parent.rawValue, assetID: asset.id, asset: data, in: db)
                    try rememberContainer(parent, in: db)
                }
            }
        }
    }

    // MARK: - Requests

    /// Signal receipts are independent of deletion receipts. Failed signals remain
    /// durable and are retried on the next provider entry, including after restart.
    func signalPendingChanges() async throws {
        let epoch = try reconcile()
        let db = try database()
        let pending = try members(.pendingSignal, in: db)
        guard !pending.isEmpty else { return }
        let sequence = try self.sequence(in: db)
        for raw in pending {
            do {
                try await signal(raw)
            } catch {
                fpLog.error("deletion signal pending for \(raw, privacy: .public): \(error.localizedDescription, privacy: .public)")
                continue
            }
            // A new deletion during the await needs its own signal.
            if try reconcile() == epoch, try self.sequence(in: db) == sequence {
                try remove(.pendingSignal, raw, in: db)
            }
        }
    }

    func validateRequest() throws { _ = try checkedDatabase() }

    func needsActiveVerification(assetID: String) throws -> Bool {
        try contains(.deletedAsset, assetID, in: checkedDatabase())
    }

    func freshSnapshot(for container: NSFileProviderItemIdentifier,
                       configurationVersion: Int, maximumAge: TimeInterval) throws -> CachedSnapshot? {
        guard let (generation, createdAt) = try snapshotHeader(for: container.rawValue, in: checkedDatabase()),
              Date().timeIntervalSince(createdAt) <= maximumAge else { return nil }
        return try loadSnapshot(for: container.rawValue, generation: generation, createdAt: createdAt)
    }

    func snapshot(for container: NSFileProviderItemIdentifier, generation: String,
                  configurationVersion: Int) throws -> CachedSnapshot? {
        guard let header = try snapshotHeader(for: container.rawValue, in: checkedDatabase()),
              header.generation == generation else { return nil }
        return try loadSnapshot(for: container.rawValue, generation: generation, createdAt: header.createdAt)
    }

    func asset(id: String, parent: NSFileProviderItemIdentifier,
               configurationVersion: Int) throws -> ImmichAsset? {
        try checkedDatabase().first(
            "SELECT asset FROM snapshot_assets WHERE container = ? AND asset_id = ? LIMIT 1",
            [.text(parent.rawValue), .text(id)]
        ) { try decodeAsset($0.blob(0)) }
    }

    func append(_ assets: [ImmichAsset], pageNumber: Int, finalPage: Bool,
                for container: NSFileProviderItemIdentifier, generation: String,
                configurationVersion: Int) throws {
        let epoch = try reconcile()
        _ = try checkedDatabase()
        let key = SnapshotKey(container: container.rawValue, generation: generation)
        let expiry = Date().addingTimeInterval(-Self.draftLifetime)
        drafts = drafts.filter { $0.value.epoch == epoch && $0.value.touchedAt > expiry }
        if pageNumber == 1 { drafts[key] = Draft(epoch: epoch) }
        guard drafts[key] != nil else { throw NSFileProviderError(.pageExpired) }
        for asset in assets where drafts[key]!.known.insert(asset.id).inserted {
            drafts[key]!.assets.append(asset)
        }
        drafts[key]!.touchedAt = Date()
        if finalPage {
            try publish(drafts[key]!.assets, for: container, generation: generation,
                        configurationVersion: configurationVersion)
            drafts.removeValue(forKey: key)
        }
    }

    func publish(_ assets: [ImmichAsset], for container: NSFileProviderItemIdentifier,
                 generation: String, configurationVersion: Int, emitChanges: Bool = true) throws {
        let db = try checkedDatabase()
        let snapshot = CachedSnapshot(generation: generation, createdAt: Date(), assets: assets)
        try db.transaction {
            if emitChanges {
                let newIDs = Set(assets.map(\.id))
                let oldIDs = try db.query(
                    "SELECT asset_id FROM snapshot_assets WHERE container = ? ORDER BY position",
                    [.text(container.rawValue)]) { $0.text(0)! }
                for id in oldIDs where !newIDs.contains(id) {
                    try removeOccurrence(ItemID.asset(id, parent: container).rawValue,
                                         parent: container.rawValue, in: db)
                }
            }
            try saveSnapshot(snapshot, for: container.rawValue, in: db)
            try trimChanges(in: db)
        }
        remember(snapshot, for: SnapshotKey(container: container.rawValue, generation: generation))
    }

    /// The server-confirmed identity lives in its natural timeline month. Publish
    /// ancestors before the file so the working set can materialize a new path.
    func recordUpload(_ asset: ImmichAsset) throws -> FileProviderItem {
        let db = try checkedDatabase()
        let month = ItemEnumerator.monthKey(for: asset)
        guard month != "unknown" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let year = String(month.prefix(4))
        let folders: [FileProviderItem] = [
            .timelineFolder(), .yearFolder(year),
            .monthFolder(value: month, display: TimelineFormat.monthDisplay(month))
        ]
        let item = FileProviderItem(asset: asset, parent: ItemID.month(month))
        try db.transaction {
            for folder in folders {
                let raw = folder.itemIdentifier.rawValue
                let parent = folder.parentItemIdentifier.rawValue
                if try !contains(.container, raw, in: db) {
                    try insertChange(nextSequence(in: db), parent: parent, folder: raw, in: db)
                }
                try rememberContainer(folder.itemIdentifier, in: db)
                try insert(.pendingSignal, [parent], in: db)
            }
            try recordOccurrence(of: asset, as: item, in: db)
            try insert(.pendingSignal, [
                item.parentItemIdentifier.rawValue, NSFileProviderItemIdentifier.workingSet.rawValue
            ], in: db)
            try insert(.appliedUpload, [asset.id], in: db)
            try trimChanges(in: db)
        }
        return item
    }

    func needsUploadHierarchyRefresh() throws -> Bool {
        let db = try checkedDatabase()
        let revision = try setting(.uploadRevision, in: db) ?? ""
        return try !revision.isEmpty && setting(.uploadHierarchyRevision, in: db) != revision
    }

    func hasAppliedUpload(assetID: String) throws -> Bool {
        try contains(.appliedUpload, assetID, in: checkedDatabase())
    }

    func finishUploadHierarchyRefresh() throws {
        let db = try checkedDatabase()
        if let revision = try setting(.uploadRevision, in: db) {
            try set(.uploadHierarchyRevision, revision, in: db)
        }
    }

    /// Called before exposing ANY item to fileproviderd, not only on final pages.
    /// Thus grouped projections and incomplete drafts cannot lose known aliases.
    func record(_ items: [FileProviderItem], in container: NSFileProviderItemIdentifier,
                enumerating: Bool = false) throws {
        let db = try checkedDatabase()
        try db.transaction {
            try rememberContainer(container, in: db)
            if enumerating && container != .workingSet {
                let base = ItemID(container).groupedBaseContainer ?? container
                try insert(.opened, [base.rawValue, container.rawValue], in: db)
                let folders = Set(items.filter { $0.assetMetadata == nil }.map { $0.itemIdentifier.rawValue })
                try removeMissingFolders(of: container, keeping: folders, in: db)
            }
            var parents = Set<NSFileProviderItemIdentifier>()
            for item in items {
                if parents.insert(item.parentItemIdentifier).inserted {
                    try rememberContainer(item.parentItemIdentifier, in: db)
                }
                if let asset = item.assetMetadata {
                    try recordOccurrence(of: asset, as: item, in: db)
                } else {
                    try rememberContainer(item.itemIdentifier, in: db)
                }
            }
            try trimChanges(in: db)
        }
    }

    func removeMissingFolders(of container: NSFileProviderItemIdentifier,
                                      keeping folders: Set<String>, in db: SQLiteDatabase) throws {
        let containers = try members(.container, in: db)
        let missing = Set(containers.filter {
            $0 != container.rawValue
                && ItemID(NSFileProviderItemIdentifier(rawValue: $0)).parent == container
                && !folders.contains($0)
        })
        guard !missing.isEmpty else { return }
        let removed = containers.filter { raw in
            var ancestor: NSFileProviderItemIdentifier? = NSFileProviderItemIdentifier(rawValue: raw)
            while let current = ancestor {
                if missing.contains(current.rawValue) { return true }
                ancestor = ItemID(current).parent
            }
            return false
        }
        for raw in removed {
            try db.run("""
                DELETE FROM changes WHERE parent = ?1 AND asset_id IN
                    (SELECT asset_id FROM occurrences WHERE parent = ?1)
                """, [.text(raw)])
            let occurrences = try db.query(
                "SELECT identifier FROM occurrences WHERE parent = ?", [.text(raw)]) { $0.text(0)! }
            for identifier in occurrences {
                try removeOccurrence(identifier, parent: raw, in: db)
            }
        }
        for raw in removed {
            if let parent = ItemID(NSFileProviderItemIdentifier(rawValue: raw)).parent {
                try insertChange(nextSequence(in: db), parent: parent.rawValue, deleted: raw, in: db)
            }
            try remove(.container, raw, in: db)
            try remove(.pendingSignal, raw, in: db)
        }
        try insert(.pendingSignal, [
            NSFileProviderItemIdentifier.workingSet.rawValue, container.rawValue
        ], in: db)
    }

    /// The first page holds the folders, later ones the files inside them. The system aborts an extension that
    /// reports too many items at once, so the caller passes on one page at a time.
    func workingSetPage(after cursor: Int64?, size: Int) throws -> WorkingSetPage {
        let db = try checkedDatabase()
        guard let cursor else {
            func depth(_ item: FileProviderItem) -> Int {
                switch ItemID(item.itemIdentifier).kind {
                case .timeline: return 0
                case .year: return 1
                default: return 2
                }
            }
            let folders = try members(.container, in: db).compactMap(Self.uploadFolder)
                .sorted { depth($0) < depth($1) }
            return WorkingSetPage(items: folders, nextCursor: 0)
        }
        let rows = try db.query(
            "SELECT position, parent, asset FROM occurrences WHERE position > ? ORDER BY position LIMIT ?",
            [.int(cursor), .int(Int64(size))]
        ) { row in
            (position: row.int(0), item: FileProviderItem(
                asset: try decodeAsset(row.blob(2)),
                parent: NSFileProviderItemIdentifier(rawValue: row.text(1)!)))
        }
        return WorkingSetPage(items: rows.map(\.item),
                              nextCursor: rows.count == size ? rows.last?.position : nil)
    }

    private static func uploadFolder(_ raw: String) -> FileProviderItem? {
        let id = ItemID(NSFileProviderItemIdentifier(rawValue: raw))
        switch id.kind {
        case .timeline: return .timelineFolder()
        case .year: return .yearFolder(id.value)
        case .month:
            return .monthFolder(value: id.value, display: TimelineFormat.monthDisplay(id.value))
        default: return nil
        }
    }

    func currentChangeSequence(configurationVersion: Int) throws -> Int64 {
        try sequence(in: checkedDatabase())
    }

    func changes(after anchor: Int64, for container: NSFileProviderItemIdentifier,
                 maximumCount: Int, configurationVersion: Int) throws -> ChangeBatch {
        let db = try checkedDatabase()
        let sequence = try self.sequence(in: db)
        let minimumSequence = try db.first("SELECT sequence FROM changes ORDER BY sequence LIMIT 1") {
            $0.int(0)
        } ?? (sequence + 1)
        let lastDeletionSequence = try setting(.lastDeletionSequence, in: db).flatMap(Int64.init) ?? 0
        // Structural container contents must be refetched; signaling alone never
        // refreshes them. Working set retains explicit per-occurrence deletions.
        if anchor < minimumSequence - 1 || anchor > sequence
            || (container != .workingSet && anchor < lastDeletionSequence) {
            return ChangeBatch(updates: [], folderUpdates: [], deletedIdentifiers: [],
                               anchor: sequence, moreComing: false, anchorExpired: true)
        }
        struct Change {
            let sequence: Int64
            let parent: String
            let assetID: String?
            let asset: Data?
            let deleted: String?
            let folder: String?
        }
        let limit = max(1, maximumCount)
        let filter = container == .workingSet ? "" : "AND parent = ?3"
        var values: [SQLiteDatabase.Value] = [.int(anchor), .int(Int64(limit + 1))]
        if container != .workingSet { values.append(.text(container.rawValue)) }
        let relevant = try db.query("""
            SELECT sequence, parent, asset_id, asset, deleted, folder FROM changes
            WHERE sequence > ?1 \(filter) ORDER BY sequence LIMIT ?2
            """, values) {
            Change(sequence: $0.int(0), parent: $0.text(1)!, assetID: $0.text(2),
                   asset: $0.blob(3), deleted: $0.text(4), folder: $0.text(5))
        }
        let selected = relevant.prefix(limit)
        // Coalesce within a batch so an earlier update cannot override its later
        // deletion (or vice versa) when the observer receives separate callbacks.
        var latest: [String: Change] = [:]
        for change in selected {
            let raw = change.deleted ?? change.folder ?? ItemID.asset(change.assetID!,
                parent: NSFileProviderItemIdentifier(rawValue: change.parent)).rawValue
            latest[raw] = change
        }
        let more = relevant.count > selected.count
        return ChangeBatch(updates: try latest.values.compactMap { change in
            try change.asset.map {
                CachedUpdate(parent: NSFileProviderItemIdentifier(rawValue: change.parent),
                             asset: try decodeAsset($0))
            }
        }, folderUpdates: try selected.compactMap { change in
            guard let raw = change.folder, latest[raw]?.sequence == change.sequence else { return nil }
            return try folderItem(raw, in: db)
        }, deletedIdentifiers: latest.values.compactMap { $0.deleted.map(NSFileProviderItemIdentifier.init(rawValue:)) },
        anchor: more ? selected.last!.sequence : sequence, moreComing: more, anchorExpired: false)
    }

    // MARK: - Rows

    private func decodeAsset(_ data: Data?) throws -> ImmichAsset {
        guard let data else { throw CocoaError(.fileReadCorruptFile) }
        return try decoder.decode(ImmichAsset.self, from: data)
    }

    func setting(_ name: Setting, in db: SQLiteDatabase) throws -> String? {
        try db.first("SELECT value FROM settings WHERE name = ?", [.text(name.rawValue)]) { $0.text(0)! }
    }

    func set(_ name: Setting, _ value: String, in db: SQLiteDatabase) throws {
        try db.run("INSERT OR REPLACE INTO settings VALUES (?, ?)", [.text(name.rawValue), .text(value)])
    }

    private func sequence(in db: SQLiteDatabase) throws -> Int64 {
        try setting(.sequence, in: db).flatMap(Int64.init) ?? 0
    }

    func nextSequence(in db: SQLiteDatabase) throws -> Int64 {
        let next = try sequence(in: db) + 1
        try set(.sequence, String(next), in: db)
        return next
    }

    func members(_ kind: Membership, in db: SQLiteDatabase) throws -> [String] {
        try db.query("SELECT value FROM members WHERE kind = ?", [.text(kind.rawValue)]) { $0.text(0)! }
    }

    func contains(_ kind: Membership, _ value: String, in db: SQLiteDatabase) throws -> Bool {
        try db.first("SELECT 1 FROM members WHERE kind = ? AND value = ?",
                     [.text(kind.rawValue), .text(value)]) { _ in true } ?? false
    }

    func insert(_ kind: Membership, _ values: some Sequence<String>, in db: SQLiteDatabase) throws {
        for value in values {
            try db.run("INSERT OR IGNORE INTO members VALUES (?, ?)", [.text(kind.rawValue), .text(value)])
        }
    }

    func remove(_ kind: Membership, _ value: String, in db: SQLiteDatabase) throws {
        try db.run("DELETE FROM members WHERE kind = ? AND value = ?", [.text(kind.rawValue), .text(value)])
    }

    func rememberContainer(_ container: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws {
        var ancestor: NSFileProviderItemIdentifier? = container
        while let current = ancestor, try !contains(.container, current.rawValue, in: db) {
            try insert(.container, [current.rawValue], in: db)
            ancestor = ItemID(current).parent
        }
    }

    func recordOccurrence(of asset: ImmichAsset, as item: FileProviderItem,
                                  in db: SQLiteDatabase) throws {
        let raw = item.itemIdentifier.rawValue
        let data = try encoder.encode(asset)
        let known = try db.first("SELECT asset FROM occurrences WHERE identifier = ?", [.text(raw)]) { $0.blob(0) }
        guard known != data else { return }
        let parent = item.parentItemIdentifier.rawValue
        // Only what Finder shows is a change; favorites or edited places are not.
        let shown = try known.map { FileProviderItem(asset: try decodeAsset($0), parent: item.parentItemIdentifier) }
        if shown?.itemVersion != item.itemVersion {
            try insertChange(nextSequence(in: db), parent: parent, assetID: asset.id, asset: data, in: db)
        }
        try saveOccurrence(raw, parent: parent, assetID: asset.id, asset: data, in: db)
    }

    private func saveOccurrence(_ raw: String, parent: String, assetID: String, asset: Data,
                                in db: SQLiteDatabase) throws {
        // An update keeps its position, so a working set being paged stays complete.
        try db.run("""
            INSERT INTO occurrences (identifier, parent, asset_id, asset) VALUES (?, ?, ?, ?)
            ON CONFLICT (identifier) DO UPDATE SET asset = excluded.asset
            """, [.text(raw), .text(parent), .text(assetID), .blob(asset)])
    }

    func removeOccurrence(_ raw: String, parent: String, in db: SQLiteDatabase) throws {
        try insertChange(nextSequence(in: db), parent: parent, deleted: raw, in: db)
        try db.run("DELETE FROM occurrences WHERE identifier = ?", [.text(raw)])
    }

    func insertChange(_ sequence: Int64, parent: String, assetID: String? = nil, asset: Data? = nil,
                              deleted: String? = nil, folder: String? = nil, in db: SQLiteDatabase) throws {
        try db.run("INSERT INTO changes VALUES (?, ?, ?, ?, ?, ?)", [
            .int(sequence), .text(parent), .init(assetID), .init(asset), .init(deleted), .init(folder)
        ])
    }

    func trimChanges(in db: SQLiteDatabase) throws {
        let count = try db.first("SELECT count(*) FROM changes") { Int($0.int(0)) } ?? 0
        guard count > Self.maximumChanges else { return }
        try db.run("""
            DELETE FROM changes WHERE sequence <
                (SELECT sequence FROM changes ORDER BY sequence DESC LIMIT 1 OFFSET ?)
            """, [.int(Int64(Self.retainedChanges - 1))])
    }

    private func snapshotHeader(
        for container: String, in db: SQLiteDatabase
    ) throws -> (generation: String, createdAt: Date)? {
        try db.first("SELECT generation, created_at FROM snapshots WHERE container = ?", [.text(container)]) {
            ($0.text(0)!, Date(timeIntervalSinceReferenceDate: Double($0.text(1)!) ?? 0))
        }
    }

    private func saveSnapshot(_ snapshot: CachedSnapshot, for container: String,
                              in db: SQLiteDatabase) throws {
        try db.run("DELETE FROM snapshot_assets WHERE container = ?", [.text(container)])
        try db.run("INSERT OR REPLACE INTO snapshots VALUES (?, ?, ?)", [
            .text(container), .text(snapshot.generation),
            .text(String(snapshot.createdAt.timeIntervalSinceReferenceDate))
        ])
        for (position, asset) in snapshot.assets.enumerated() {
            try db.run("INSERT INTO snapshot_assets VALUES (?, ?, ?, ?)", [
                .text(container), .int(Int64(position)), .text(asset.id), .blob(try encoder.encode(asset))
            ])
        }
    }

    private func loadSnapshot(for container: String, generation: String,
                              createdAt: Date) throws -> CachedSnapshot {
        let key = SnapshotKey(container: container, generation: generation)
        if let cached = decodedSnapshots.first(where: { $0.key == key })?.snapshot {
            remember(cached, for: key)
            return cached
        }
        let assets = try database().query(
            "SELECT asset FROM snapshot_assets WHERE container = ? ORDER BY position", [.text(container)]
        ) { try decodeAsset($0.blob(0)) }
        let snapshot = CachedSnapshot(generation: generation, createdAt: createdAt, assets: assets)
        remember(snapshot, for: key)
        return snapshot
    }

    private func remember(_ snapshot: CachedSnapshot, for key: SnapshotKey) {
        decodedSnapshots.removeAll { $0.key == key }
        decodedSnapshots.append((key, snapshot))
        if decodedSnapshots.count > Self.maximumDecodedSnapshots { decodedSnapshots.removeFirst() }
    }
}
