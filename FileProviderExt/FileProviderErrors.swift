import FileProvider
import Foundation

extension Error {
    /// File Provider accepts only Cocoa and File Provider errors; it replaces any other
    /// with "unsupported error", which hides the reason from Finder and the log.
    /// Cocoa errors are retried later. A missing original must never become
    /// `noSuchItem`: that would remove the Asset from Finder.
    var fileProviderSupported: Error {
        let error = self as NSError
        if error.domain == NSFileProviderErrorDomain { return self }
        if self is CancellationError || (self as? URLError)?.code == .cancelled {
            return CocoaError(.userCancelled)
        }
        if error.domain == NSCocoaErrorDomain { return self }
        let description = (self as? URLError)?.code == .fileDoesNotExist
            ? "The original file is missing on the Immich server."
            : error.localizedDescription
        return NSError(domain: NSCocoaErrorDomain, code: NSFileReadUnknownError, userInfo: [
            NSLocalizedDescriptionKey: description,
            NSUnderlyingErrorKey: error
        ])
    }
}
