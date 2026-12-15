import XCTest
import GeoReelCore

final class GPXTests: XCTestCase {
    func testTrackRoundTrip() throws {
        let track = GPXTrack(name: "A & B <test>", samples: Array(MockTripFixture.trip.samples.prefix(5)))
        let decoded = try GPX.decode(Data(GPX.encode(track).utf8))
        XCTAssertEqual(decoded.name, "A & B <test>")
        XCTAssertEqual(decoded.samples.count, 5)
        for (a, b) in zip(decoded.samples, track.samples) {
            XCTAssertEqual(a.coordinate.latitude, b.coordinate.latitude, accuracy: 1e-7)
            XCTAssertEqual(a.coordinate.longitude, b.coordinate.longitude, accuracy: 1e-7)
            XCTAssertEqual(a.altitude, b.altitude, accuracy: 0.05)
            XCTAssertEqual(a.timestamp, b.timestamp)
        }
    }

    func testParsesFractionalSecondsSpeedAndRoutePoints() throws {
        let xml = """
        <?xml version="1.0"?>
        <gpx version="1.0"><rte><name>R</name>
          <rtept lat="1.5" lon="-2.25"><ele>10</ele><time>2025-07-02T15:00:00.500Z</time><speed>4.2</speed></rtept>
        </rte></gpx>
        """
        let track = try GPX.decode(Data(xml.utf8))
        XCTAssertEqual(track.name, "R")
        XCTAssertEqual(track.samples[0].speed, 4.2)
        XCTAssertEqual(track.samples[0].timestamp.timeIntervalSince1970, 1_751_468_400.5, accuracy: 1e-3)
    }

    func testErrors() {
        XCTAssertThrowsError(try GPX.decode(Data(#"<gpx><wpt lat="1" lon="2"><ele>3</ele></wpt></gpx>"#.utf8))) {
            XCTAssertEqual($0 as? GPXError, .pointMissingTime(index: 0))
        }
        XCTAssertThrowsError(try GPX.decode(Data("<gpx></gpx>".utf8))) { XCTAssertEqual($0 as? GPXError, .noPoints) }
        XCTAssertThrowsError(try GPX.decode(Data("<gpx><wpt".utf8)))
    }
}

final class SocialCaptionBundleTests: XCTestCase {
    func testHashtagNormalization() {
        XCTAssertEqual(Hashtag.normalize("Rocky Mountains!"), "#RockyMountains")
        XCTAssertEqual(Hashtag.normalize("##shorts"), "#shorts")
        XCTAssertEqual(Hashtag.normalize("road_trip 2025"), "#road_trip2025")
        XCTAssertEqual(Hashtag.normalize("Zürich"), "#Zürich")
        XCTAssertNil(Hashtag.normalize("2025"))
        XCTAssertNil(Hashtag.normalize("#!?"))
    }

    func testCaptionDedupesTagsAndFormatsCopyText() throws {
        let caption = PlatformCaption(platform: .youtubeShorts, title: "Over the Rockies in 60s",
                                      caption: "Trail Ridge Road, 3,713 m.", hashtags: ["Shorts", "#shorts", "Colorado", "!!"])
        XCTAssertEqual(caption.hashtags, ["#Shorts", "#Colorado"])
        XCTAssertEqual(caption.copyText, "Over the Rockies in 60s\n\nTrail Ridge Road, 3,713 m.\n\n#Shorts #Colorado")
        XCTAssertEqual(SocialPlatform.youtubeShorts.maxTitleLength, 60)
        XCTAssertNil(SocialPlatform.tiktok.maxTitleLength)

        let bundle = SocialCaptionBundle(generatedAt: Date(timeIntervalSince1970: 0), source: .offlineTemplate, captions: [caption])
        XCTAssertEqual(bundle[.youtubeShorts], caption)
        XCTAssertNil(bundle[.tiktok])
        XCTAssertEqual(try JSONDecoder().decode(SocialCaptionBundle.self, from: JSONEncoder().encode(bundle)), bundle)
    }
}
