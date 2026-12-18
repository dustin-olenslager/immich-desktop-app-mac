import XCTest
@testable import ImmichDesktop

@MainActor
final class LibraryHealthTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "LibraryHealthTests"
    private var report = LibraryHealth()
    private var error: Error?

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: suite)
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    /// A new one stands for the next launch.
    private func monitor(key: String = "k") -> LibraryHealthMonitor {
        LibraryHealthMonitor(client: { ImmichClient(serverURL: "https://example.test", apiKey: key) }, defaults: defaults) { _ in
            if let error = self.error { throw error }
            return self.report
        }
    }

    func testWarnsOnlyWhenItGetsWorse() async throws {
        let first = monitor()
        try await first.check()
        XCTAssertFalse(first.needsAttention)

        report = LibraryHealth(missing: 3)
        try await first.check()
        XCTAssertTrue(first.needsAttention)
        first.markSeen()

        let later = monitor()
        try await later.check()
        XCTAssertFalse(later.needsAttention, "already seen, also after a relaunch")

        report = LibraryHealth(missing: 2, mismatched: 1)
        try await later.check()
        XCTAssertTrue(later.needsAttention, "a new kind of problem is not hidden by a repair")
    }

    func testReturningProblemWarnsAgain() async throws {
        let monitor = monitor()
        report = LibraryHealth(missing: 5)
        try await monitor.check()
        monitor.markSeen()
        report = LibraryHealth()
        try await monitor.check()
        report = LibraryHealth(missing: 5)
        try await monitor.check()
        XCTAssertTrue(monitor.needsAttention)
    }

    func testFailedCheckKeepsTheLastAnswer() async throws {
        let monitor = monitor()
        report = LibraryHealth(missing: 1)
        try await monitor.check()
        error = LibraryHealthError.unavailable
        do { try await monitor.check(); XCTFail("expected an error") } catch {}
        XCTAssertTrue(monitor.needsAttention)
        XCTAssertEqual(monitor.health, report)
    }

    func testSeenBelongsToOneConnection() async throws {
        report = LibraryHealth(missing: 1)
        let one = monitor()
        try await one.check()
        one.markSeen()
        let other = monitor(key: "other")
        try await other.check()
        XCTAssertTrue(other.needsAttention)
    }

    func testReadsWhetherTheServerIsStillChecking() throws {
        func queue(_ active: Int, _ waiting: Int) -> Data {
            Data(#"{"backupDatabase":{"x":1},"integrityCheck":{"jobCounts":{"active":\#(active),"waiting":\#(waiting),"delayed":0,"failed":2,"completed":9,"paused":0}}}"#.utf8)
        }
        XCTAssertTrue(try HealthQueue.isBusy(queue(1, 0)))
        XCTAssertTrue(try HealthQueue.isBusy(queue(0, 3)))
        XCTAssertFalse(try HealthQueue.isBusy(queue(0, 0)), "failed jobs are over")
        XCTAssertThrowsError(try HealthQueue.isBusy(Data("{}".utf8)))
    }

    func testDecodesReportItems() throws {
        let json = #"[{"id":"1","type":"missing_file","path":"/data/a/IMG_1.jpg","assetId":"a","fileAssetId":null},{"id":"2","type":"missing_file","path":"/data/t/x.webp","fileAssetId":"a"},{"id":"3","type":"missing_file","path":"/p"}]"#
        let items = try JSONDecoder().decode([HealthReportItem].self, from: Data(json.utf8))
        XCTAssertEqual(items.map(\.filename), ["IMG_1.jpg", "x.webp", "p"])
        XCTAssertEqual(items.map(\.isOriginal), [true, false, true])
    }
}
