import FileProvider
import XCTest

final class AssetMetadataCacheTests: XCTestCase {
    private let connectionID = String(repeating: "a", count: 64)
    private let album = ItemID.album("album")
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private var journal: DeletionJournal {
        DeletionJournal(storageDirectory: directory.appendingPathComponent("journal"))
    }

    private var stateDirectory: URL {
        directory.appendingPathComponent("file-provider-deletions-v2/\(connectionID)/1")
    }

    /// A new instance reads everything from disk, like a restarted extension.
    private func makeCache(signal: @escaping @Sendable (String) async throws -> Void = { _ in }) -> AssetMetadataCache {
        AssetMetadataCache(connectionID: connectionID, configurationVersion: 1, directory: directory,
                           journal: journal, isCurrentConnection: { true },
                           uploadRevision: { "" }, signal: signal)
    }

    private func asset(_ id: String, name: String? = nil, date: String = "2024-03-05T10:00:00.000Z") -> ImmichAsset {
        ImmichAsset(id: id, type: "IMAGE", originalFileName: name ?? "\(id).jpg",
                    fileCreatedAt: date, fileModifiedAt: nil, exifInfo: nil)
    }

    private func items(_ assets: [ImmichAsset], in parent: NSFileProviderItemIdentifier) -> [FileProviderItem] {
        assets.map { FileProviderItem(asset: $0, parent: parent) }
    }

    private func workingSet(_ cache: AssetMetadataCache, size: Int) async throws -> [[FileProviderItem]] {
        var pages: [[FileProviderItem]] = []
        var cursor: Int64?
        repeat {
            let page = try await cache.workingSetPage(after: cursor, size: size)
            pages.append(page.items)
            cursor = page.nextCursor
        } while cursor != nil
        return pages
    }

    func testWorkingSetIsPagedWithoutLosingItems() async throws {
        let cache = makeCache()
        let assets = (0..<2_500).map { asset("a\($0)") }
        let pages = try await cache.withRequest {
            try await cache.record(self.items(assets, in: self.album), in: self.album)
            return try await self.workingSet(cache, size: 1_000)
        }
        XCTAssertEqual(pages.map(\.count), [0, 1_000, 1_000, 500], "folders come first, on their own page")
        XCTAssertEqual(Set(pages.joined().compactMap { $0.assetMetadata?.id }), Set(assets.map(\.id)))
    }

    func testUpdateWhilePagingKeepsEveryItem() async throws {
        let cache = makeCache()
        let assets = (0..<6).map { asset("a\($0)") }
        try await cache.withRequest {
            try await cache.record(self.items(assets, in: self.album), in: self.album)
            let first = try await cache.workingSetPage(after: 0, size: 3)
            try await cache.record(self.items([self.asset("a4", name: "new.jpg")], in: self.album), in: self.album)
            let second = try await cache.workingSetPage(after: first.nextCursor, size: 3)
            XCTAssertEqual((first.items + second.items).compactMap { $0.assetMetadata?.id }.sorted(), assets.map(\.id))
            XCTAssertTrue(second.items.contains { $0.filename == "new.jpg" })
        }
    }

    func testChangesSurviveRestartAndArriveInBatches() async throws {
        let cache = makeCache()
        try await cache.withRequest {
            try await cache.record(self.items([self.asset("a"), self.asset("b"), self.asset("c")], in: self.album), in: self.album)
            try await cache.record(self.items([self.asset("a")], in: self.album), in: self.album)
        }
        let restarted = makeCache()
        try await restarted.withRequest {
            let sequence = try await restarted.currentChangeSequence(configurationVersion: 1)
            XCTAssertEqual(sequence, 3, "an unchanged Asset is not a change")
            let first = try await restarted.changes(after: 0, for: self.album, maximumCount: 2, configurationVersion: 1)
            XCTAssertEqual(Set(first.updates.map(\.asset.id)), ["a", "b"])
            XCTAssertTrue(first.moreComing)
            let second = try await restarted.changes(after: first.anchor, for: .workingSet, maximumCount: 2, configurationVersion: 1)
            XCTAssertEqual(second.updates.map(\.asset.id), ["c"])
            XCTAssertFalse(second.moreComing)
            let ahead = try await restarted.changes(after: 99, for: .workingSet, maximumCount: 2, configurationVersion: 1)
            XCTAssertTrue(ahead.anchorExpired)
        }
    }

    func testPublishedSnapshotReportsRemovedAssets() async throws {
        let cache = makeCache()
        try await cache.withRequest {
            let old = [self.asset("a"), self.asset("b")]
            try await cache.record(self.items(old, in: self.album), in: self.album)
            try await cache.publish(old, for: self.album, generation: "1", configurationVersion: 1)
            let anchor = try await cache.currentChangeSequence(configurationVersion: 1)
            try await cache.publish([self.asset("b")], for: self.album, generation: "2", configurationVersion: 1)
            let changes = try await cache.changes(after: anchor, for: self.album, maximumCount: 10, configurationVersion: 1)
            XCTAssertEqual(changes.deletedIdentifiers, [ItemID.asset("a", parent: self.album)])
            let stale = try await cache.snapshot(for: self.album, generation: "1", configurationVersion: 1)
            XCTAssertNil(stale)
        }
        let restarted = makeCache()
        try await restarted.withRequest {
            let snapshot = try await restarted.snapshot(for: self.album, generation: "2", configurationVersion: 1)
            XCTAssertEqual(snapshot?.assets, [self.asset("b")])
            let fresh = try await restarted.freshSnapshot(for: self.album, configurationVersion: 1, maximumAge: 60)
            XCTAssertEqual(fresh?.generation, "2")
        }
    }

    func testInterruptedEnumerationExpiresAfterRestart() async throws {
        let cache = makeCache()
        try await cache.withRequest {
            try await cache.append([self.asset("a")], pageNumber: 1, finalPage: false, for: self.album,
                                   generation: "1", configurationVersion: 1)
        }
        let restarted = makeCache()
        do {
            try await restarted.withRequest {
                try await restarted.append([self.asset("b")], pageNumber: 2, finalPage: true, for: self.album,
                                           generation: "1", configurationVersion: 1)
            }
            XCTFail("expected an expired page")
        } catch { XCTAssertEqual((error as? NSFileProviderError)?.code, .pageExpired) }
        try await cache.withRequest {
            try await cache.append([self.asset("a"), self.asset("b")], pageNumber: 2, finalPage: true, for: self.album,
                                   generation: "1", configurationVersion: 1)
            let snapshot = try await cache.snapshot(for: self.album, generation: "1", configurationVersion: 1)
            XCTAssertEqual(snapshot?.assets.map(\.id), ["a", "b"])
        }
    }

    func testConfirmedDeletionRemovesEveryOccurrenceAndFencesOldRequests() async throws {
        let signalled = Signals()
        let cache = makeCache { await signalled.add($0) }
        let month = ItemID.month("2024-03")
        let id = UUID()
        try await cache.withRequest {
            try await cache.record(self.items([self.asset("a"), self.asset("b")], in: self.album), in: self.album)
            try await cache.record(self.items([self.asset("a")], in: month), in: month)
            try self.journal.confirm(asset: .init(id: id, assetID: "a", originalFileName: "a.jpg"),
                                     connectionID: self.connectionID)
            do {
                try await cache.validateRequest()
                XCTFail("expected the running request to expire")
            } catch { XCTAssertEqual((error as? NSFileProviderError)?.code, .pageExpired) }
        }
        try await cache.withRequest {
            let changes = try await cache.changes(after: 2, for: .workingSet, maximumCount: 10, configurationVersion: 1)
            XCTAssertEqual(Set(changes.deletedIdentifiers),
                           [ItemID.asset("a", parent: self.album), ItemID.asset("a", parent: month)])
            let folder = try await cache.changes(after: 2, for: self.album, maximumCount: 10, configurationVersion: 1)
            XCTAssertTrue(folder.anchorExpired)
            let deleted = try await cache.needsActiveVerification(assetID: "a")
            XCTAssertTrue(deleted)
            let left = try await self.workingSet(cache, size: 10).joined().compactMap { $0.assetMetadata?.id }
            XCTAssertEqual(left, ["b"])
        }
        let raws = await signalled.values
        XCTAssertTrue(raws.isSuperset(of: [album.rawValue, month.rawValue, NSFileProviderItemIdentifier.workingSet.rawValue]))
    }

    func testVanishedFolderRemovesItsContents() async throws {
        let cache = makeCache()
        let year = ItemID.year("2024"), month = ItemID.month("2024-03")
        try await cache.withRequest {
            try await cache.record([.yearFolder("2024"), .yearFolder("2023")], in: ItemID.timeline, enumerating: true)
            try await cache.record(self.items([self.asset("a")], in: month), in: month, enumerating: true)
            let anchor = try await cache.currentChangeSequence(configurationVersion: 1)
            try await cache.record([.yearFolder("2023")], in: ItemID.timeline, enumerating: true)
            let changes = try await cache.changes(after: anchor, for: .workingSet, maximumCount: 10, configurationVersion: 1)
            XCTAssertEqual(Set(changes.deletedIdentifiers), [ItemID.asset("a", parent: month), year, month])
        }
    }

    func testImportsTheFormerStateFileOnce() async throws {
        try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
        let stateURL = stateDirectory.appendingPathComponent("state.json")
        let raw = ItemID.asset("a", parent: album).rawValue
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(asset("a")))
        let state: [String: Any] = [
            "epoch": "E", "receipts": [UUID().uuidString], "deletedAssetIDs": ["gone"],
            "snapshots": [album.rawValue: ["generation": "g", "createdAt": Date().timeIntervalSinceReferenceDate, "assets": [encoded]]],
            "drafts": ["abandoned": [encoded]],
            "occurrences": [raw: ["parent": album.rawValue, "asset": encoded]],
            "containers": [album.rawValue, "root"],
            "changes": [["sequence": 7, "parent": album.rawValue, "asset": encoded]],
            "sequence": 9, "minimumSequence": 7, "lastDeletionSequence": 3, "pendingSignals": [String](),
            "uploadRevision": "", "appliedUploadAssetIDs": ["up"]
        ]
        try JSONSerialization.data(withJSONObject: state).write(to: stateURL)
        for _ in 0..<2 {
            let cache = makeCache()
            try await cache.withRequest {
                let sequence = try await cache.currentChangeSequence(configurationVersion: 1)
                XCTAssertEqual(sequence, 9, "Finder's saved anchors stay valid")
                let changes = try await cache.changes(after: 6, for: self.album, maximumCount: 10, configurationVersion: 1)
                XCTAssertEqual(changes.updates.map(\.asset.id), ["a"])
                let snapshot = try await cache.snapshot(for: self.album, generation: "g", configurationVersion: 1)
                XCTAssertEqual(snapshot?.assets, [self.asset("a")])
                let deleted = try await cache.needsActiveVerification(assetID: "gone")
                let applied = try await cache.hasAppliedUpload(assetID: "up")
                XCTAssertTrue(deleted && applied)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: stateURL.path))
        }
    }

    private actor Signals {
        private(set) var values: Set<String> = []
        func add(_ value: String) { values.insert(value) }
    }
}
