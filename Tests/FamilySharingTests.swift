import XCTest
@testable import ImmichDesktop

final class FamilySharingTests: XCTestCase {
    private func decode<T: Decodable>(_ json: String) throws -> T {
        try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }

    func testAlbumListShowsWhoItIsSharedWith() throws {
        let albums: [ImmichAlbum] = try decode(#"""
        [{"id":"a","albumName":"Trip","assetCount":2,"shared":true,"albumUsers":[
          {"role":"owner","user":{"id":"1","name":"Me","email":"m@x","avatarColor":"primary"}},
          {"role":"editor","user":{"id":"2","name":"Ana","email":"a@x"}},
          {"role":"viewer","user":{"id":"3","name":"Ben","email":"b@x"}},
          {"role":"viewer","user":{"id":"4","name":"Cy","email":"c@x"}}]},
         {"id":"b","albumName":"Mine","assetCount":1,"albumUsers":[
          {"role":"owner","user":{"id":"1","name":"Me","email":"m@x"}}]}]
        """#)
        XCTAssertEqual(albums[0].albumUsers?.sharedWithSummary, "Shared with Ana, Ben and 1 more")
        XCTAssertNil(albums[1].albumUsers?.sharedWithSummary)
        XCTAssertEqual(albums[0].albumUsers?[1].role.label, "Can add photos")
    }

    func testOlderAlbumJSONWithoutMembersStillDecodes() throws {
        let album: ImmichAlbum = try decode(#"{"id":"a","albumName":"Old","assetCount":3}"#)
        XCTAssertNil(album.albumUsers)
    }

    func testDecodesCommentsAndPartners() throws {
        let acts: [ImmichActivity] = try decode(#"""
        [{"id":"c1","type":"comment","comment":"Lovely","createdAt":"2026-12-10T10:00:00.000Z","assetId":null,
          "user":{"id":"2","name":"Ana","email":"a@x"}},
         {"id":"c2","type":"like","createdAt":"2026-12-10T11:00:00.000Z","user":{"id":"3","name":"Ben","email":"b@x"}}]
        """#)
        XCTAssertTrue(acts[0].isComment)
        XCTAssertFalse(acts[1].isComment)
        XCTAssertNotNil(acts[0].date)
        let partners: [ImmichPartner] = try decode(#"[{"id":"2","name":"Ana","email":"a@x","inTimeline":true}]"#)
        XCTAssertEqual(partners.first?.inTimeline, true)
    }

    func testBucketIDsDecodeFromColumnarAnswer() throws {
        let bucket: PartnerBucket = try decode(#"{"id":["x","y"],"ratio":[1,1],"ownerId":["p","p"]}"#)
        XCTAssertEqual(bucket.id, ["x", "y"])
    }

    func testBucketDateIsEncodedInTheQuery() {
        XCTAssertEqual(ImmichClient.queryEncoded("2024-03-01T00:00:00.000Z"), "2024%2D03%2D01T00%3A00%3A00%2E000Z")
    }

    func testAlbumFlagsDecodeForDiscussionFilter() throws {
        let albums: [ImmichAlbum] = try decode(#"""
        [{"id":"a","albumName":"A","shared":true,"isActivityEnabled":true},
         {"id":"b","albumName":"B","shared":true,"isActivityEnabled":false},
         {"id":"c","albumName":"C","shared":false,"isActivityEnabled":true}]
        """#)
        let open = albums.filter { $0.shared == true && $0.isActivityEnabled == true }
        XCTAssertEqual(open.map(\.id), ["a"])
    }

    func testAlbumOptionsReadAndWriteTheServerFields() throws {
        let album: ImmichAlbum = try decode(#"{"id":"a","albumName":"A","description":"Trip","order":"asc","isActivityEnabled":false}"#)
        var options = AlbumOptions(album)
        XCTAssertEqual(options.description, "Trip")
        XCTAssertFalse(options.newestFirst)
        XCTAssertFalse(options.activityEnabled)
        options.newestFirst = true
        XCTAssertEqual(options.body["order"] as? String, "desc")
        XCTAssertEqual(options.body["description"] as? String, "Trip")
    }

    func testAlbumWithoutOptionsDefaultsToNewestFirstAndComments() throws {
        let options = AlbumOptions(try decode(#"{"id":"a","albumName":"A"}"#))
        XCTAssertTrue(options.newestFirst)
        XCTAssertTrue(options.activityEnabled)
        XCTAssertEqual(options.description, "")
    }

    func testStackedAssetDecodesAndOlderAssetsStillDo() throws {
        let stacked: ImmichAsset = try decode(#"{"id":"a","type":"IMAGE","originalFileName":"a.jpg","stack":{"id":"s","primaryAssetId":"a","assetCount":3}}"#)
        XCTAssertEqual(stacked.stack?.assetCount, 3)
        let plain: ImmichAsset = try decode(#"{"id":"b","type":"IMAGE","originalFileName":"b.jpg","stack":null}"#)
        XCTAssertNil(plain.stack)
    }

    func testStarTapSetsOrClears() {
        XCTAssertEqual(StarRating.next(current: nil, tapped: 4), 4)
        XCTAssertEqual(StarRating.next(current: 4, tapped: 2), 2)
        XCTAssertNil(StarRating.next(current: 3, tapped: 3))
        XCTAssertEqual(StarRating.next(current: 3, tapped: 9), 3)
    }

    func testRatingDecodesFromExif() throws {
        let asset: ImmichAsset = try decode(#"{"id":"a","type":"IMAGE","originalFileName":"a.jpg","exifInfo":{"rating":5}}"#)
        XCTAssertEqual(asset.exifInfo?.rating, 5)
    }

    func testBirthdayRoundTripsAndFavoritesSortFirst() throws {
        let date = try XCTUnwrap(PersonBirthday.date("2019-04-07"))
        XCTAssertEqual(PersonBirthday.string(date), "2019-04-07")
        XCTAssertNil(PersonBirthday.date(""))
        XCTAssertNil(PersonBirthday.date(nil))
        let people = [ImmichPerson(id: "a", name: "A", numberOfAssets: 1, isHidden: false),
                      ImmichPerson(id: "b", name: "B", numberOfAssets: 1, isHidden: false, isFavorite: true),
                      ImmichPerson(id: "c", name: "C", numberOfAssets: 1, isHidden: false)]
        XCTAssertEqual(PersonBirthday.favoritesFirst(people).map(\.id), ["b", "a", "c"])
    }
}
