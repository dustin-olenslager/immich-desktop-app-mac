import Foundation

/// An Asset as the server reports it now, trashed ones included.
struct RemoteAsset: Decodable, Sendable {
    let asset: ImmichAsset
    let isTrashed: Bool

    init(asset: ImmichAsset, isTrashed: Bool = false) {
        self.asset = asset
        self.isTrashed = isTrashed
    }

    private enum CodingKeys: String, CodingKey { case isTrashed }

    init(from decoder: Decoder) throws {
        asset = try ImmichAsset(from: decoder)
        isTrashed = try decoder.container(keyedBy: CodingKeys.self)
            .decodeIfPresent(Bool.self, forKey: .isTrashed) ?? false
    }

    /// Shown under All Photos, people and places.
    var isInTimeline: Bool { !isTrashed && (asset.visibility ?? "timeline") == "timeline" }
}

struct RemoteChangePage: Sendable {
    let assets: [RemoteAsset]
    let nextPage: Int?
    /// The server's clock, so a wrong clock on this Mac cannot skip changes.
    let serverDate: Date
}

extension ImmichClient {
    /// Assets changed at or after `since`, trashed ones included. Immich's own sync
    /// stream refuses API keys, so this asks the metadata search instead. Assets
    /// deleted for good are not reported.
    func changedAssets(since: Date, page: Int, size: Int = 1000) async throws -> RemoteChangePage {
        struct Response: Decodable {
            struct Assets: Decodable { let items: [RemoteAsset]; let nextPage: String? }
            let assets: Assets
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var req = request("search/metadata")
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "updatedAfter": formatter.string(from: since), "withDeleted": true, "withExif": true,
            "order": "desc", "page": page, "size": size
        ] as [String: Any])
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        let assets = try JSONDecoder().decode(Response.self, from: data).assets
        let next = assets.nextPage.flatMap(Int.init)
        guard next.map({ $0 > page }) ?? true else { throw URLError(.badServerResponse) }
        return RemoteChangePage(assets: assets.items, nextPage: next,
                                serverDate: http.value(forHTTPHeaderField: "Date").flatMap(Self.httpDate) ?? Date())
    }

    /// Nil when the server says the Asset does not exist or is out of reach (Immich
    /// answers 400 for both). Any other failure throws: it proves nothing.
    func remoteAsset(id: String) async throws -> RemoteAsset? {
        let (data, response) = try await session.data(for: request("assets/\(id)"))
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return try JSONDecoder().decode(RemoteAsset.self, from: data)
        case 400, 404: return nil
        default: throw URLError(.badServerResponse)
        }
    }

    static func httpDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}
