import Foundation
import Observation

/// What the server's own nightly integrity checks found. Immich keeps these reports for
/// administrators but never points them out.
struct LibraryHealth: Equatable, Codable {
    /// Files the library lists but the disk does not have.
    var missing = 0
    /// Originals whose contents are not what was uploaded.
    var mismatched = 0

    var problems: Int { missing + mismatched }

    /// Whether anything got worse than what the user has already seen.
    func isWorse(than seen: LibraryHealth) -> Bool {
        missing > seen.missing || mismatched > seen.mismatched
    }

    /// Repairs lower what counts as seen, so the same problem warns again if it returns.
    func lowering(_ seen: LibraryHealth) -> LibraryHealth {
        LibraryHealth(missing: min(missing, seen.missing), mismatched: min(mismatched, seen.mismatched))
    }
}

struct HealthReportItem: Decodable, Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case missing = "missing_file", mismatched = "checksum_mismatch"
        var id: Self { self }
    }

    let id: String
    let path: String
    let assetId: String?
    /// Set when the file is a thumbnail or converted video, which Immich can make again.
    let fileAssetId: String?

    var filename: String { (path as NSString).lastPathComponent }
    var isOriginal: Bool { fileAssetId == nil }
}

enum HealthQueue {
    static func isBusy(_ jobs: Data) throws -> Bool {
        struct Queue: Decodable {
            struct Counts: Decodable { let active: Int; let waiting: Int; let delayed: Int }
            let jobCounts: Counts
        }
        struct Queues: Decodable { let integrityCheck: Queue? }
        guard let counts = try JSONDecoder().decode(Queues.self, from: jobs).integrityCheck?.jobCounts else {
            throw LibraryHealthError.unavailable
        }
        return counts.active + counts.waiting + counts.delayed > 0
    }
}

enum LibraryHealthError: LocalizedError {
    case unavailable
    var errorDescription: String? {
        "This needs a server that checks its files (Immich 3.3 does) and an API key that belongs to an administrator."
    }
}

extension ImmichClient {
    func libraryHealth() async throws -> LibraryHealth {
        struct Summary: Decodable { let missing_file: Int; let checksum_mismatch: Int }
        let summary = try JSONDecoder().decode(Summary.self, from: await healthData(request("admin/integrity/summary")))
        return LibraryHealth(missing: summary.missing_file, mismatched: summary.checksum_mismatch)
    }

    func healthReport(_ kind: HealthReportItem.Kind, after cursor: String? = nil,
                      limit: Int = 200) async throws -> (items: [HealthReportItem], next: String?) {
        struct Page: Decodable { let items: [HealthReportItem]; let nextCursor: String? }
        var query = URLComponents()
        query.queryItems = [.init(name: "type", value: kind.rawValue), .init(name: "limit", value: String(limit))]
            + (cursor.map { [.init(name: "cursor", value: $0)] } ?? [])
        let page = try JSONDecoder().decode(Page.self, from: await healthData(
            request("admin/integrity/report?" + (query.percentEncodedQuery ?? ""))))
        return (page.items, page.nextCursor)
    }

    /// Has the server look again at the files it reported. Changes no photo: repaired
    /// files leave the report. New problems are only found by the nightly check.
    func recheckReportedFiles() async throws {
        for name in ["integrity-missing-files-refresh", "integrity-checksum-mismatch-refresh"] {
            var req = request("jobs")
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["name": name])
            _ = try await healthData(req)
        }
    }

    /// Whether the server still works on its checks; a few hundred videos take minutes.
    func isCheckingFiles() async throws -> Bool {
        try HealthQueue.isBusy(await healthData(request("jobs")))
    }

    private func healthData(_ req: URLRequest) async throws -> Data {
        let (data, response) = try await session.data(for: req)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200...299: return data
        case 400, 401, 403, 404: throw LibraryHealthError.unavailable
        default: throw URLError(.badServerResponse)
        }
    }
}

/// Reads the server's report a few times a day and remembers what the user has seen, so
/// the menu bar only speaks up when something got worse.
@MainActor
@Observable
final class LibraryHealthMonitor {
    static let shared = LibraryHealthMonitor()

    private(set) var health: LibraryHealth?
    private(set) var needsAttention = false

    private let client: () -> ImmichClient?
    private let fetch: (ImmichClient) async throws -> LibraryHealth
    private let defaults: UserDefaults
    @ObservationIgnored private var task: Task<Void, Never>?
    private static let interval: Duration = .seconds(6 * 60 * 60)

    init(client: @escaping () -> ImmichClient? = { ImmichClient() }, defaults: UserDefaults = .standard,
         fetch: @escaping (ImmichClient) async throws -> LibraryHealth = { try await $0.libraryHealth() }) {
        self.client = client
        self.defaults = defaults
        self.fetch = fetch
    }

    func start() {
        task?.cancel()
        task = Task { [weak self] in
            while !Task.isCancelled {
                try? await self?.check()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    /// An unreachable server or missing permission says nothing about the library.
    func check() async throws {
        guard let client = client() else { return }
        let health = try await fetch(client)
        let key = key(client)
        let seen = health.lowering(seen(key))
        save(seen, key)
        self.health = health
        needsAttention = health.isWorse(than: seen)
    }

    func markSeen() {
        guard let client = client(), let health else { return }
        save(health, key(client))
        needsAttention = false
    }

    private func key(_ client: ImmichClient) -> String { "libraryHealthSeen." + client.connectionID }
    private func seen(_ key: String) -> LibraryHealth {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(LibraryHealth.self, from: $0) } ?? LibraryHealth()
    }
    private func save(_ seen: LibraryHealth, _ key: String) {
        defaults.set(try? JSONEncoder().encode(seen), forKey: key)
    }
}
