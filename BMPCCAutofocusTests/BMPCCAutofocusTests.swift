import XCTest
@testable import BMPCCAutofocus

final class BMDProtocolTests: XCTestCase {
    func testFocusPacketLayout() {
        // 0.5 * 2048 = 1024 = 0x0400 little endian
        let p = BMDProtocol.focusPacket(0.5)
        XCTAssertEqual([UInt8](p), [0xFF, 0x06, 0x00, 0x00, 0x00, 0x00, 0x80, 0x00, 0x00, 0x04, 0x00, 0x00])
    }

    func testFocusPacketClamps() {
        XCTAssertEqual(Array([UInt8](BMDProtocol.focusPacket(-3))[8...9]), [0x00, 0x00])
        XCTAssertEqual(Array([UInt8](BMDProtocol.focusPacket(7))[8...9]), [0x00, 0x08])   // 1.0 = 2048 = 0x0800
    }

    func testParseFocusNotification() {
        let packet = BMDProtocol.focusPacket(0.25)
        XCTAssertEqual(BMDProtocol.focusValue(in: packet)!, 0.25, accuracy: 0.001)
    }

    func testParseSkipsOtherParameters() {
        // Lens category, parameter 2 (aperture), fixed16
        let other = Data([0xFF, 0x06, 0x00, 0x00, 0x00, 0x02, 0x80, 0x00, 0x00, 0x04, 0x00, 0x00])
        XCTAssertNil(BMDProtocol.focusValue(in: other))
    }
}

final class FocusMapTests: XCTestCase {
    func testInterpolatesInInverseDistance() {
        var map = FocusMap()
        map.add(distance: 1, focus: 0.2)   // 1/d = 1
        map.add(distance: 4, focus: 0.8)   // 1/d = 0.25
        // 2 m is 1/d = 0.5, which lies between the 4 m point (0.25) and the 1 m point (1.0).
        let t = (0.5 - 0.25) / (1.0 - 0.25)
        XCTAssertEqual(map.focus(forDistance: 2)!, 0.8 + t * (0.2 - 0.8), accuracy: 1e-9)
    }

    func testClampsOutsideRange() {
        var map = FocusMap()
        map.add(distance: 1, focus: 0.2)
        map.add(distance: 4, focus: 0.8)
        XCTAssertLessThanOrEqual(map.focus(forDistance: 0.2)!, 1)
        XCTAssertGreaterThanOrEqual(map.focus(forDistance: 100)!, 0)
    }

    func testNeedsTwoPoints() {
        var map = FocusMap()
        XCTAssertFalse(map.isUsable)
        map.add(distance: 1, focus: 0.5)
        XCTAssertFalse(map.isUsable)
        map.add(distance: 2, focus: 0.4)
        XCTAssertTrue(map.isUsable)
    }

    func testNearDuplicateReplaces() {
        var map = FocusMap()
        map.add(distance: 2.00, focus: 0.4)
        map.add(distance: 2.02, focus: 0.5)
        XCTAssertEqual(map.points.count, 1)
        XCTAssertEqual(map.points[0].focus, 0.5, accuracy: 1e-9)
    }
}

final class ProfileTests: XCTestCase {
    func testZoomParse() {
        // Lens category, parameter 7, int16 (type 2), 24 mm = 0x0018
        let p = Data([0xFF, 0x06, 0x00, 0x00, 0x00, 0x07, 0x02, 0x00, 0x18, 0x00, 0x00, 0x00])
        XCTAssertEqual(BMDProtocol.zoomMM(in: p), 24)
        XCTAssertNil(BMDProtocol.focusValue(in: p))
    }

    func testNearestProfileByZoom() {
        var lib = ProfileLibrary()
        lib.add(name: "18", focalLengthMM: 18)
        lib.add(name: "35", focalLengthMM: 35)
        XCTAssertEqual(lib.nearest(toMM: 19)?.name, "18")
        XCTAssertEqual(lib.nearest(toMM: 34)?.name, "35")
        XCTAssertNil(lib.nearest(toMM: 26))     // too far from either, keep the current setup
    }

    func testCalibrationStaysPerProfile() {
        var lib = ProfileLibrary()
        lib.updateActive { $0.add(distance: 1, focus: 0.3) }
        lib.add(name: "35", focalLengthMM: 35)
        XCTAssertTrue(lib.active.map.points.isEmpty)
        XCTAssertEqual(lib.profiles[0].map.points.count, 1)
    }
}

final class SubjectCalibrationTests: XCTestCase {
    func testEachSubjectKeepsItsOwnMarks() {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "face") { $0.add(distance: 1, focus: 0.3) }
        lib.updateActive(subject: "body") { $0.add(distance: 2, focus: 0.6) }
        lib.updateActive(subject: "body") { $0.add(distance: 3, focus: 0.7) }
        XCTAssertEqual(lib.active.map(for: "face").points.count, 1)
        XCTAssertEqual(lib.active.map(for: "body").points.count, 2)
        XCTAssertTrue(lib.active.map(for: "animal").points.isEmpty)
        XCTAssertTrue(lib.active.map(for: "object").points.isEmpty)
    }

    func testOldSavedProfilesStillLoad() throws {
        // A profile saved before per-subject maps existed has no "otherMaps" key.
        let id = UUID().uuidString
        let json = """
        {"profiles":[{"id":"\(id)","name":"Old","map":{"points":[]}}],"activeID":"\(id)"}
        """
        let lib = try JSONDecoder().decode(ProfileLibrary.self, from: Data(json.utf8))
        XCTAssertEqual(lib.profiles.count, 1)
        XCTAssertTrue(lib.active.map(for: "body").points.isEmpty)
    }
}
