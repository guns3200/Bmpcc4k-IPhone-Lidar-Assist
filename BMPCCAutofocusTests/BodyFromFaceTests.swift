import XCTest
@testable import BMPCCAutofocus

/// Lens-independent person data (body-to-face ratio), borrowed Body curves, width changes that keep every
/// lens focusing the same, and shallow-lens advice for lenses the app does not know by name.
final class BodyFromFaceTests: XCTestCase {
    private let offset = 0.05

    /// A Panasonic-like Face curve (focus rises with distance).
    private func panasonicFace() -> FocusMap {
        var m = FocusMap()
        m.add(distance: 0.8, focus: 0.30); m.add(distance: 1.8, focus: 0.55); m.add(distance: 3.5, focus: 0.65)
        return m
    }

    /// The Sigma's five Face marks from the field (1 Dec 2026).
    private func sigmaFace() -> FocusMap {
        var m = FocusMap()
        for (d, f) in [(0.7, 0.705), (0.9, 0.785), (1.2, 0.85), (1.5, 0.877), (2.5, 0.908)] { m.add(distance: d, focus: f) }
        return m
    }

    /// Body marks the way solo Body calibration makes them: body reading, focus from the Face curve.
    private func bodyMarks(face: FocusMap, ratio: Double, faceReadings: [Double]) -> FocusMap {
        var b = FocusMap()
        for fd in faceReadings {
            let bodyRaw = (fd - offset) / ratio
            b.add(distance: bodyRaw + offset, focus: face.focus(forDistance: fd)!)
        }
        return b
    }

    private func preset(_ name: String, face: FocusMap, body: FocusMap? = nil) -> FocusProfile {
        var p = FocusProfile(name: name)
        p.map = face
        if let body { p.update(subject: "body") { $0 = body } }
        return p
    }

    func testInverseDistanceReadsTheCurveBackInsideItsRange() {
        let face = sigmaFace()
        for pt in face.points {
            let x = face.inverseDistance(forFocus: pt.focus)
            XCTAssertNotNil(x)
            XCTAssertEqual(x!, pt.inverse, accuracy: 1e-7)
        }
        let mid = face.focus(forDistance: 1.05)!
        XCTAssertEqual(1.0 / face.inverseDistance(forFocus: mid)!, 1.05, accuracy: 1e-6)
        XCTAssertNil(face.inverseDistance(forFocus: 0.95))      // further than the far mark: not read back
        XCTAssertNil(face.inverseDistance(forFocus: 0.50))      // nearer than the near mark
        var flat = FocusMap(); flat.add(distance: 1, focus: 0.5); flat.add(distance: 2, focus: 0.5)
        XCTAssertNil(flat.inverseDistance(forFocus: 0.5))
    }

    func testRatioLearnedOnOneLensIsRecovered() {
        let face = panasonicFace()
        let p = preset("7-14mm @ 10", face: face, body: bodyMarks(face: face, ratio: 1.10, faceReadings: [1.0, 1.5, 2.2]))
        let r = BodyFromFace.ratio(from: [p], offsetM: offset)
        XCTAssertNotNil(r)
        XCTAssertEqual(r!.ratio, 1.10, accuracy: 1e-6)
        XCTAssertEqual(r!.samples, 3)
        XCTAssertEqual(r!.sources, ["7-14mm @ 10"])
    }

    func testMarkBeyondTheFaceCurveIsSkippedNotMisread() {
        let face = panasonicFace()
        var body = bodyMarks(face: face, ratio: 1.10, faceReadings: [1.0, 1.5, 2.2])
        body.add(distance: 6.0, focus: 0.80)                    // solo calibration's far mark: past the Face curve
        let r = BodyFromFace.ratio(from: [preset("P", face: face, body: body)], offsetM: offset)!
        XCTAssertEqual(r.ratio, 1.10, accuracy: 1e-6)
        XCTAssertEqual(r.samples, 3)
        XCTAssertEqual(r.checked, 4)
    }

    func testNoBodyMarksOrDisagreeingMarksGiveNothing() {
        XCTAssertNil(BodyFromFace.ratio(from: [preset("Sigma", face: sigmaFace())], offsetM: offset))
        let face = panasonicFace()
        var body = FocusMap()
        for (fd, k) in [(1.0, 1.1), (1.4, 1.1), (1.8, 1.5), (2.4, 0.8)] {
            body.add(distance: (fd - offset) / k + offset, focus: face.focus(forDistance: fd)!)
        }
        XCTAssertNil(BodyFromFace.ratio(from: [preset("P", face: face, body: body)], offsetM: offset))
    }

    func testOneBadMarkAmongManyIsLeftOut() {
        let face = panasonicFace()
        var body = bodyMarks(face: face, ratio: 1.10, faceReadings: [0.9, 1.2, 1.6, 2.2])
        body.add(distance: (2.8 - offset) / 1.6 + offset, focus: face.focus(forDistance: 2.8)!)
        let r = BodyFromFace.ratio(from: [preset("P", face: face, body: body)], offsetM: offset)!
        XCTAssertEqual(r.ratio, 1.10, accuracy: 1e-6)
        XCTAssertEqual(r.samples, 4)
    }

    func testDerivedBodyCurveFocusesLikeTheFaceCurveForTheSamePerson() {
        let face = sigmaFace(), k = 1.10
        let body = BodyFromFace.derivedBodyMap(face: face, ratio: k, offsetM: offset)
        XCTAssertEqual(body.points.count, face.points.count)
        // Same person, same spot: face reading fd, body reading (fd - offset) / k + offset.
        for fd in [0.7, 0.8, 0.9, 1.05, 1.2, 1.35, 1.5, 2.0, 2.5] {
            let bd = (fd - offset) / k + offset
            XCTAssertEqual(body.focus(forDistance: bd)!, face.focus(forDistance: fd)!, accuracy: 0.002, "at \(fd) m")
        }
        // At the marks themselves it is exact.
        for pt in face.points {
            XCTAssertEqual(body.focus(forDistance: (pt.distance - offset) / k + offset)!, pt.focus, accuracy: 1e-9)
        }
    }

    func testRealBodyMarksAreNeverReplaced() {
        // Derived curves are only offered by the controller when the lens has fewer than 2 Body marks; the pure
        // function itself never touches a saved map.
        let face = sigmaFace()
        let saved = face
        _ = BodyFromFace.derivedBodyMap(face: face, ratio: 1.2, offsetM: offset)
        XCTAssertEqual(face, saved)
    }

    func testWidthChangeKeepsFocusTheSameForTheSamePerson() {
        var m = sigmaFace()
        m.add(distance: 1.0, focus: 0.82, confirmed: 1.0)
        let before = m
        let factor = 1.08       // width +8 %: every reading of the same face is 8 % further (before the offset)
        m.scaleDistances(by: factor, offsetM: offset)
        for pt in before.points {
            let newReading = (pt.distance - offset) * factor + offset
            XCTAssertEqual(m.focus(forDistance: newReading)!, pt.focus, accuracy: 1e-9)
        }
        for d in [0.8, 1.1, 1.3, 2.0] {
            XCTAssertEqual(m.focus(forDistance: (d - offset) * factor + offset)!, before.focus(forDistance: d)!, accuracy: 0.002)
        }
        XCTAssertEqual(m.points.compactMap(\.confirmed), [1.0])     // tape distances are true distances: unchanged
        m.scaleDistances(by: 1 / factor, offsetM: offset)
        for (a, b) in zip(m.points, before.points) { XCTAssertEqual(a.distance, b.distance, accuracy: 1e-9) }
    }

    func testWidthChangeTouchesOnlyThatModeAndOnlyPresetsWithMarks() {
        let face = panasonicFace()
        var lib = ProfileLibrary()
        lib.profiles = [preset("Pana", face: face, body: bodyMarks(face: face, ratio: 1.1, faceReadings: [1.0, 2.0])),
                        preset("Sigma", face: sigmaFace())]
        let bodyBefore = lib.profiles[0].map(for: "body")
        lib.scaleAllMarks(subject: "face", by: 1.05, offsetM: offset)
        XCTAssertEqual(lib.profiles[0].map(for: "body"), bodyBefore)           // Body marks untouched
        XCTAssertNotEqual(lib.profiles[1].map(for: "face"), sigmaFace())       // every preset's Face marks
        lib.scaleAllMarks(subject: "body", by: 1.05, offsetM: offset)
        XCTAssertNil(lib.profiles[1].otherMaps?["body"])                       // no empty Body map created
    }

    func testRatioFollowsAWidthChangeAutomatically() {
        // The ratio is recomputed from the (re-expressed) marks, so a width change can't leave it stale.
        let face = panasonicFace()
        var p = preset("P", face: face, body: bodyMarks(face: face, ratio: 1.10, faceReadings: [1.0, 1.5, 2.2]))
        p.update(subject: "face") { $0.scaleDistances(by: 1.05, offsetM: offset) }
        XCTAssertEqual(BodyFromFace.ratio(from: [p], offsetM: offset)!.ratio, 1.10 * 1.05, accuracy: 1e-3)
    }

    func testAnyShallowLensGetsTheSigmaProvenPlan() {
        let sigma = LensRecommendations.recommendation(for: .sigma1835OnBooster, mode: "face")!
        let future = LensRecommendations.recommendation(for: .unknown, mode: "face", shallow: true)!
        XCTAssertEqual(future.main, sigma.main)
        XCTAssertEqual(future.extras, sigma.extras)
        XCTAssertNil(LensRecommendations.recommendation(for: .unknown, mode: "face", shallow: false))
        XCTAssertNil(LensRecommendations.recommendation(for: .panasonic714, mode: "face", shallow: false))
        XCTAssertEqual(LensRecommendations.recommendation(for: .sigma1835OnBooster, mode: "face", shallow: true), sigma)
        XCTAssertNotNil(LensRecommendations.recommendation(for: .unknown, mode: "body", shallow: true))
    }
}
