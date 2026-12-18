import Foundation
import Observation

/// Checks GitHub for a newer published release. This is *not* an auto-updater: it
/// only reports whether a newer version exists and points at the download page.
///
/// Only this fork's releases (tags `vX.Y.Z`) count: upstream builds lack the fork's
/// features, so offering one would be a downgrade. We read the latest release via the
/// unauthenticated GitHub API (60 req/h per IP is plenty for a daily check).
@MainActor
@Observable
final class UpdateChecker {
    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case updateAvailable(latest: String)
        case failed
    }

    static let shared = UpdateChecker()

    private(set) var state: State = .idle

    /// How often to re-check while the app runs. Once a day is plenty for a long-lived
    /// menu bar app (the check is also run immediately on `start()`).
    private let interval: Duration = .seconds(24 * 60 * 60)
    private var pollTask: Task<Void, Never>?

    /// Checks now and then re-checks daily. Call once on launch.
    func start() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.check()
                try? await Task.sleep(for: self?.interval ?? .seconds(24 * 60 * 60))
            }
        }
    }

    private static let repository = "dustin-olenslager/immich-desktop-app-mac"

    static let downloadPageURL = URL(string: "https://github.com/\(repository)/releases")!

    static let latestReleaseAPI = URL(
        string: "https://api.github.com/repos/\(repository)/releases/latest")!

    private struct Release: Decodable { let tag_name: String }

    /// The running app's marketing version (CFBundleShortVersionString).
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func check() async {
        state = .checking
        do {
            var request = URLRequest(url: Self.latestReleaseAPI)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            state = try Self.state(status: status, body: data, current: Self.currentVersion)
        } catch {
            state = .failed
        }
    }

    static func state(status: Int, body: Data, current: String) throws -> State {
        // GitHub answers 404 while the repository has no published release.
        if status == 404 { return .upToDate }
        guard status == 200 else { return .failed }
        let latest = normalize(try JSONDecoder().decode(Release.self, from: body).tag_name)
        return isNewer(latest, than: current) ? .updateAvailable(latest: latest) : .upToDate
    }

    /// Numeric, so 2.0.10 is newer than 2.0.9 and 2.1 equals 2.1.0.
    static func isNewer(_ version: String, than current: String) -> Bool {
        let new = components(version), old = components(current)
        for index in 0..<max(new.count, old.count) {
            let left = index < new.count ? new[index] : 0
            let right = index < old.count ? old[index] : 0
            if left != right { return left > right }
        }
        return false
    }

    private static func components(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0.prefix(while: \.isNumber)) ?? 0 }
    }

    /// Strip a leading "v" from a tag like "v0.2.0".
    private static func normalize(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }
}
