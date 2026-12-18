import FileProvider
import Foundation

/// Applies what the server reports to the items Finder already knows. Every change goes
/// through the same change log as local ones, so Finder receives it with the working set.
extension AssetMetadataCache {
    struct SyncJob: Equatable {
        let container: NSFileProviderItemIdentifier
        /// Next server page of a month scan, counted from `takenBefore`; 0 once all were read.
        let page: Int
        let takenBefore: String?
        let mark: String?
    }

    // MARK: - Changed Assets

    func syncedUntil() throws -> Date? {
        try setting(.syncedUntil, in: checkedDatabase()).flatMap(Double.init)
            .map(Date.init(timeIntervalSinceReferenceDate:))
    }

    func setSyncedUntil(_ date: Date) throws {
        try set(.syncedUntil, String(date.timeIntervalSinceReferenceDate), in: checkedDatabase())
    }

    func apply(_ changes: [RemoteAsset]) throws {
        let db = try checkedDatabase()
        try db.transaction {
            for change in changes { try apply(change, in: db) }
            try trimChanges(in: db)
        }
    }

    private func apply(_ change: RemoteAsset, in db: SQLiteDatabase) throws {
        let asset = change.asset
        let month = ItemEnumerator.monthKey(for: asset)
        let known = try db.query(
            "SELECT identifier, parent FROM occurrences WHERE asset_id = ?", [.text(asset.id)]
        ) { (raw: $0.text(0)!, parent: NSFileProviderItemIdentifier(rawValue: $0.text(1)!)) }
        for (raw, parent) in known {
            let id = ItemID(parent)
            let base = id.groupedBaseContainer ?? parent
            let stays: Bool
            switch ItemID(base).kind {
            case .month: stays = change.isInTimeline && id.value == month
            case .person: stays = change.isInTimeline
            case .city:
                stays = change.isInTimeline && ItemID(base).cityComponents.map {
                    $0.city == asset.exifInfo?.city && $0.country == asset.exifInfo?.country
                } ?? false
            default: stays = !change.isTrashed   // albums include archived Assets
            }
            guard stays else {
                try removeOccurrence(raw, parent: parent.rawValue, in: db)
                try forgetSnapshot(of: base, in: db)
                continue
            }
            if base != parent, id.value != month, id.value != String(month.prefix(4)) {
                try enqueue(base, in: db)   // moved to another date folder
            } else {
                try recordOccurrence(of: asset, as: FileProviderItem(asset: asset, parent: parent), in: db)
            }
        }
        guard change.isInTimeline else { return }
        // Until the server has read the file its size is unknown, and Finder would
        // show 0 KB and skip the download. The finished Asset arrives as a later change.
        if try contains(.container, ItemID.timeline.rawValue, in: db), month != "unknown",
           asset.exifInfo?.fileSizeInByte != nil {
            let parent = ItemID.month(month)
            try ensureFolder(ItemID.year(String(month.prefix(4))), in: db)
            try ensureFolder(parent, in: db)
            let item = FileProviderItem(asset: asset, parent: parent)
            if !known.contains(where: { $0.raw == item.itemIdentifier.rawValue }) {
                try recordOccurrence(of: asset, as: item, in: db)
                try forgetSnapshot(of: parent, in: db)
            }
        }
        if try contains(.container, ItemID.places.rawValue, in: db),
           let country = asset.exifInfo?.country, let city = asset.exifInfo?.city,
           !country.isEmpty, !city.isEmpty {
            let folder = ItemID.city(country: country, city: city)
            try ensureFolder(ItemID.country(country), in: db)
            try ensureFolder(folder, in: db)
            let isListed = known.contains { (ItemID($0.parent).groupedBaseContainer ?? $0.parent) == folder }
            if !isListed, try isOpened(folder, in: db) { try enqueue(folder, in: db) }
        }
    }

    // MARK: - Months

    /// Compares each month's count with the server's. Immich groups months by local
    /// time and Finder's folders by UTC, so a month may differ by a constant; only a
    /// difference that is new, and still there at the next check, is worth a scan.
    func compareMonths(_ counts: [String: Int]) throws {
        let db = try checkedDatabase()
        try db.transaction {
            guard !counts.isEmpty, try contains(.container, ItemID.timeline.rawValue, in: db) else { return }
            for month in counts.keys.sorted() {
                try ensureFolder(ItemID.year(String(month.prefix(4))), in: db)
                try ensureFolder(ItemID.month(month), in: db)
            }
            for raw in try containers(withPrefix: "month|", in: db) {
                let container = NSFileProviderItemIdentifier(rawValue: raw)
                let local = try db.first("SELECT count(*) FROM occurrences WHERE parent = ?", [.text(raw)]) { Int($0.int(0)) } ?? 0
                let remote = counts[ItemID(container).value] ?? 0
                if local == 0 && remote == 0 {
                    try removeFolder(container, in: db)
                    continue
                }
                let opened = try contains(.opened, raw, in: db)
                guard local > 0 || opened else { continue }
                let difference = String(local - remote)
                let suspicion = "suspect:" + raw
                let mark = try self.mark(raw, in: db)
                if mark == difference || mark == "scanned" || (mark == nil && local == remote) {
                    if mark != difference { try setMark(raw, difference, in: db) }
                    try setMark(suspicion, nil, in: db)
                } else if try self.mark(suspicion, in: db) == difference {
                    try enqueue(container, in: db)
                    try setMark(suspicion, nil, in: db)
                } else {
                    try setMark(suspicion, difference, in: db)
                }
            }
        }
    }

    /// Too many changes to apply one by one: read every month and folder again.
    func rescanEverything() throws {
        let db = try checkedDatabase()
        try db.transaction {
            for raw in try containers(withPrefix: "month|", in: db) + openedFolders(in: db) {
                try enqueue(NSFileProviderItemIdentifier(rawValue: raw), in: db)
            }
        }
    }

    /// Months need no first scan: their counts tell whether one is needed.
    func scanOpenedCities() throws {
        let db = try checkedDatabase()
        try db.transaction {
            for raw in try openedFolders(in: db) where raw.hasPrefix("place|") {
                try enqueue(NSFileProviderItemIdentifier(rawValue: raw), in: db)
            }
        }
    }

    func recordScan(of month: NSFileProviderItemIdentifier, assets: [ImmichAsset],
                    nextPage: Int?, takenBefore: String?) throws {
        let db = try checkedDatabase()
        try db.transaction {
            for asset in assets {
                try recordOccurrence(of: asset, as: FileProviderItem(asset: asset, parent: month), in: db)
                try markSeen(asset.id, in: month, db: db)
            }
            try db.run("UPDATE sync_jobs SET page = ?, taken_before = ? WHERE container = ?",
                       [.int(Int64(nextPage ?? 0)), .init(takenBefore), .text(month.rawValue)])
            try trimChanges(in: db)
        }
    }

    /// Assets Finder has in the month that the scan did not meet. Pages shift while the
    /// library changes, so each needs its own answer from the server.
    func unseenAssets(in month: NSFileProviderItemIdentifier, limit: Int) throws -> [String] {
        try checkedDatabase().query("""
            SELECT asset_id FROM occurrences WHERE parent = ?1 AND asset_id NOT IN
                (SELECT asset_id FROM sync_seen WHERE container = ?1) LIMIT ?2
            """, [.text(month.rawValue), .int(Int64(limit))]) { $0.text(0)! }
    }

    func resolve(_ answers: [String: RemoteAsset?], in month: NSFileProviderItemIdentifier) throws {
        let db = try checkedDatabase()
        try db.transaction {
            for (id, answer) in answers {
                if let answer {
                    try apply(answer, in: db)
                } else {
                    let known = try db.query(
                        "SELECT identifier, parent FROM occurrences WHERE asset_id = ?", [.text(id)]
                    ) { ($0.text(0)!, $0.text(1)!) }
                    for (raw, parent) in known { try removeOccurrence(raw, parent: parent, in: db) }
                }
                try markSeen(id, in: month, db: db)
            }
            try trimChanges(in: db)
        }
    }

    func finishScan(of month: NSFileProviderItemIdentifier) throws {
        let db = try checkedDatabase()
        try db.transaction {
            try removeJob(month, in: db)
            try forgetSnapshot(of: month, in: db)
            // The next comparison accepts whatever constant difference is left.
            try setMark(month.rawValue, "scanned", in: db)
        }
    }

    // MARK: - Albums, people and cities

    /// `mark` changes whenever the folder's contents may have; nil when unknown.
    struct RemoteFolder {
        let identifier: NSFileProviderItemIdentifier
        let name: String
        var mark: String?
        var count: Int?
    }

    /// Adds, renames and removes the folders inside `parent`, and queues opened ones
    /// whose contents changed. `kind` limits the comparison to one kind of folder.
    func compareFolders(_ folders: [RemoteFolder], kind: ItemID.Kind,
                        in parent: NSFileProviderItemIdentifier) throws {
        let db = try checkedDatabase()
        try db.transaction {
            guard try contains(.container, parent.rawValue, in: db) else { return }
            for folder in folders {
                let raw = folder.identifier.rawValue
                let name = try db.first("SELECT name FROM folder_names WHERE container = ?", [.text(raw)]) { $0.text(0)! }
                if name != folder.name {
                    try db.run("INSERT OR REPLACE INTO folder_names VALUES (?, ?)", [.text(raw), .text(folder.name)])
                    try insertChange(nextSequence(in: db), parent: parent.rawValue, folder: raw, in: db)
                    try rememberContainer(folder.identifier, in: db)
                }
                guard let mark = folder.mark, try self.mark(raw, in: db) != mark else { continue }
                let opened = try isOpened(folder.identifier, in: db)
                let isFirst = try self.mark(raw, in: db) == nil
                if opened, try !(isFirst && assetCount(below: folder.identifier, in: db) == folder.count) {
                    try enqueue(folder.identifier, mark: mark, in: db)
                } else {
                    try setMark(raw, mark, in: db)
                }
            }
            let current = Set(folders.map(\.identifier.rawValue))
            for raw in try members(.container, in: db) where !current.contains(raw) {
                let identifier = NSFileProviderItemIdentifier(rawValue: raw)
                if ItemID(identifier).kind == kind { try removeFolder(identifier, in: db) }
            }
            try trimChanges(in: db)
        }
    }

    func openedPeople() throws -> [String] {
        try openedFolders(in: checkedDatabase()).filter { $0.hasPrefix("person|") }.sorted()
    }

    func comparePerson(_ raw: String, count: Int) throws {
        let db = try checkedDatabase()
        try db.transaction {
            if try mark(raw, in: db) != String(count) {
                try enqueue(NSFileProviderItemIdentifier(rawValue: raw), mark: String(count), in: db)
            }
        }
    }

    func hasItems(below base: NSFileProviderItemIdentifier, missingFrom ids: Set<String>) throws -> Bool {
        let db = try checkedDatabase()
        for parent in try parents(below: base, in: db) {
            let known = try db.query("SELECT asset_id FROM occurrences WHERE parent = ?", [.text(parent)]) { $0.text(0)! }
            if known.contains(where: { !ids.contains($0) }) { return true }
        }
        return false
    }

    /// Makes the folder hold exactly `items`, as `ItemEnumerator.layout` arranged them.
    func replaceContents(of base: NSFileProviderItemIdentifier, with items: [FileProviderItem], mark: String?) throws {
        let db = try checkedDatabase()
        try db.transaction {
            let wanted = Set(items.map(\.itemIdentifier.rawValue))
            var isListed: [NSFileProviderItemIdentifier: Bool] = [base: true]
            for item in items {
                if let asset = item.assetMetadata {
                    let parent = item.parentItemIdentifier
                    let listed = try isListed[parent] ?? holdsAssets(parent, in: db)
                    isListed[parent] = listed
                    // Finder reads a date folder itself when it is first opened.
                    guard listed else { continue }
                    try recordOccurrence(of: asset, as: item, in: db)
                } else {
                    try ensureFolder(item.itemIdentifier, in: db)
                }
            }
            let parents = try parents(below: base, in: db)
            for parent in parents {
                let known = try db.query("SELECT identifier FROM occurrences WHERE parent = ?", [.text(parent)]) { $0.text(0)! }
                for raw in known where !wanted.contains(raw) {
                    try removeOccurrence(raw, parent: parent, in: db)
                }
            }
            for raw in parents where raw != base.rawValue && !wanted.contains(raw) {
                try removeFolder(NSFileProviderItemIdentifier(rawValue: raw), in: db)
            }
            try removeJob(base, in: db)
            try forgetSnapshot(of: base, in: db)
            if let mark { try setMark(base.rawValue, mark, in: db) }
            if items.isEmpty, ItemID(base).kind == .city { try removeFolder(base, in: db) }
            try trimChanges(in: db)
        }
    }

    // MARK: - Jobs

    func nextJob() throws -> SyncJob? {
        try checkedDatabase().first("SELECT container, page, taken_before, mark FROM sync_jobs ORDER BY position LIMIT 1") {
            SyncJob(container: NSFileProviderItemIdentifier(rawValue: $0.text(0)!),
                    page: Int($0.int(1)), takenBefore: $0.text(2), mark: $0.text(3))
        }
    }

    func dropJob(_ container: NSFileProviderItemIdentifier) throws {
        let db = try checkedDatabase()
        try db.transaction { try removeJob(container, in: db) }
    }

    func requestAnotherPass() throws {
        try insert(.pendingSignal, [NSFileProviderItemIdentifier.workingSet.rawValue], in: checkedDatabase())
    }

    // MARK: - Helpers

    func folderItem(_ raw: String, in db: SQLiteDatabase) throws -> FileProviderItem? {
        let id = ItemID(NSFileProviderItemIdentifier(rawValue: raw))
        func name() throws -> String? {
            try db.first("SELECT name FROM folder_names WHERE container = ?", [.text(raw)]) { $0.text(0)! }
        }
        switch id.kind {
        case .timeline: return .timelineFolder()
        case .year: return .yearFolder(id.value)
        case .month: return .monthFolder(value: id.value, display: TimelineFormat.monthDisplay(id.value))
        case .album:
            return try name().map { FileProviderItem(album: ImmichAlbum(id: id.value, albumName: $0, assetCount: nil)) }
        case .person: return try name().map { .personFolder(id: id.value, name: $0) }
        case .country: return .countryFolder(id.value)
        case .city: return id.cityComponents.map { .cityFolder(country: $0.country, city: $0.city) }
        case .groupedYear: return id.groupedBaseContainer.map { .groupedYearFolder(base: $0, year: id.value) }
        case .groupedMonth: return id.groupedBaseContainer.map { .groupedMonthFolder(base: $0, month: id.value) }
        default: return nil
        }
    }

    private func ensureFolder(_ folder: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws {
        guard try !contains(.container, folder.rawValue, in: db), let parent = ItemID(folder).parent else { return }
        try insertChange(nextSequence(in: db), parent: parent.rawValue, folder: folder.rawValue, in: db)
        try rememberContainer(folder, in: db)
    }

    /// Removes the folder, its contents, and a year or country it leaves empty.
    private func removeFolder(_ folder: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws {
        let id = ItemID(folder)
        guard let parent = id.parent else { return }
        let siblings = try members(.container, in: db).filter {
            $0 != folder.rawValue && ItemID(NSFileProviderItemIdentifier(rawValue: $0)).parent == parent
        }
        try removeMissingFolders(of: parent, keeping: Set(siblings), in: db)
        for table in ["folder_names", "sync_marks", "sync_jobs", "sync_seen"] {
            try db.run("DELETE FROM \(table) WHERE container = ?", [.text(folder.rawValue)])
        }
        try remove(.opened, folder.rawValue, in: db)
        if siblings.isEmpty, id.kind == .month || id.kind == .city { try removeFolder(parent, in: db) }
    }

    private func containers(withPrefix prefix: String, in db: SQLiteDatabase) throws -> [String] {
        try db.query("SELECT value FROM members WHERE kind = ? AND value >= ? AND value < ?", [
            .text(Membership.container.rawValue), .text(prefix), .text(prefix + "\u{10FFFF}")
        ]) { $0.text(0)! }
    }

    /// The folder itself and its date folders, deepest first.
    private func parents(below base: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws -> [String] {
        try containers(withPrefix: "group-month|\(base.rawValue)|", in: db)
            + containers(withPrefix: "group-year|\(base.rawValue)|", in: db) + [base.rawValue]
    }

    private func assetCount(below base: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws -> Int {
        try parents(below: base, in: db).reduce(0) { total, parent in
            try total + (db.first("SELECT count(*) FROM occurrences WHERE parent = ?", [.text(parent)]) { Int($0.int(0)) } ?? 0)
        }
    }

    /// Folders opened before this was recorded are recognized by what they hold.
    private func isOpened(_ base: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws -> Bool {
        if try contains(.opened, base.rawValue, in: db) { return true }
        let parents = try parents(below: base, in: db)
        if parents.count > 1 { return true }
        return try holdsAssets(base, in: db)
    }

    private func holdsAssets(_ folder: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws -> Bool {
        if try contains(.opened, folder.rawValue, in: db) { return true }
        return try db.first("SELECT 1 FROM occurrences WHERE parent = ? LIMIT 1", [.text(folder.rawValue)]) { _ in true } ?? false
    }

    private func openedFolders(in db: SQLiteDatabase) throws -> [String] {
        try members(.container, in: db).filter { raw in
            let identifier = NSFileProviderItemIdentifier(rawValue: raw)
            switch ItemID(identifier).kind {
            case .album, .person, .city: return try isOpened(identifier, in: db)
            default: return false
            }
        }
    }

    private func mark(_ container: String, in db: SQLiteDatabase) throws -> String? {
        try db.first("SELECT mark FROM sync_marks WHERE container = ?", [.text(container)]) { $0.text(0)! }
    }

    private func setMark(_ container: String, _ mark: String?, in db: SQLiteDatabase) throws {
        if let mark {
            try db.run("INSERT OR REPLACE INTO sync_marks VALUES (?, ?)", [.text(container), .text(mark)])
        } else {
            try db.run("DELETE FROM sync_marks WHERE container = ?", [.text(container)])
        }
    }

    /// A job already under way keeps its place.
    private func enqueue(_ container: NSFileProviderItemIdentifier, mark: String? = nil, in db: SQLiteDatabase) throws {
        try db.run("""
            INSERT INTO sync_jobs (container, page, mark) VALUES (?, 1, ?)
            ON CONFLICT (container) DO UPDATE SET mark = coalesce(excluded.mark, mark)
            """, [.text(container.rawValue), .init(mark)])
    }

    private func removeJob(_ container: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws {
        try db.run("DELETE FROM sync_jobs WHERE container = ?", [.text(container.rawValue)])
        try db.run("DELETE FROM sync_seen WHERE container = ?", [.text(container.rawValue)])
    }

    private func markSeen(_ assetID: String, in month: NSFileProviderItemIdentifier, db: SQLiteDatabase) throws {
        try db.run("INSERT OR IGNORE INTO sync_seen VALUES (?, ?)", [.text(month.rawValue), .text(assetID)])
    }

    private func forgetSnapshot(of container: NSFileProviderItemIdentifier, in db: SQLiteDatabase) throws {
        try db.run("DELETE FROM snapshots WHERE container = ?", [.text(container.rawValue)])
        try db.run("DELETE FROM snapshot_assets WHERE container = ?", [.text(container.rawValue)])
    }
}
