import Foundation

/// A person on the same Immich server (GET /users, and inside albums, partners, comments).
struct ImmichUser: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let email: String
    var avatarColor: String? = nil
}

/// A partner (GET /partners). `inTimeline` is whether *their* photos show in *my* timeline.
struct ImmichPartner: Codable, Identifiable, Equatable {
    let id: String
    let name: String
    let email: String
    var avatarColor: String? = nil
    var inTimeline: Bool? = nil
}

enum PartnerDirection: String {
    /// People whose photos I share with.
    case sharedBy = "shared-by"
    /// People who share their photos with me.
    case sharedWith = "shared-with"
}

enum AlbumRole: String, Codable, CaseIterable {
    case owner, editor, viewer

    var label: String {
        switch self {
        case .owner: "Owner"
        case .editor: "Can add photos"
        case .viewer: "View only"
        }
    }
}

struct ImmichAlbumMember: Codable, Identifiable, Equatable {
    let role: AlbumRole
    let user: ImmichUser
    var id: String { user.id }
}

/// A comment or like on an album or on one photo in it (GET /activities).
struct ImmichActivity: Codable, Identifiable, Equatable {
    let id: String
    let type: String            // comment | like
    let createdAt: String
    var comment: String? = nil
    var assetId: String? = nil
    let user: ImmichUser

    var isComment: Bool { type == "comment" }
    var date: Date? { ImmichSharedLink.parseDate(createdAt) }
}

struct ActivityCounts: Codable, Equatable {
    let comments: Int
    let likes: Int
}

extension ImmichClient {
    // MARK: Reading

    func users() async throws -> [ImmichUser] {
        try await getJSON("users")
    }

    func partners(_ direction: PartnerDirection) async throws -> [ImmichPartner] {
        try await getJSON("partners?direction=\(direction.rawValue)")
    }

    func albumMembers(albumID: String) async throws -> [ImmichAlbumMember] {
        struct Info: Decodable { let albumUsers: [ImmichAlbumMember]? }
        let info: Info = try await getJSON("albums/\(albumID)")
        return info.albumUsers ?? []
    }

    /// Albums that are shared with others, or shared with me.
    func sharedAlbums() async throws -> [ImmichAlbum] {
        try await getJSON("albums?shared=true")
    }

    /// Comments and likes on an album, oldest first; pass `assetID` for one photo.
    func activities(albumID: String, assetID: String? = nil) async throws -> [ImmichActivity] {
        var path = "activities?albumId=\(albumID)"
        if let assetID { path += "&assetId=\(assetID)&level=asset" }
        return try await getJSON(path)
    }

    func activityCounts(albumID: String, assetID: String? = nil) async throws -> ActivityCounts {
        var path = "activities/statistics?albumId=\(albumID)"
        if let assetID { path += "&assetId=\(assetID)" }
        return try await getJSON(path)
    }

    /// Ids of a partner's timeline photos, newest first, read month by month.
    /// `limit` stops the walk early so a huge library does not stall the page.
    func partnerAssetIDs(userID: String, limit: Int = 5000) async throws -> [String] {
        let buckets: [ImmichTimeBucket] = try await getJSON("timeline/buckets?userId=\(userID)&visibility=timeline")
        var ids: [String] = []
        for bucket in buckets {
            guard ids.count < limit else { break }
            let month: PartnerBucket = try await getJSON(
                "timeline/bucket?userId=\(userID)&visibility=timeline&timeBucket=\(Self.queryEncoded(bucket.timeBucket))")
            ids += month.id
        }
        return Array(ids.prefix(limit))
    }

    /// Albums holding this photo where people can comment and like.
    func discussionAlbums(containing assetID: String) async throws -> [ImmichAlbum] {
        try await albums(containing: assetID).filter { $0.shared == true && $0.isActivityEnabled == true }
    }

    /// The signed-in user, when the API key may read it; nil otherwise.
    func currentUserID() async -> String? {
        let user: ImmichUser? = try? await getJSON("users/me")
        return user?.id
    }

    // MARK: Changing things other people see — only ever called from a button press

    func addPartner(userID: String) async throws {
        _ = try await sendReportingErrors("partners", method: "POST",
            body: try JSONSerialization.data(withJSONObject: ["sharedWithId": userID]))
    }

    func removePartner(userID: String) async throws {
        _ = try await sendReportingErrors("partners/\(userID)", method: "DELETE", body: nil)
    }

    func setPartnerInTimeline(userID: String, _ value: Bool) async throws {
        _ = try await sendReportingErrors("partners/\(userID)", method: "PUT",
            body: try JSONSerialization.data(withJSONObject: ["inTimeline": value]))
    }

    func addAlbumMembers(albumID: String, userIDs: [String], role: AlbumRole) async throws {
        let users = userIDs.map { ["userId": $0, "role": role.rawValue] }
        _ = try await sendReportingErrors("albums/\(albumID)/users", method: "PUT",
            body: try JSONSerialization.data(withJSONObject: ["albumUsers": users]))
    }

    func setAlbumMemberRole(albumID: String, userID: String, role: AlbumRole) async throws {
        _ = try await sendReportingErrors("albums/\(albumID)/user/\(userID)", method: "PUT",
            body: try JSONSerialization.data(withJSONObject: ["role": role.rawValue]))
    }

    func removeAlbumMember(albumID: String, userID: String) async throws {
        _ = try await sendReportingErrors("albums/\(albumID)/user/\(userID)", method: "DELETE", body: nil)
    }

    func postComment(albumID: String, assetID: String? = nil, text: String) async throws -> ImmichActivity {
        var body: [String: Any] = ["albumId": albumID, "type": "comment", "comment": text]
        if let assetID { body["assetId"] = assetID }
        let data = try await sendReportingErrors("activities", method: "POST",
            body: try JSONSerialization.data(withJSONObject: body))
        return try JSONDecoder().decode(ImmichActivity.self, from: data)
    }

    func likePhoto(albumID: String, assetID: String) async throws -> ImmichActivity {
        let data = try await sendReportingErrors("activities", method: "POST",
            body: try JSONSerialization.data(withJSONObject: ["albumId": albumID, "assetId": assetID, "type": "like"]))
        return try JSONDecoder().decode(ImmichActivity.self, from: data)
    }

    func deleteActivity(id: String) async throws {
        _ = try await sendReportingErrors("activities/\(id)", method: "DELETE", body: nil)
    }

    // MARK: Plumbing

    static func queryEncoded(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value
    }

    private func getJSON<T: Decodable>(_ path: String) async throws -> T {
        let (data, response) = try await session.data(for: request(path))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// The columnar answer of GET /timeline/bucket; only the ids matter here.
struct PartnerBucket: Decodable { let id: [String] }

extension Array where Element == ImmichAlbumMember {
    /// Short line for an album card: "Shared with Ana, Ben and 2 more".
    var sharedWithSummary: String? {
        let others = filter { $0.role != .owner }
        guard !others.isEmpty else { return nil }
        let names = others.prefix(2).map(\.user.name)
        let rest = others.count - names.count
        return "Shared with " + (rest > 0 ? names.joined(separator: ", ") + " and \(rest) more"
                                 : names.joined(separator: " and "))
    }
}

struct AlbumOptions: Equatable {
    var description = ""
    var newestFirst = true
    var activityEnabled = true

    init(_ album: ImmichAlbum) {
        description = album.description ?? ""
        newestFirst = album.order != "asc"
        activityEnabled = album.isActivityEnabled ?? true
    }

    var body: [String: Any] {
        ["description": description, "order": newestFirst ? "desc" : "asc", "isActivityEnabled": activityEnabled]
    }
}

extension ImmichClient {
    func updateAlbum(id: String, options: AlbumOptions) async throws {
        try await send("albums/\(id)", method: "PATCH", body: options.body)
    }

    func setAlbumCover(id: String, assetID: String) async throws {
        try await send("albums/\(id)", method: "PATCH", body: ["albumThumbnailAssetId": assetID])
    }
}

extension ImmichClient {
    /// Every Asset in a stack, the cover first.
    func stackAssetIDs(stackID: String) async throws -> [String] {
        struct Stack: Decodable { let primaryAssetId: String; let assets: [ImmichAsset] }
        let (data, response) = try await session.data(for: request("stacks/\(stackID)"))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let stack = try JSONDecoder().decode(Stack.self, from: data)
        let ids = stack.assets.map(\.id)
        return [stack.primaryAssetId] + ids.filter { $0 != stack.primaryAssetId }
    }
}

/// Star rating changes: tapping the star you already gave clears the rating.
enum StarRating {
    static func next(current: Int?, tapped: Int) -> Int? {
        guard (1...5).contains(tapped) else { return current }
        return current == tapped ? nil : tapped
    }
}

extension ImmichClient {
    func setRating(id: String, _ rating: Int?) async throws {
        try await send("assets/\(id)", method: "PATCH", body: ["rating": rating as Any? ?? NSNull()])
    }
}
