import XCTest
@testable import ImmichDesktop

/// Real folders and file events; only the server is fake.
@MainActor
final class WatchedFolderBackupTests: XCTestCase {
    private var directory: URL!
    private var root: URL!
    private var server: Server!
    private var batch: UploadBatch!
    private var backup: WatchedFolderBackup!

    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var _names: [String] = []
        var names: [String] { lock.withLock { _names } }
        var error: Error?
        var stallAfter = Int.max
        func upload(_ url: URL) async throws -> AssetUploadResult {
            if let error { throw error }
            if names.count >= stallAfter { try await Task.sleep(for: .seconds(60)) }
            lock.withLock { _names.append(url.lastPathComponent) }
            return AssetUploadResult(asset: ImmichAsset(id: url.path, type: "IMAGE", originalFileName: url.lastPathComponent,
                                                        fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil), alreadyExisted: false)
        }
    }

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        root = directory.appendingPathComponent("Watched")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        server = Server()
        launch()
    }

    override func tearDown() async throws {
        batch.cancel()
        backup.stop()
        try FileManager.default.removeItem(at: directory)
    }

    private func launch() {
        let server = server!
        batch = UploadBatch(store: UploadQueueStore(directory: directory.appendingPathComponent("queue")), environment: .init(
            client: { ImmichClient(serverURL: "https://example.test", apiKey: "k") }, begin: { _ in nil },
            upload: { _, url, _, _ in try await server.upload(url) }, recordCompletion: { _, _ in }))
        backup = WatchedFolderBackup(store: .init(fileURL: directory.appendingPathComponent("folders.json")), uploadBatch: batch,
            bookmarks: .init(make: { try $0.bookmarkData() }, resolve: {
                var stale = false
                return (try URL(resolvingBookmarkData: $0, bookmarkDataIsStale: &stale), stale)
            }, access: { _ in true }))
    }

    private func write(_ path: String, in folder: URL? = nil, age: TimeInterval = 1_000) throws {
        let url = (folder ?? root).appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(path.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age)], ofItemAtPath: url.path)
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<400 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("timed out: \(what), uploaded \(server.names)")
    }

    func testExistingFilesAreUploadedOnlyWhenAskedFor() async throws {
        try write("old.jpg"); try write("sub/deep.jpg"); try write("notes.txt")
        try write("Library.photoslibrary/inside.jpg"); try write(".hidden/secret.jpg")
        let id = try XCTUnwrap(backup.add(root, includingSubfolders: true))
        let count = await backup.countExisting(in: id)
        XCTAssertEqual(count, 2)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(server.names, [])
        backup.uploadExisting(in: id)
        try await wait("existing files") { self.backup.folders[0].existingDoneUntil == nil }
        XCTAssertEqual(Set(server.names), ["old.jpg", "deep.jpg"])
        XCTAssertNil(backup.existing[id])
    }

    func testExistingFilesContinueAfterRelaunch() async throws {
        for n in 0..<250 { try write("p\(n).jpg", age: TimeInterval(10_000 - n)) }
        server.stallAfter = 220
        let id = try XCTUnwrap(backup.add(root))
        backup.uploadExisting(in: id)
        try await wait("stall") { self.server.names.count == 220 }
        XCTAssertTrue(batch.resumesAfterRelaunch)
        batch.cancel(keepingUnfinished: true)
        backup.stop()
        await batch.waitForCompletion()
        server.stallAfter = .max
        launch()
        backup.start()
        try await wait("the rest") { self.backup.folders[0].existingDoneUntil == nil }
        XCTAssertEqual(Set(server.names).count, 250)
        XCTAssertEqual(server.names.count, 270, "only the unfinished part is offered again")
    }

    func testRefusedKeyKeepsThePlace() async throws {
        try write("a.jpg")
        server.error = AssetUploadError.rejected(401, "key")
        let id = try XCTUnwrap(backup.add(root))
        backup.uploadExisting(in: id)
        try await wait("pause") { self.backup.lastError != nil }
        XCTAssertNotNil(backup.folders[0].existingDoneUntil)
    }

    func testOneBadFileDoesNotHoldUpTheRest() async throws {
        try write("a.jpg")
        server.error = AssetUploadError.trashedDuplicate
        let id = try XCTUnwrap(backup.add(root))
        backup.uploadExisting(in: id)
        try await wait("finish") { self.backup.folders[0].existingDoneUntil == nil }
        XCTAssertNil(backup.lastError)
    }

    func testNewFilesInSubfoldersAndMovedInFolders() async throws {
        let outside = directory.appendingPathComponent("Trip")
        try write("moved.jpg", in: outside); try write("day 2/moved deep.jpg", in: outside)
        try write("sub/before.jpg")
        XCTAssertNotNil(backup.add(root, includingSubfolders: true))
        try await Task.sleep(for: .milliseconds(700))
        try write("sub/new.jpg", age: 0)
        try FileManager.default.moveItem(at: outside, to: root.appendingPathComponent("Trip"))
        try await wait("new files") { self.server.names.count >= 3 }
        XCTAssertEqual(Set(server.names), ["new.jpg", "moved.jpg", "moved deep.jpg"])
    }

    func testSubfoldersAreIgnoredUnlessIncluded() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
        XCTAssertNotNil(backup.add(root))
        try await Task.sleep(for: .milliseconds(700))
        try write("sub/no.jpg", age: 0); try write("yes.jpg", age: 0)
        try await wait("top file") { !self.server.names.isEmpty }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(server.names, ["yes.jpg"])
    }

    func testFilesFromJustBeforeWatchingAreNotNew() async throws {
        try write("sub/before.jpg"); try write("top.jpg")
        XCTAssertNotNil(backup.add(root, includingSubfolders: true))
        try await Task.sleep(for: .milliseconds(500))
        try write("sub/after.jpg")   // an old photo copied in now
        try await wait("copied file") { !self.server.names.isEmpty }
        try await Task.sleep(for: .seconds(1))
        XCTAssertEqual(server.names, ["after.jpg"])
    }

    func testPartsNeverSplitFilesWithOneDate() {
        let dates = [1, 2, 2, 2, 3].map { Date(timeIntervalSince1970: $0) }
        var files = ExistingFiles(dates.enumerated().map { .init(url: URL(fileURLWithPath: "/\($0)"), modified: $1) })
        let first = files.nextPart(size: 2)
        XCTAssertEqual(first.count, 4)
        files.finish(first)
        XCTAssertEqual(files.doneCount, 4)
        files.finish(files.nextPart(size: 2))
        XCTAssertTrue(files.remaining.isEmpty)
    }

    func testFoldersSavedByEarlierVersionsStillLoad() throws {
        let old = #"{"id":"\#(UUID().uuidString)","path":"/x","bookmark":"","isEnabled":true,"watermark":0}"#
        let folder = try JSONDecoder().decode(WatchedFolder.self, from: Data(old.utf8))
        XCTAssertNil(folder.includesSubfolders)
        XCTAssertNil(folder.existingDoneUntil)
    }
}
