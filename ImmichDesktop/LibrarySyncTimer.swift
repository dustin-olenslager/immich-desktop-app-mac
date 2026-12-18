import AppKit

/// Wakes the Finder extension regularly, and right after the Mac wakes, so it asks the
/// server for changes made elsewhere. macOS only runs the extension when Finder needs it.
@MainActor
final class LibrarySyncTimer {
    static let shared = LibrarySyncTimer()

    private static let interval: Duration = .seconds(60)
    private var task: Task<Void, Never>?
    private var wakeObserver: NSObjectProtocol?

    func start() {
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { LibrarySyncTimer.shared.start() }
            }
        }
        task?.cancel()
        task = Task {
            while !Task.isCancelled {
                if AppConfig.isConfigured { await DomainManager.signalLibrarySync() }
                try? await Task.sleep(for: Self.interval)
            }
        }
    }
}
