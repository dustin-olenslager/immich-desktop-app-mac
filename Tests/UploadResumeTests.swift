import XCTest
@testable import ImmichDesktop

@MainActor
final class UploadResumeTests: XCTestCase {
    private var folder: URL!
    private var server: FakeUploads!
    private var connection = ImmichClient(serverURL: "https://example.test", apiKey: "one")!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        server = FakeUploads()
    }

    override func tearDown() async throws { try FileManager.default.removeItem(at: folder) }

    private var store: UploadQueueStore {
        UploadQueueStore(directory: folder.appendingPathComponent("queue"), bookmarks: .init(
            make: { try $0.bookmarkData() },
            resolve: {
                var stale = false
                return (try URL(resolvingBookmarkData: $0, bookmarkDataIsStale: &stale), stale)
            }))
    }

    /// A new one stands for the next launch of the app.
    private func launch() -> UploadBatch {
        let (server, connection) = (server!, connection)
        return UploadBatch(store: store, environment: .init(
            client: { connection }, begin: { _ in nil },
            upload: { _, url, _, _ in try await server.upload(url) }, recordCompletion: { _, _ in }))
    }

    private func file(_ name: String) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func drop(_ urls: [URL], on batch: UploadBatch) {
        XCTAssertTrue(batch.start(providers: urls.map { NSItemProvider(object: $0 as NSURL) }))
    }

    private func wait(_ what: String, until condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out: \(what)")
    }

    /// Two files done, the third being sent, the fourth waiting.
    private func dropFourAndStall() async throws -> UploadBatch {
        server.stalls = ["c.jpg"]
        let batch = launch()
        drop(try ["a.jpg", "b.jpg", "c.jpg", "d.jpg"].map(file), on: batch)
        try await wait("all files noted") { batch.resumesAfterRelaunch }
        try await wait("third file") { self.server.started.contains("c.jpg") }
        return batch
    }

    func testQuitPartwayContinuesOnlyUnfinishedFiles() async throws {
        let batch = try await dropFourAndStall()
        let left = Set(store.entries().map(\.filename))
        XCTAssertTrue(left.contains("c.jpg"))
        batch.cancel(keepingUnfinished: true)
        await batch.waitForCompletion()
        XCTAssertEqual(Set(store.entries().map(\.filename)), left)

        server.stalls = []
        let finished = Set(server.finished)
        let next = launch()
        next.resumeUnfinished()
        await next.waitForCompletion()
        XCTAssertEqual(Set(server.finished), ["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        XCTAssertEqual(server.finished.count, 4, "nothing is sent twice")
        XCTAssertEqual(next.completedCount, 4 - finished.count)
        XCTAssertTrue(next.failures.isEmpty && store.entries().isEmpty)
    }

    func testCrashLeavesTheQueueOnDisk() async throws {
        let batch = try await dropFourAndStall()
        // No cancel: the next launch finds whatever was on disk at that moment.
        server.stalls = []
        let next = launch()
        next.resumeUnfinished()
        await next.waitForCompletion()
        XCTAssertEqual(Set(server.finished), ["a.jpg", "b.jpg", "c.jpg", "d.jpg"])
        XCTAssertTrue(store.entries().isEmpty)
        batch.cancel()
        await batch.waitForCompletion()
    }

    func testStopForgetsButRetryRemembersAgain() async throws {
        let batch = try await dropFourAndStall()
        batch.cancel()
        await batch.waitForCompletion()
        XCTAssertTrue(store.entries().isEmpty, "stopping is a decision")
        XCTAssertTrue(batch.canRetry)
        batch.retryFailures()
        XCTAssertFalse(store.entries().isEmpty)
        batch.cancel(keepingUnfinished: true)
        await batch.waitForCompletion()
        XCTAssertFalse(store.entries().isEmpty)
    }

    func testFailedFileIsTriedAgainUntilDismissed() async throws {
        server.errors = ["a.jpg": AssetUploadError.rejected(401, "key")]
        let batch = launch()
        drop([try file("a.jpg")], on: batch)
        await batch.waitForCompletion()
        XCTAssertEqual(batch.failures.count, 1)
        batch.dismissResult()   // what other importers call
        XCTAssertEqual(store.entries().count, 1)

        let next = launch()
        next.resumeUnfinished()
        await next.waitForCompletion()
        XCTAssertEqual(next.failures.count, 1)
        next.dismissResult(forgettingFailures: true)
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testFinalAnswersAreNotRepeated() async throws {
        server.errors = ["a.txt": AssetUploadError.unsupportedFile, "b.jpg": AssetUploadError.trashedDuplicate]
        let batch = launch()
        drop([try file("a.txt"), try file("b.jpg")], on: batch)
        await batch.waitForCompletion()
        XCTAssertEqual(batch.failures.count, 2)
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testNeverSendsFilesToAnotherConnection() async throws {
        let batch = try await dropFourAndStall()
        batch.cancel(keepingUnfinished: true)
        await batch.waitForCompletion()
        let sent = server.started.count
        connection = ImmichClient(serverURL: "https://example.test", apiKey: "two")!
        let next = launch()
        next.resumeUnfinished()
        await next.waitForCompletion()
        XCTAssertEqual(server.started.count, sent)
        XCTAssertFalse(next.failures.isEmpty)
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testMovedFileIsFoundAndMissingFileIsReportedAndKept() async throws {
        server.stalls = ["a.jpg"]
        let (first, second) = (try file("a.jpg"), try file("b.jpg"))
        let batch = launch()
        drop([first, second], on: batch)
        try await wait("both noted") { self.store.entries().count == 2 && !self.server.started.isEmpty }
        batch.cancel(keepingUnfinished: true)
        await batch.waitForCompletion()
        try FileManager.default.moveItem(at: first, to: folder.appendingPathComponent("moved.jpg"))
        try FileManager.default.removeItem(at: second)
        server.stalls = []
        let next = launch()
        next.resumeUnfinished()
        await next.waitForCompletion()
        XCTAssertEqual(server.finished.filter { $0 == "moved.jpg" }.count, 1)
        XCTAssertEqual(next.failures.map(\.filename), ["b.jpg"])
        XCTAssertEqual(store.entries().map(\.filename), ["b.jpg"], "its disk may come back")
    }

    func testOtherImportersAreNotRemembered() async throws {
        let batch = launch()
        server.stalls = ["a.jpg"]
        batch.start(urls: [try file("a.jpg")])
        XCTAssertFalse(batch.resumesAfterRelaunch)
        XCTAssertTrue(store.entries().isEmpty)
        batch.cancel()
        await batch.waitForCompletion()
    }

    func testNothingToResumeStartsNothing() {
        let batch = launch()
        batch.resumeUnfinished()
        XCTAssertFalse(batch.isRunning || batch.hasResult)
    }
}

private final class FakeUploads: @unchecked Sendable {
    private let lock = NSLock()
    private var _started: [String] = [], _finished: [String] = []
    var stalls: Set<String> = []
    var errors: [String: Error] = [:]
    var started: [String] { lock.withLock { _started } }
    var finished: [String] { lock.withLock { _finished } }

    func upload(_ url: URL) async throws -> AssetUploadResult {
        let name = url.lastPathComponent
        lock.withLock { _started.append(name) }
        if let error = errors[name] { throw error }
        if stalls.contains(name) { try await Task.sleep(for: .seconds(60)) }
        lock.withLock { _finished.append(name) }
        return AssetUploadResult(asset: ImmichAsset(id: name, type: "IMAGE", originalFileName: name,
                                                    fileCreatedAt: nil, fileModifiedAt: nil, exifInfo: nil),
                                 alreadyExisted: false)
    }
}
