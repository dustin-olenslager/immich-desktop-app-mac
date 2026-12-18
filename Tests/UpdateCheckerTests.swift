import XCTest
@testable import ImmichDesktop

@MainActor
final class UpdateCheckerTests: XCTestCase {
    private func state(_ status: Int, tag: String = "v2.0.1", current: String = "2.0.1") throws -> UpdateChecker.State {
        try UpdateChecker.state(status: status, body: Data(#"{"tag_name":"\#(tag)"}"#.utf8), current: current)
    }

    func testChecksThisForkOnly() {
        for url in [UpdateChecker.latestReleaseAPI, UpdateChecker.downloadPageURL] {
            XCTAssertTrue(url.path.contains("dustin-olenslager/immich-desktop-app-mac"))
        }
    }

    func testNoPublishedReleaseIsUpToDate() throws {
        XCTAssertEqual(try state(404), .upToDate)
    }

    func testServerErrorFails() throws {
        XCTAssertEqual(try state(403), .failed)
    }

    func testOnlyNewerVersionsAreOffered() throws {
        XCTAssertEqual(try state(200), .upToDate)
        XCTAssertEqual(try state(200, tag: "v2.0.0"), .upToDate)
        XCTAssertEqual(try state(200, tag: "v2.0.1.0"), .upToDate)
        XCTAssertEqual(try state(200, tag: "v2.1.0"), .updateAvailable(latest: "2.1.0"))
        XCTAssertEqual(try state(200, tag: "v2.0.10", current: "2.0.9"), .updateAvailable(latest: "2.0.10"))
    }
}
