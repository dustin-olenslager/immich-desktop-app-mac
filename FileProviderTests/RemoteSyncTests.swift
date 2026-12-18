import FileProvider
import XCTest

final class RemoteSyncTests: XCTestCase {
    private let album = ItemID.album("album")
    private let march = ItemID.month("2024-03")
    private var directory: URL!
    private var cache: AssetMetadataCache!
    private var server: FakeServer!
    private var clock: Clock!
    private var sync: RemoteSync!
    private var options = RemoteSync.Options()

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        cache = AssetMetadataCache(
            connectionID: String(repeating: "a", count: 64), configurationVersion: 1, directory: directory,
            journal: DeletionJournal(storageDirectory: directory.appendingPathComponent("journal")),
            isCurrentConnection: { true }, uploadRevision: { "" }, signal: { _ in })
        server = FakeServer()
        clock = Clock()
        let clock = clock!
        sync = RemoteSync(library: server, cache: cache, now: { clock.now })
    }

    override func tearDownWithError() throws {
        cache = nil
        sync = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func photo(_ id: String, name: String? = nil, date: String = "2024-03-05T10:00:00.000Z",
                       size: Int? = 10, city: String? = nil) -> ImmichAsset {
        ImmichAsset(id: id, type: "IMAGE", originalFileName: name ?? "\(id).jpg", fileCreatedAt: date,
                    fileModifiedAt: nil,
                    exifInfo: ImmichExif(fileSizeInByte: size, city: city, state: nil, country: city.map { _ in "Utahland" }))
    }

    /// Finder opened All Photos down to the month, the root, and the album.
    private func openFolders(march photos: [ImmichAsset], album members: [ImmichAsset] = []) async throws {
        let (march, album) = (march, album)
        try await cache.withRequest {
            try await self.cache.record(
                [.timelineFolder(), .personsFolder(), .placesFolder(),
                 FileProviderItem(album: ImmichAlbum(id: "album", albumName: "Trip", assetCount: nil))],
                in: .rootContainer, enumerating: true)
            try await self.cache.record([.yearFolder("2024")], in: ItemID.timeline, enumerating: true)
            try await self.cache.record([.monthFolder(value: "2024-03", display: "03 March")],
                                        in: ItemID.year("2024"), enumerating: true)
            try await self.cache.record(photos.map { FileProviderItem(asset: $0, parent: march) },
                                        in: march, enumerating: true)
            try await self.cache.record(members.map { FileProviderItem(asset: $0, parent: album) },
                                        in: album, enumerating: true)
        }
    }

    /// One check per minute, and the changes Finder would receive from them.
    private func check(_ times: Int = 1) async throws -> AssetMetadataCache.ChangeBatch {
        try await cache.withRequest {
            let anchor = try await self.cache.currentChangeSequence(configurationVersion: 1)
            for _ in 0..<times {
                self.clock.advance(60)
                try await self.sync.run(options: self.options)
            }
            return try await self.cache.changes(after: anchor, for: .workingSet, maximumCount: 10_000, configurationVersion: 1)
        }
    }

    private func ids(in parent: NSFileProviderItemIdentifier) async throws -> Set<String> {
        try await cache.withRequest {
            var (found, cursor): (Set<String>, Int64?) = ([], 0)
            while let position = cursor {
                let page = try await self.cache.workingSetPage(after: position, size: 1_000)
                found.formUnion(page.items.filter { $0.parentItemIdentifier == parent }.compactMap { $0.assetMetadata?.id })
                cursor = page.nextCursor
            }
            return found
        }
    }

    func testNewChangedAndTrashedPhotosReachFinder() async throws {
        server.set(photo("keep"), photo("rename"), photo("trash"))
        server.albums = ["album": ("Trip", ["trash", "keep"])]
        try await openFolders(march: [photo("keep"), photo("rename"), photo("trash")], album: [photo("keep"), photo("trash")])
        let quiet = try await check(3)
        XCTAssertTrue(quiet.updates.isEmpty && quiet.deletedIdentifiers.isEmpty)

        server.set(photo("new"), photo("rename", name: "renamed.jpg"), photo("april", date: "2024-04-01T10:00:00.000Z"))
        server.trash("trash")
        let changes = try await check()
        XCTAssertEqual(Set(changes.updates.map(\.asset.originalFileName)), ["new.jpg", "renamed.jpg", "april.jpg"])
        XCTAssertEqual(changes.folderUpdates.map(\.itemIdentifier), [ItemID.month("2024-04")])
        XCTAssertEqual(Set(changes.deletedIdentifiers),
                       [ItemID.asset("trash", parent: march), ItemID.asset("trash", parent: album)])
        let again = try await check(3)
        XCTAssertTrue(again.updates.isEmpty && again.deletedIdentifiers.isEmpty && again.folderUpdates.isEmpty)
        XCTAssertEqual(server.monthRequests, 0, "nothing needed a scan")
    }

    func testRestoredPhotoReturns() async throws {
        server.set(photo("a"), photo("b"))
        try await openFolders(march: [photo("a"), photo("b")])
        _ = try await check()
        server.trash("a")
        _ = try await check()
        server.set(photo("a"))
        let changes = try await check()
        XCTAssertEqual(changes.updates.map(\.asset.id), ["a"])
    }

    func testPhotoDeletedForGoodIsFoundByCount() async throws {
        server.set(photo("a"), photo("b"))
        try await openFolders(march: [photo("a"), photo("b")])
        _ = try await check()
        server.erase("b")
        let suspected = try await check()
        XCTAssertTrue(suspected.deletedIdentifiers.isEmpty, "one odd count may be an upload in progress")
        let confirmed = try await check(2)
        XCTAssertEqual(confirmed.deletedIdentifiers, [ItemID.asset("b", parent: march)])
        let scans = server.monthRequests
        _ = try await check(4)
        XCTAssertEqual(server.monthRequests, scans, "the scan settled the count")
    }

    func testOutdatedIndexCatchesUp() async throws {
        server.set(photo("a"), photo("missed"))
        try await openFolders(march: [photo("a"), photo("gone"), photo("gone too")])
        _ = try await check(4)
        let found = try await ids(in: march)
        XCTAssertEqual(found, ["a", "missed"])
    }

    func testScanNeverRemovesPhotoTheServerStillHas() async throws {
        server.set(photo("a"), photo("hidden by paging"), photo("extra"))
        server.skippedInListings = ["hidden by paging"]
        server.albums = ["album": ("Trip", [])]
        try await openFolders(march: [photo("a"), photo("hidden by paging")])
        let changes = try await check(5)
        XCTAssertTrue(changes.deletedIdentifiers.isEmpty)
        let found = try await ids(in: march)
        XCTAssertEqual(found, ["a", "hidden by paging", "extra"])
    }

    func testLongScanContinuesByDateAndCoversEqualDates() async throws {
        let spread = (0..<2_500).map { photo("s\($0)", date: String(format: "2024-03-%02dT%02d:%02d:00.000Z", 10 + $0 / 1_000, $0 / 60 % 16, $0 % 60)) }
        let burst = (0..<2_500).map { photo("b\($0)", date: "2024-03-02T10:00:00.000Z") }
        server.set(spread + burst)
        server.forgetChanges()
        try await openFolders(march: [photo("s0")])
        _ = try await check(4)
        let found = try await ids(in: march)
        XCTAssertEqual(found, Set((spread + burst).map(\.id)))
        XCTAssertEqual(server.deepestPage, 3, "only the burst needs later pages")
        XCTAssertEqual(RemoteSync.justAfter("2024-03-02T10:00:00.999Z"), "2024-03-02T10:00:01.000Z")
    }

    func testConstantCountDifferenceIsScannedOnce() async throws {
        server.set(photo("a"))
        server.extraCounts = ["2024-03": 3]   // taken near midnight: other month in UTC
        try await openFolders(march: [photo("a")])
        _ = try await check(4)
        let scans = server.monthRequests
        _ = try await check(5)
        XCTAssertEqual(server.monthRequests, scans)
        XCTAssertGreaterThan(scans, 0)
    }

    func testAlbumMembershipNameAndRemoval() async throws {
        server.set(photo("a"), photo("b"), photo("c"))
        server.albums = ["album": ("Trip", ["a", "b"])]
        try await openFolders(march: [photo("a"), photo("b"), photo("c")], album: [photo("a"), photo("b")])
        _ = try await check()
        server.albums = ["album": ("Road trip", ["a", "c"]), "second": ("New album", ["a"])]
        let changes = try await check()
        XCTAssertEqual(changes.updates.map { ItemID.asset($0.asset.id, parent: $0.parent) }, [ItemID.asset("c", parent: album)])
        XCTAssertEqual(changes.deletedIdentifiers, [ItemID.asset("b", parent: album)])
        XCTAssertEqual(Set(changes.folderUpdates.map(\.filename)), ["Road trip", "New album"])
        server.albums = ["second": ("New album", ["a"])]
        let removal = try await check()
        XCTAssertEqual(Set(removal.deletedIdentifiers),
                       [album, ItemID.asset("a", parent: album), ItemID.asset("c", parent: album)])
    }

    func testGrownAlbumMovesIntoDateFolders() async throws {
        options.albumGrouping = .atLeast500
        let old = (0..<499).map { photo("p\($0)") }
        server.set(old)
        server.albums = ["album": ("Trip", Set(old.map(\.id)))]
        try await openFolders(march: old, album: old)
        _ = try await check()
        server.set(photo("p499"))
        server.albums = ["album": ("Trip", Set(old.map(\.id) + ["p499"]))]
        let changes = try await check()
        let month = ItemID.groupedMonth(base: album, month: "2024-03")
        XCTAssertEqual(changes.folderUpdates.map(\.itemIdentifier), [ItemID.groupedYear(base: album, year: "2024"), month])
        XCTAssertEqual(changes.deletedIdentifiers.count, 499)
        let (direct, grouped) = try await (ids(in: album), ids(in: month))
        XCTAssertEqual(direct.count, 0)
        XCTAssertEqual(grouped.count, 0, "Finder has not opened the date folder yet")

        let all = old + [photo("p499")]
        try await cache.withRequest {
            try await self.cache.record(all.map { FileProviderItem(asset: $0, parent: month) }, in: month, enumerating: true)
        }
        server.set(photo("p500"))
        server.albums = ["album": ("Trip", Set(all.map(\.id) + ["p500"]))]
        let later = try await check()
        XCTAssertTrue(later.updates.contains { $0.parent == month && $0.asset.id == "p500" })
        XCTAssertTrue(later.deletedIdentifiers.isEmpty)
    }

    func testPeopleAndPlaces() async throws {
        let (ila, city) = (ItemID.person("ila"), ItemID.city(country: "Utahland", city: "Moab"))
        let first = photo("a", city: "Moab")
        server.set(first)
        server.people = ["ila": ("Ila", ["a"])]
        try await openFolders(march: [first])
        try await cache.withRequest {
            try await self.cache.record([.personFolder(id: "ila", name: "Ila")], in: ItemID.persons, enumerating: true)
            try await self.cache.record([FileProviderItem(asset: first, parent: ila)], in: ila, enumerating: true)
            try await self.cache.record([.countryFolder("Utahland")], in: ItemID.places, enumerating: true)
            try await self.cache.record([.cityFolder(country: "Utahland", city: "Moab")], in: ItemID.country("Utahland"), enumerating: true)
            try await self.cache.record([FileProviderItem(asset: first, parent: city)], in: city, enumerating: true)
        }
        _ = try await check()
        server.set(photo("b", city: "Moab"), photo("c", city: "Provo"))
        server.people = ["ila": ("Ila", ["a", "b"])]
        let changes = try await check()
        let added = Set(changes.updates.map { ItemID.asset($0.asset.id, parent: $0.parent) })
        XCTAssertTrue(added.isSuperset(of: [ItemID.asset("b", parent: ila), ItemID.asset("b", parent: city)]))
        XCTAssertEqual(changes.folderUpdates.map(\.filename), ["Provo"])
    }

    func testUnfinishedUploadWaitsForItsSize() async throws {
        server.set(photo("a"))
        try await openFolders(march: [photo("a")])
        _ = try await check()
        server.set(photo("new", size: nil))
        let early = try await check()
        XCTAssertTrue(early.updates.isEmpty)
        server.set(photo("new"))
        let finished = try await check()
        XCTAssertEqual(finished.updates.map(\.asset.id), ["new"])
    }

    func testUnreachableServerChangesNothingAndIsRetried() async throws {
        server.set(photo("a"))
        server.albums = ["album": ("Trip", ["a"])]
        try await openFolders(march: [photo("a")], album: [photo("a")])
        _ = try await check()
        server.set(photo("b"))
        server.failure = URLError(.notConnectedToInternet)
        let offline = try await check(3)
        XCTAssertTrue(offline.updates.isEmpty && offline.deletedIdentifiers.isEmpty)
        server.failure = nil
        let online = try await check()
        XCTAssertEqual(online.updates.map(\.asset.id), ["b"])
    }

    func testMissingPeoplePermissionDoesNotStopTheRest() async throws {
        server.set(photo("a"))
        server.peopleFailure = URLError(.badServerResponse)
        try await openFolders(march: [photo("a")])
        _ = try await check()
        server.set(photo("b"))
        let changes = try await check()
        XCTAssertEqual(changes.updates.map(\.asset.id), ["b"])
    }

    func testAsksTheServerAtMostEveryTwentySeconds() async throws {
        server.set(photo("a"))
        try await openFolders(march: [photo("a")])
        _ = try await check()
        let asked = server.changeRequests
        try await cache.withRequest {
            for _ in 0..<5 { try await self.sync.run(options: self.options) }
        }
        XCTAssertEqual(server.changeRequests, asked)
    }

    func testMidnightOnTheFirstBelongsToOneMonth() async throws {
        let newYear = photo("new year", date: "2003-01-01T00:00:00.000Z")
        XCTAssertFalse(ImmichClient.isTaken(newYear, inMonth: "2002-12"))
        XCTAssertTrue(ImmichClient.isTaken(newYear, inMonth: "2003-01"))

        // Indexed twice by an earlier version.
        let (december, january) = (ItemID.month("2002-12"), ItemID.month("2003-01"))
        let eve = photo("eve", date: "2002-12-31T10:00:00.000Z")
        server.set(newYear, eve)
        server.forgetChanges()
        try await openFolders(march: [])
        try await cache.withRequest {
            try await self.cache.record([eve, newYear].map { FileProviderItem(asset: $0, parent: december) }, in: december, enumerating: true)
            try await self.cache.record([FileProviderItem(asset: newYear, parent: january)], in: january, enumerating: true)
        }
        _ = try await check(4)
        let (first, second) = try await (ids(in: december), ids(in: january))
        XCTAssertEqual(first, ["eve"])
        XCTAssertEqual(second, ["new year"])
    }

    func testReadsServerDates() {
        XCTAssertEqual(ImmichClient.httpDate("Thu, 01 Jan 1970 00:01:00 GMT"), Date(timeIntervalSince1970: 60))
        XCTAssertNil(ImmichClient.httpDate("yesterday"))
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date(timeIntervalSince1970: 1_800_000_000)
    var now: Date { lock.withLock { date } }
    func advance(_ seconds: TimeInterval) { lock.withLock { date += seconds } }
}

/// Keeps a small library. `changes` reports everything set or trashed, as the overlap does.
private final class FakeServer: RemoteLibrary, @unchecked Sendable {
    private var assets: [String: RemoteAsset] = [:]
    var albums: [String: (name: String, members: Set<String>)] = [:]
    var people: [String: (name: String, members: Set<String>)] = [:]
    var extraCounts: [String: Int] = [:]
    var skippedInListings: Set<String> = []
    var failure: Error?
    var peopleFailure: Error?
    private(set) var monthRequests = 0
    private(set) var changeRequests = 0
    private(set) var deepestPage = 0
    private var changed: Set<String> = []

    func set(_ assets: ImmichAsset...) { set(assets) }
    func set(_ new: [ImmichAsset]) {
        for asset in new { assets[asset.id] = RemoteAsset(asset: asset); changed.insert(asset.id) }
    }
    func trash(_ id: String) {
        assets[id] = RemoteAsset(asset: assets[id]!.asset, isTrashed: true)
        changed.insert(id)
    }
    func forgetChanges() { changed = [] }
    func erase(_ id: String) { assets[id] = nil; changed.remove(id) }

    private func live(_ include: (ImmichAsset) -> Bool) -> [ImmichAsset] {
        assets.values.filter { $0.isInTimeline && include($0.asset) }.map(\.asset).sorted { $0.id < $1.id }
    }

    private func page(_ all: [ImmichAsset], _ page: Int, _ size: Int) throws -> ImmichClient.AssetPage {
        if let failure { throw failure }
        let listed = all.filter { !skippedInListings.contains($0.id) }
        let end = min(page * size, listed.count)
        return .init(assets: Array(listed[min((page - 1) * size, end)..<end]),
                     nextPage: end < listed.count ? page + 1 : nil, total: nil)
    }

    func changedAssets(since: Date, page: Int) async throws -> RemoteChangePage {
        if let failure { throw failure }
        changeRequests += 1
        return RemoteChangePage(assets: changed.compactMap { assets[$0] }, nextPage: nil,
                                serverDate: Date(timeIntervalSince1970: 1_800_000_000))
    }
    func remoteAsset(id: String) async throws -> RemoteAsset? {
        if let failure { throw failure }
        return assets[id]
    }
    func monthBuckets() async throws -> [ImmichTimeBucket] {
        if let failure { throw failure }
        var counts = extraCounts
        for asset in live({ _ in true }) { counts[String(asset.fileCreatedAt!.prefix(7)), default: 0] += 1 }
        return counts.map { ImmichTimeBucket(timeBucket: "\($0.key)-01", count: $0.value) }
    }
    func albums() async throws -> [ImmichAlbum] {
        if let failure { throw failure }
        return albums.map { id, album in
            ImmichAlbum(id: id, albumName: album.name, assetCount: live { album.members.contains($0.id) }.count,
                        updatedAt: album.members.sorted().joined())
        }
    }
    func people() async throws -> [ImmichPerson] {
        if let error = failure ?? peopleFailure { throw error }
        return people.map { ImmichPerson(id: $0.key, name: $0.value.name, numberOfAssets: nil, isHidden: nil) }
    }
    func personAssetCount(id: String) async throws -> Int { people[id]?.members.count ?? 0 }
    func assets(inMonth month: String, takenBefore: String?, page: Int, size: Int) async throws -> ImmichClient.AssetPage {
        monthRequests += 1
        deepestPage = max(deepestPage, page)
        let found = live { $0.fileCreatedAt!.hasPrefix(month) && $0.fileCreatedAt! <= takenBefore ?? "9" }
        return try self.page(found.sorted { $0.fileCreatedAt! > $1.fileCreatedAt! }, page, size)
    }
    func assets(inAlbum albumId: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage {
        guard let album = albums[albumId] else { throw URLError(.badServerResponse) }
        return try self.page(live { album.members.contains($0.id) }, page, size)
    }
    func assets(forPerson personId: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage {
        try self.page(live { self.people[personId]!.members.contains($0.id) }, page, size)
    }
    func assets(inCity city: String, country: String, page: Int, size: Int) async throws -> ImmichClient.AssetPage {
        try self.page(live { $0.exifInfo?.city == city }, page, size)
    }
}
