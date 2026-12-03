import XCTest
import CoreGraphics
@testable import BMPCCAutofocus

/// Which face to follow when none was tapped (field, 1 Dec: a face on a laptop screen took the box from the
/// child for 7 s), and the automatic flight log.
final class SubjectChoiceTests: XCTestCase {
    private let centre = CGPoint(x: 0.5, y: 0.5)
    private func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat) -> CGRect {
        CGRect(x: x - w / 2, y: y - w / 2, width: w, height: w)
    }
    private func pick(_ faces: [CGRect], follow: CGRect?, since: TimeInterval) -> (index: Int?, challenger: Int?) {
        DepthTracker.pickFace(faces, follow: follow, sinceSeen: since, centre: centre)
    }

    func testFaceOnAScreenCannotStealTheBoxWhenTheChildBlurs() {
        let child = box(0.45, 0.30, 0.08)          // followed, then lost for a moment (fast move)
        let laptop = box(0.06, 0.70, 0.06)         // a face on a laptop screen, out at the edge
        // Just lost: nothing elsewhere may take over (the body hand-off or a hold covers it).
        XCTAssertNil(pick([laptop], follow: child, since: 0.2).index)
        // Lost for longer: still not a face out at the frame edge.
        XCTAssertNil(pick([laptop], follow: child, since: 3.0).index)
        // The child's face comes back near where it was: followed again at once.
        let back = box(0.50, 0.40, 0.09)
        XCTAssertEqual(pick([laptop, back], follow: child, since: 0.5).index, 1)
    }

    func testAClearlyMoreCentralFaceChallengesAStolenBox() {
        let laptop = box(0.10, 0.65, 0.06)         // suppose the box did end up on the laptop
        let child = box(0.50, 0.45, 0.09)
        let r = pick([laptop, child], follow: laptop, since: 0.05)
        XCTAssertEqual(r.index, 0)                 // continuity for now...
        XCTAssertEqual(r.challenger, 1)            // ...but the child takes over after `challengeTime`
        XCTAssertEqual(DepthTracker.challengeTime, 1.0, accuracy: 1e-9)
    }

    func testNoChallengeBetweenTwoPeopleSideBySide() {
        let a = box(0.42, 0.45, 0.08), b = box(0.60, 0.45, 0.08)
        XCTAssertNil(pick([a, b], follow: a, since: 0.05).challenger)
        XCTAssertEqual(pick([a, b], follow: a, since: 0.05).index, 0)
    }

    func testAMuchSmallerCentralFaceDoesNotChallenge() {
        let subject = box(0.30, 0.45, 0.12)
        let tinyPoster = box(0.50, 0.50, 0.05)     // a small face in the background, dead centre
        XCTAssertNil(pick([subject, tinyPoster], follow: subject, since: 0.05).challenger)
    }

    func testAfterTheGraceACentralFaceIsPickedUp() {
        let lost = box(0.80, 0.30, 0.08)
        let other = box(0.48, 0.52, 0.08)
        XCTAssertNil(pick([other], follow: lost, since: 0.3).index)
        XCTAssertEqual(pick([other], follow: lost, since: DepthTracker.teleportGrace + 0.05).index, 0)
    }

    func testFirstPickPrefersCentralAndBig() {
        let edge = box(0.10, 0.20, 0.10), mid = box(0.52, 0.48, 0.07), small = box(0.50, 0.55, 0.03)
        XCTAssertEqual(pick([edge, small, mid], follow: nil, since: 99).index, 2)
        XCTAssertNil(pick([], follow: nil, since: 0).index)
    }

    func testFollowingTheBodyStillAcceptsThatPersonsHead() {
        // During the body hand-off the followed box is the body; the head reappears at its top.
        let body = CGRect(x: 0.40, y: 0.35, width: 0.20, height: 0.45)
        let head = box(0.50, 0.30, 0.07)
        XCTAssertEqual(pick([head], follow: body, since: 0.1).index, 0)
    }

    func testAutomaticFlightLog() {
        typealias C = FocusController
        func act(enabled: Bool = true, afOn: Bool, recording: Bool, auto: Bool = true, userStopped: Bool = false,
                 offFor: TimeInterval? = nil, changed: Bool = false) -> C.AutoLogAction {
            C.autoLogAction(enabled: enabled, afOn: afOn, recording: recording, autoStarted: auto,
                            userStopped: userStopped, afOffFor: offFor, setupChanged: changed)
        }
        XCTAssertEqual(act(afOn: true, recording: false), .start)
        XCTAssertEqual(act(enabled: false, afOn: true, recording: false), .nothing)
        XCTAssertEqual(act(afOn: true, recording: false, userStopped: true), .nothing)
        XCTAssertEqual(act(afOn: false, recording: false), .nothing)
        XCTAssertEqual(act(afOn: false, recording: true, offFor: 30), .nothing)          // a pause keeps one file
        XCTAssertEqual(act(afOn: false, recording: true, offFor: 61), .stop)
        XCTAssertEqual(act(afOn: true, recording: true, changed: true), .restart)     // new setup, new file
        XCTAssertEqual(act(afOn: false, recording: true, auto: false, offFor: 600), .nothing)  // hand-started: never touched
        XCTAssertEqual(act(afOn: true, recording: true, auto: false, changed: true), .nothing)
    }
}

/// The shoulders' second opinion on a partly turned face (Test 02: a hand over the mouth or a turning head
/// shrank the face box and the phone read 22-47 % too far; the camera image showed the child had not moved).
final class ShoulderCheckTests: XCTestCase {
    private func veto(_ face: Double, faceAtRef: Double, bodyAtRef: Double, bodyNow: Double) -> Double? {
        DepthTracker.shoulderVeto(face: face, faceAtRef: faceAtRef, bodyAtRef: bodyAtRef, bodyNow: bodyNow)
    }

    func testTest02CoveredFaceIsOverruled() {
        // 33.5 s: face read 1.40 m; shoulders had come slightly nearer (0.95 m from 1.0 m).
        XCTAssertEqual(veto(1.40, faceAtRef: 1.00, bodyAtRef: 1.10, bodyNow: 1.10 * 0.95)!, 0.95, accuracy: 1e-9)
        // 50.5 s: face read 2.2 m, shoulders unchanged at about 1.5 m.
        XCTAssertEqual(veto(2.20, faceAtRef: 1.50, bodyAtRef: 1.70, bodyNow: 1.70)!, 1.50, accuracy: 1e-9)
    }

    func testARealStepBackIsKept() {
        // 28.0 -> 28.5 s in Test 02: about +19 % in half a second; the shoulders move the same way.
        XCTAssertNil(veto(0.81, faceAtRef: 0.68, bodyAtRef: 0.75, bodyNow: 0.75 * 0.81 / 0.68))
        XCTAssertNil(veto(1.20, faceAtRef: 1.00, bodyAtRef: 1.00, bodyNow: 1.15))      // within the 12 % band
    }

    func testANearerFaceIsNeverOverruled() {
        XCTAssertNil(veto(0.80, faceAtRef: 1.00, bodyAtRef: 1.00, bodyNow: 1.00))
    }

    func testAPostureOffsetAtTheStartCancelsOut() {
        // Leaning on a table: the shoulders read nearer than the face from the start. Only changes count.
        XCTAssertNil(veto(1.00, faceAtRef: 1.00, bodyAtRef: 0.80, bodyNow: 0.80))
        XCTAssertEqual(veto(1.40, faceAtRef: 1.00, bodyAtRef: 0.80, bodyNow: 0.80)!, 1.00, accuracy: 1e-9)
    }

    func testBandAndBadInputs() {
        // 15 %: Test 03 shoulder noise was about 15 % per reading (the check uses a median of three); the
        // misreads it must catch were 22-47 % (Test 02).
        XCTAssertEqual(DepthTracker.shoulderVetoBand, 0.15, accuracy: 1e-12)
        XCTAssertNil(veto(1.14, faceAtRef: 1.0, bodyAtRef: 1.0, bodyNow: 1.0))
        XCTAssertNotNil(veto(1.16, faceAtRef: 1.0, bodyAtRef: 1.0, bodyNow: 1.0))
        XCTAssertNotNil(veto(1.22, faceAtRef: 1.0, bodyAtRef: 1.0, bodyNow: 1.0))   // the smallest Test 02 misread
        XCTAssertNil(veto(.nan, faceAtRef: 1.0, bodyAtRef: 1.0, bodyNow: 1.0))
        XCTAssertNil(veto(1.5, faceAtRef: 0, bodyAtRef: 1.0, bodyNow: 1.0))
        XCTAssertNil(veto(1.5, faceAtRef: 1.0, bodyAtRef: 0, bodyNow: 1.0))
    }

    func testFlightLogCarriesTheRawMeasurements() {
        let row = FlightRow(t: 0, faceWidthPx: 82.5, yaw: 0.61, faces: 2, bodyM: 1.234, check: "veto", status: "x")
        // The Bluetooth and lens-report columns (added after the review of Test 03) sit between check and status.
        XCTAssertTrue(row.csv.contains(",82.5,0.610,2,1.234,veto,,,,,,,,,,,\"x\""))
        XCTAssertEqual(row.csv.split(separator: ",", omittingEmptySubsequences: false).count,
                       FlightRow.header.split(separator: ",").count)
        XCTAssertTrue(FlightRow.header.hasSuffix(",face_px,yaw,faces,body_m,check,"
                                                 + "tx_focus,tx_t_s,tx_ack_ms,lens_focus_t_s,lens_dist_raw,lens_dist_t_s,pitch,who,who_d,who_next,status"))
    }
}

/// Marks that cannot be right (Test 03, 1 Dec: the 0.70 m mark was saved at focus 1.000, the far end, while the
/// 0.90 m mark is at 0.734; focus runs 0 = near to 1 = far).
final class MarkConsistencyTests: XCTestCase {
    private func test03Marks() -> FocusMap {
        var m = FocusMap()
        for (d, f) in [(0.746, 1.0000), (0.893, 0.7343), (1.219, 0.8240), (1.492, 0.8655), (2.311, 0.9123)] {
            m.add(distance: d, focus: f)
        }
        return m
    }

    func testTheTest03MarkIsFlaggedAndLeftOutOfTheCurve() {
        let m = test03Marks()
        let bad = m.inconsistentIDs
        XCTAssertEqual(bad.count, 1)
        XCTAssertEqual(m.points.first(where: { bad.contains($0.id) })?.focus, 1.0)
        XCTAssertEqual(m.consistent.points.count, 4)
        XCTAssertEqual(m.points.count, 5)                       // the stored marks are untouched
        // With the bad mark, 0.80 m asked for focus 0.865 (towards infinity); without it, about 0.70 (near).
        XCTAssertGreaterThan(m.focus(forDistance: 0.80)!, 0.85)
        XCTAssertLessThan(m.consistent.focus(forDistance: 0.80)!, 0.72)
    }

    func testANewMarkThatContradictsIsCaughtBeforeSaving() {
        var good = test03Marks().consistent
        XCTAssertEqual(good.contradictions(distance: 0.746, focus: 1.0).count, 4)
        XCTAssertTrue(good.contradictions(distance: 0.746, focus: 0.68).isEmpty)
        // Retaking a mark at (almost) the same distance replaces it, so it is not a contradiction.
        XCTAssertTrue(good.contradictions(distance: 0.90, focus: 0.95).count >= 1)
        XCTAssertTrue(good.contradictions(distance: 0.895, focus: 0.75).isEmpty)
        good.add(distance: 0.746, focus: 0.68)
        XCTAssertTrue(good.inconsistentIDs.isEmpty)
    }

    func testNoiseIsNotAContradiction() {
        var m = FocusMap()
        m.add(distance: 1.00, focus: 0.800); m.add(distance: 1.20, focus: 0.795); m.add(distance: 1.50, focus: 0.86)
        XCTAssertTrue(m.inconsistentIDs.isEmpty)               // 0.005 apart: within measuring noise
    }

    func testTwoMarksThatDisagreeAreBothDistrusted() {
        var m = FocusMap()
        m.add(distance: 0.7, focus: 1.0); m.add(distance: 0.9, focus: 0.73)
        XCTAssertEqual(m.inconsistentIDs.count, 2)
        XCTAssertFalse(m.consistent.isUsable)                  // no autofocus on two marks that can't both be right
    }

    func testRefusalSaysWhatToDo() {
        let other = FocusPoint(distance: 0.893, focus: 0.7343, confirmed: 0.90)
        let text = FocusController.contradictionAdvice(newAt: 0.70, newFocus: 1.0, other: other)
        XCTAssertTrue(text.contains("0.90 m mark"))
        XCTAssertTrue(text.contains("nearer subject can't need a further focus"))
        XCTAssertTrue(text.contains("slider"))
    }
}
