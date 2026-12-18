import FileProvider
import XCTest

final class FileProviderErrorsTests: XCTestCase {
    func testOnlySupportedDomainsLeaveTheExtension() {
        let missing = URLError(.fileDoesNotExist).fileProviderSupported as NSError
        XCTAssertEqual(missing.domain, NSCocoaErrorDomain)
        XCTAssertEqual(missing.localizedDescription, "The original file is missing on the Immich server.")
        XCTAssertEqual((URLError(.timedOut).fileProviderSupported as NSError).domain, NSCocoaErrorDomain)
        XCTAssertEqual((CancellationError().fileProviderSupported as? CocoaError)?.code, .userCancelled)
        XCTAssertEqual((NSFileProviderError(.pageExpired).fileProviderSupported as? NSFileProviderError)?.code, .pageExpired)
    }
}
