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

final class MarkCheckTests: XCTestCase {
    func testGoodMarksHaveNoProblems() {
        var map = FocusMap()
        map.add(distance: 0.6, focus: 0.20)
        map.add(distance: 1.0, focus: 0.35)
        map.add(distance: 2.0, focus: 0.50)
        XCTAssertTrue(map.problems().isEmpty)
    }

    func testBackwardsMarkIsFlagged() {
        var map = FocusMap()
        map.add(distance: 1.0, focus: 0.60)   // nearer, but focuses further than the 2 m mark
        map.add(distance: 2.0, focus: 0.40)
        XCTAssertFalse(map.problems().isEmpty)
    }

    func testClusteredMarksAreFlagged() {
        var map = FocusMap()
        map.add(distance: 1.0, focus: 0.30)
        map.add(distance: 1.2, focus: 0.34)
        XCTAssertFalse(map.problems().isEmpty)
    }
}

// MARK: - Focus map: PCHIP, extrapolation, metadata

final class FocusMapCurveTests: XCTestCase {
    private func threePointMap() -> FocusMap {
        var m = FocusMap()
        m.add(distance: 0.8, focus: 0.20)
        m.add(distance: 1.8, focus: 0.55)
        m.add(distance: 3.5, focus: 0.70)
        return m
    }

    func testCurvePassesThroughEveryMark() {
        let m = threePointMap()
        for p in m.points { XCTAssertEqual(m.focus(forInverseDistance: p.inverse)!, p.focus, accuracy: 1e-9) }
    }

    func testCurveIsMonotoneBetweenMarks() {
        let m = threePointMap()
        var previous = Double.infinity
        var x = 1.0 / 3.5                      // far end; a larger 1/d means nearer, which has LOWER focus
        while x <= 1.0 / 0.8 {
            let f = m.focus(forInverseDistance: x)!
            XCTAssertLessThanOrEqual(f, previous + 1e-12, "focus must never go backwards between marks")
            previous = f
            x += 0.01
        }
    }

    func testTwoPointsAreStillALine() {
        var m = FocusMap()
        m.add(distance: 1, focus: 0.2); m.add(distance: 4, focus: 0.8)
        let t = (0.5 - 0.25) / (1.0 - 0.25)
        XCTAssertEqual(m.focus(forDistance: 2)!, 0.8 + t * (0.2 - 0.8), accuracy: 1e-9)
    }

    func testExtrapolationIsLimitedThenHolds() {
        let m = threePointMap()
        let atEdge = m.focus(forDistance: 3.5)!
        let inMargin = m.focus(forDistance: 3.5 * 1.2)!     // 20 % past the far mark
        let wayOut = m.focus(forDistance: 3.5 * 3)!
        let atLimit = m.focus(forDistance: 3.5 * 1.25)!
        XCTAssertGreaterThan(inMargin, atEdge)              // still extrapolating
        XCTAssertEqual(wayOut, atLimit, accuracy: 1e-9)     // then held
    }

    func testOutsideFraction() {
        let m = threePointMap()
        XCTAssertEqual(m.outsideFraction(forInverse: 1 / 2.0), 0, accuracy: 1e-12)
        XCTAssertEqual(m.outsideFraction(forInverse: 1 / (3.5 * 1.2)), 0.2, accuracy: 1e-9)   // further than far mark
        XCTAssertEqual(m.outsideFraction(forInverse: 1 / (0.8 * 0.8)), 0.2, accuracy: 1e-9)   // nearer than near mark
    }

    func testRetryReplacesOnlyThatPoint() {
        var m = threePointMap()
        m.add(distance: 1.8, focus: 0.50, confirmed: 1.8, quality: 0.9)   // retry the middle mark
        XCTAssertEqual(m.points.count, 3)
        XCTAssertEqual(m.points.first { abs($0.distance - 1.8) < 0.01 }!.focus, 0.50, accuracy: 1e-9)
        XCTAssertEqual(m.points.first { abs($0.distance - 0.8) < 0.01 }!.focus, 0.20, accuracy: 1e-9)
        XCTAssertEqual(m.points.first { abs($0.distance - 3.5) < 0.01 }!.focus, 0.70, accuracy: 1e-9)
    }

    func testConfirmedDistanceMapsReadingsToTapeMeasure() {
        var m = FocusMap()
        m.add(distance: 1.1, focus: 0.2, confirmed: 1.0)    // phone read 1.1 m when the tape said 1.0 m
        m.add(distance: 2.2, focus: 0.5, confirmed: 2.0)
        XCTAssertEqual(m.confirmedDistance(forReading: 1.65)!, 1.5, accuracy: 0.1)
        var plain = FocusMap(); plain.add(distance: 1, focus: 0.2); plain.add(distance: 2, focus: 0.5)
        XCTAssertNil(plain.confirmedDistance(forReading: 1.5))   // nothing confirmed, nothing invented
    }

    func testBadNumbersAreRejected() {
        var m = FocusMap()
        m.add(distance: .nan, focus: 0.5); m.add(distance: 1, focus: .infinity)
        XCTAssertTrue(m.points.isEmpty)
        m.add(distance: 1, focus: 0.3); m.add(distance: 2, focus: 0.5)
        XCTAssertNotNil(m.focus(forInverseDistance: .nan))      // does not crash, returns something safe
    }
}

// MARK: - Engine

final class FocusEngineTests: XCTestCase {
    private func engine(tau: Double = 0.15, lead: Double = 0.10) -> FocusEngine {
        var p = EngineParams(); p.tau = tau; p.lead = lead
        return FocusEngine(params: p)
    }

    func testStationarySubjectSettlesAndHasNoVelocity() {
        var e = engine()
        var t = 0.0
        for _ in 0..<200 { t += 0.05; e.update(time: t, z: 0.5, confidence: 0.9, slope: 0.5) }
        XCTAssertEqual(e.x, 0.5, accuracy: 1e-3)
        XCTAssertEqual(e.v, 0, accuracy: 1e-3)
        XCTAssertEqual(e.trend, .still)
    }

    func testAdaptiveSmoothingActuallyAdapts() {
        // The first simulation never exercised this. Prove the formula runs and goes the right way.
        var still = engine(), moving = engine()
        var t = 0.0
        for i in 0..<120 {
            t += 0.05
            still.update(time: t, z: 0.5, confidence: 0.9, slope: 0.5)
            moving.update(time: t, z: 0.4 + 0.004 * Double(i), confidence: 0.9, slope: 0.5)
        }
        XCTAssertGreaterThan(still.lastTau, 0.45)                       // calm when still (stillTau 0.5)
        XCTAssertLessThan(moving.lastTau, still.lastTau - 0.1)          // quicker when moving
        XCTAssertGreaterThanOrEqual(moving.lastTau, 0.15 - 1e-9)        // never below the user's setting
        XCTAssertGreaterThan(still.lastStillness, moving.lastStillness)
    }

    func testSingleSpikeIsIgnoredButRealJumpIsReacquired() {
        var e = engine()
        var t = 0.0
        for _ in 0..<40 { t += 0.05; e.update(time: t, z: 0.5, confidence: 0.9, slope: 0.5) }
        t += 0.05; e.update(time: t, z: 1.5, confidence: 0.9, slope: 0.5)           // one wild reading
        XCTAssertEqual(e.x, 0.5, accuracy: 0.05)
        for _ in 0..<4 { t += 0.05; e.update(time: t, z: 1.5, confidence: 0.9, slope: 0.5) }   // it stays there
        XCTAssertEqual(e.x, 1.5, accuracy: 0.2)
    }

    func testLowConfidenceReadingsAreIgnored() {
        var e = engine()
        var t = 0.0
        for _ in 0..<40 { t += 0.05; e.update(time: t, z: 0.5, confidence: 0.9, slope: 0.5) }
        for _ in 0..<10 { t += 0.05; e.update(time: t, z: 0.9, confidence: 0.1, slope: 0.5) }
        XCTAssertEqual(e.x, 0.5, accuracy: 0.05)
        XCTAssertEqual(e.state, .coasting)
    }

    func testLostSubjectStopsPredictingAndReportsLost() {
        var e = engine()
        var t = 0.0
        for i in 0..<60 { t += 0.05; e.update(time: t, z: 0.4 + 0.01 * Double(i), confidence: 0.9, slope: 0.5) }
        for _ in 0..<50 { t += 0.05; e.update(time: t, z: nil, confidence: 0, slope: 0.5) }
        XCTAssertEqual(e.state, .lost)
        let out = e.output(t)!
        XCTAssertEqual(out.target, out.smoothed, accuracy: 1e-9)       // no prediction when lost
        XCTAssertLessThan(abs(e.v), 0.05)                              // velocity has decayed
    }

    func testPredictionIsCappedAndCanBeSwitchedOff() {
        var on = engine(lead: 0.10), off = engine(lead: 0)
        var t = 0.0
        for i in 0..<80 {
            t += 0.05
            let z = 0.4 + 0.02 * Double(i)         // approaching quickly
            on.update(time: t, z: z, confidence: 0.95, slope: 0.5)
            off.update(time: t, z: z, confidence: 0.95, slope: 0.5)
        }
        let a = on.output(t)!, b = off.output(t)!
        XCTAssertEqual(b.target, b.smoothed, accuracy: 1e-12)
        XCTAssertGreaterThan(a.target, a.smoothed)                      // anticipates an approach
        XCTAssertLessThanOrEqual(a.target - a.smoothed, 0.15 * a.smoothed + 1e-9)
        on.predictionEnabled = false
        XCTAssertEqual(on.output(t)!.target, on.output(t)!.smoothed, accuracy: 1e-12)
    }

    func testIrregularTimestampsAndDuplicatesDoNotBlowUp() {
        var e = engine()
        var t = 0.0
        let gaps = [0.03, 0.2, 0.0, 0.0, 0.4, 0.05, 1.5, 0.02, 0.07]
        for g in gaps + gaps + gaps {
            t += g
            e.update(time: t, z: 0.5, confidence: 0.9, slope: 0.5)
            XCTAssertTrue(e.x.isFinite && e.v.isFinite)
        }
        XCTAssertEqual(e.x, 0.5, accuracy: 0.05)
    }

    func testNonFiniteInputIsIgnored() {
        var e = engine()
        e.update(time: 0, z: 0.5, confidence: 0.9, slope: 0.5)
        e.update(time: 0.05, z: .nan, confidence: 0.9, slope: 0.5)
        e.update(time: 0.1, z: .infinity, confidence: 0.9, slope: 0.5)
        e.update(time: 0.15, z: -3, confidence: 0.9, slope: 0.5)
        XCTAssertTrue(e.x.isFinite)
        XCTAssertEqual(e.x, 0.5, accuracy: 0.05)
    }

    func testApproachAndRetreatAreClassified() {
        var a = engine(), r = engine()
        var t = 0.0
        for i in 0..<100 {
            t += 0.05
            a.update(time: t, z: 0.3 + 0.01 * Double(i), confidence: 0.9, slope: 0.5)    // diopters up = nearer
            r.update(time: t, z: 1.3 - 0.01 * Double(i), confidence: 0.9, slope: 0.5)
        }
        XCTAssertTrue([.approaching, .accelerating, .decelerating].contains(a.trend))
        XCTAssertLessThan(a.radialSpeed, 0)
        XCTAssertGreaterThan(r.radialSpeed, 0)
    }

    func testPhoneMotionFeedForwardTracksAMovingRig() {
        // Static subject, the rig walks forward at 0.5 m/s. With the ARKit rate fed in, the engine
        // follows with less lag than the readings alone give it.
        var plain = engine(), ego = engine()
        var t = 0.0
        var lagPlain = 0.0, lagEgo = 0.0
        for i in 0..<100 {
            t += 0.05
            let d = 4.0 - 0.5 * t
            let x = 1.0 / d
            plain.update(time: t, z: x, confidence: 0.9, slope: 0.5)
            ego.update(time: t, z: x, confidence: 0.9, slope: 0.5, egoRate: 0.5 * x * x)
            if i > 40 { lagPlain += abs(plain.x - x); lagEgo += abs(ego.x - x) }
        }
        XCTAssertLessThanOrEqual(lagEgo, lagPlain)
    }
}

// MARK: - Driver safety

final class FocusDriverTests: XCTestCase {
    func testNeverExceedsMaxSpeed() {
        var d = FocusDriver(start: 0.2)
        var last = d.command
        for _ in 0..<200 {
            let c = d.step(target: 0.9, dt: 0.05, maxSpeed: 0.20, deadZone: 0.004)
            XCTAssertLessThanOrEqual(abs(c - last), 0.20 * 0.05 + 1e-12)
            last = c
        }
        XCTAssertEqual(d.command, 0.9, accuracy: 0.01)
    }

    func testStaysInsideZeroToOneAndIgnoresGarbage() {
        var d = FocusDriver(start: 0.99)
        for _ in 0..<100 { d.step(target: 5, dt: 0.05, maxSpeed: 3, deadZone: 0.004) }
        XCTAssertLessThanOrEqual(d.command, 1)
        let before = d.command
        d.step(target: .nan, dt: 0.05, maxSpeed: 3, deadZone: 0.004)
        d.step(target: 0.5, dt: 0, maxSpeed: 3, deadZone: 0.004)
        d.step(target: 0.5, dt: 0.05, maxSpeed: 0, deadZone: 0.004)
        XCTAssertEqual(d.command, before, accuracy: 1e-12)
    }

    func testDeadZoneKeepsAStillLensStill() {
        var d = FocusDriver(start: 0.5)
        for _ in 0..<100 { d.step(target: 0.5 + 0.003, dt: 0.05, maxSpeed: 0.2, deadZone: 0.004) }
        XCTAssertEqual(d.command, 0.5, accuracy: 1e-12)
    }
}

// MARK: - Calibration steadiness gate

final class StabilityMonitorTests: XCTestCase {
    private func feed(_ m: inout StabilityMonitor, seconds: Double, hz: Double = 20,
                      x: (Double) -> Double, conf: Double = 0.9) -> Double {
        var t = 0.0
        while t < seconds { m.add(time: t, inverse: x(t), confidence: conf); t += 1 / hz }
        return t
    }

    func testSteadySubjectIsAcceptedWithTheMedianDistance() {
        var m = StabilityMonitor()
        var seed = 7.0
        let end = feed(&m, seconds: 2) { _ in seed = (seed * 9301 + 49297).truncatingRemainder(dividingBy: 233280); return (1 / 1.8) * (1 + 0.01 * (seed / 233280 - 0.5)) }
        let r = m.assess(now: end)
        XCTAssertEqual(r.verdict, .ok)
        XCTAssertEqual(r.distance!, 1.8, accuracy: 0.03)
    }

    func testWalkingSubjectIsRejected() {
        var m = StabilityMonitor()
        let end = feed(&m, seconds: 2) { t in 1.0 / (1.5 + 0.4 * t) }          // 0.4 m/s
        XCTAssertNotEqual(m.assess(now: end).verdict, .ok)
    }

    func testQuantile() {
        XCTAssertEqual(StabilityMonitor.quantile([1, 2, 3, 4], 0.25), 1.75, accuracy: 1e-12)
        XCTAssertEqual(StabilityMonitor.quantile([5], 0.75), 5)
    }

    func testJumpyReadingsAreRejected() {
        var m = StabilityMonitor()
        var flip = false
        let end = feed(&m, seconds: 2) { _ in flip.toggle(); return flip ? 1 / 1.4 : 1 / 2.2 }
        XCTAssertEqual(m.assess(now: end).verdict, .unstable)
    }

    func testLowConfidenceIsRejectedWithAClearReason() {
        var m = StabilityMonitor()
        let end = feed(&m, seconds: 2, x: { _ in 1 / 1.8 }, conf: 0.3)
        let r = m.assess(now: end)
        XCTAssertEqual(r.verdict, .lowConfidence)
        XCTAssertFalse(r.advice.isEmpty)
    }

    func testStaleOrMissingReadingsMeanNoSubject() {
        var m = StabilityMonitor()
        XCTAssertEqual(m.assess(now: 10).verdict, .noSubject)
        let end = feed(&m, seconds: 2, x: { _ in 1 / 1.8 })
        XCTAssertEqual(m.assess(now: end + 1.0).verdict, .noSubject)
    }

    func testNeedsEnoughSamples() {
        var m = StabilityMonitor()
        for i in 0..<4 { m.add(time: Double(i) * 0.05, inverse: 0.5, confidence: 0.9) }
        XCTAssertEqual(m.assess(now: 0.2).verdict, .collecting)
    }
}

// MARK: - Per-mode calibration plans and data

final class CalibrationPlanTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testRecommendedDefaultsPerMode() {
        XCTAssertEqual(CalibrationPlan.defaults(for: .face).distances, [0.8, 1.8, 3.5])
        XCTAssertEqual(CalibrationPlan.defaults(for: .body).distances, [1.5, 3.0, 5.0])
        XCTAssertEqual(CalibrationPlan.defaults(for: .animal).distances, [1.0, 2.5, 4.0])
        XCTAssertEqual(CalibrationPlan.defaults(for: .object).distances, [0.30, 0.38, 0.48])   // products: 1-1.5 ft
        XCTAssertTrue(CalibrationPlan.defaults(for: .object).isValid)
    }

    func testEditingOneModeLeavesTheOthersAlone() {
        let d = freshDefaults()
        var object = CalibrationPlanStore.load(.object, defaults: d)
        object.set(0, to: 0.32)
        CalibrationPlanStore.save(object, for: .object, defaults: d)
        XCTAssertEqual(CalibrationPlanStore.load(.object, defaults: d).near, 0.32, accuracy: 1e-9)
        XCTAssertEqual(CalibrationPlanStore.load(.face, defaults: d), .defaults(for: .face))
        XCTAssertEqual(CalibrationPlanStore.load(.body, defaults: d), .defaults(for: .body))
        XCTAssertEqual(CalibrationPlanStore.load(.animal, defaults: d), .defaults(for: .animal))
    }

    func testResetReturnsOnlyThatModeToDefaults() {
        let d = freshDefaults()
        var face = CalibrationPlan.defaults(for: .face); face.set(2, to: 4.5)
        var body = CalibrationPlan.defaults(for: .body); body.set(0, to: 2.0)
        CalibrationPlanStore.save(face, for: .face, defaults: d)
        CalibrationPlanStore.save(body, for: .body, defaults: d)
        CalibrationPlanStore.reset(.face, defaults: d)
        XCTAssertEqual(CalibrationPlanStore.load(.face, defaults: d), .defaults(for: .face))
        XCTAssertEqual(CalibrationPlanStore.load(.body, defaults: d).near, 2.0)
    }

    func testEditsKeepOrderAndSpacing() {
        var p = CalibrationPlan.defaults(for: .face)
        p.set(0, to: 3.0)                       // pushing near out past middle drags the others out
        XCTAssertTrue(p.isValid)
        XCTAssertGreaterThan(p.middle, p.near)
        XCTAssertGreaterThan(p.far, p.middle)
        p.set(0, to: 0.01)                      // clamped to the limit
        XCTAssertEqual(p.near, CalibrationPlan.limits.lowerBound, accuracy: 1e-9)
    }

    func testInvalidStoredPlanFallsBackToDefaults() {
        let d = freshDefaults()
        let bad = ["face": CalibrationPlan(near: 3, middle: 2, far: 1)]
        d.set(try! JSONEncoder().encode(bad), forKey: CalibrationPlanStore.key)
        XCTAssertEqual(CalibrationPlanStore.load(.face, defaults: d), .defaults(for: .face))
    }

    func testEachModeKeepsItsOwnMarksAndCurveWhileMarkingAnother() {
        var lib = ProfileLibrary()
        for (i, d) in CalibrationPlan.defaults(for: .face).distances.enumerated() {
            lib.updateActive(subject: "face") { $0.add(distance: d, focus: 0.2 + 0.2 * Double(i), confirmed: d, quality: 0.9) }
        }
        let faceBefore = lib.active.map(for: "face")
        for (i, d) in CalibrationPlan.defaults(for: .object).distances.enumerated() {
            lib.updateActive(subject: "object") { $0.add(distance: d, focus: 0.3 + 0.1 * Double(i), confirmed: d) }
        }
        XCTAssertEqual(lib.active.map(for: "face"), faceBefore)                          // untouched
        XCTAssertEqual(lib.active.map(for: "object").points.count, 3)
        XCTAssertTrue(lib.active.map(for: "body").points.isEmpty)
        XCTAssertTrue(lib.active.map(for: "animal").points.isEmpty)
        let fx = 1 / 1.8
        XCTAssertNotEqual(lib.active.map(for: "face").focus(forInverseDistance: fx),
                          lib.active.map(for: "object").focus(forInverseDistance: fx))   // separate curves
    }
}

// MARK: - Migration and saved settings

final class MigrationTests: XCTestCase {
    private func freshDefaults() -> UserDefaults {
        let name = "test.\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        d.removePersistentDomain(forName: name)
        return d
    }

    func testMarksSavedByTheOldVersionLoadUnchangedAndAreBackedUp() throws {
        let id = UUID().uuidString, pid = UUID().uuidString
        let json = """
        {"profiles":[{"id":"\(id)","name":"Old","map":{"points":[
          {"id":"\(pid)","distance":1.5,"focus":0.4}]},
          "otherMaps":{"body":{"points":[{"id":"\(UUID().uuidString)","distance":3,"focus":0.6}]}}}],"activeID":"\(id)"}
        """
        let d = freshDefaults()
        d.set(Data(json.utf8), forKey: ProfileStore.key)
        let lib = ProfileStore.load(defaults: d)
        XCTAssertEqual(lib.active.map.points.count, 1)
        XCTAssertEqual(lib.active.map.points[0].focus, 0.4, accuracy: 1e-12)
        XCTAssertNil(lib.active.map.points[0].confirmed)
        XCTAssertEqual(lib.active.map(for: "body").points.count, 1)
        XCTAssertEqual(d.data(forKey: ProfileStore.backupKey), Data(json.utf8))      // verbatim copy kept
    }

    func testBackupIsTakenOnceAndNotOverwritten() {
        let d = freshDefaults()
        var lib = ProfileLibrary()
        lib.updateActive { $0.add(distance: 1, focus: 0.3) }
        ProfileStore.save(lib, defaults: d)
        _ = ProfileStore.load(defaults: d)
        let first = d.data(forKey: ProfileStore.backupKey)
        lib.updateActive { $0.add(distance: 2, focus: 0.5) }
        ProfileStore.save(lib, defaults: d)
        _ = ProfileStore.load(defaults: d)
        XCTAssertNotNil(first)
        XCTAssertEqual(d.data(forKey: ProfileStore.backupKey), first)
    }

    func testUnreadableMarksAreParkedNotErased() {
        let d = freshDefaults()
        let junk = Data("not json".utf8)
        d.set(junk, forKey: ProfileStore.key)
        _ = ProfileStore.load(defaults: d)
        XCTAssertEqual(d.data(forKey: ProfileStore.rescueKey), junk)
    }

    func testNewMarkMetadataRoundTrips() throws {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "object") { $0.add(distance: 1.1, focus: 0.3, confirmed: 1.0, quality: 0.8) }
        let back = try JSONDecoder().decode(ProfileLibrary.self, from: JSONEncoder().encode(lib))
        XCTAssertEqual(back, lib)
        XCTAssertEqual(back.active.map(for: "object").points[0].confirmed, 1.0)
    }

    func testSavedRuntimeSettingsAreNeverReplacedBySourceDefaults() {
        let ud = UserDefaults.standard
        let keys = ["settings.smoothing", "settings.maxSpeed", "settings.offsetCm"]
        let saved = keys.map { ud.object(forKey: $0) }
        defer { for (k, v) in zip(keys, saved) { if let v { ud.set(v, forKey: k) } else { ud.removeObject(forKey: k) } } }
        ud.set(0.15, forKey: "settings.smoothing")
        ud.set(0.20, forKey: "settings.maxSpeed")
        ud.set(20.0, forKey: "settings.offsetCm")
        XCTAssertEqual(Settings.load("smoothing", default: 0.25), 0.15)
        XCTAssertEqual(Settings.load("maxSpeed", default: 0.8), 0.20)
        XCTAssertEqual(Settings.load("offsetCm", default: 0), 20)
        XCTAssertEqual(ud.double(forKey: "settings.smoothing"), 0.15)       // reading did not rewrite them
    }
}

final class EstimateFormatTests: XCTestCase {
    func testDistancesAreRoundedSoTheyDoNotClaimFalsePrecision() {
        XCTAssertEqual(EstimateFormat.rounded(0.83), 0.85, accuracy: 1e-9)
        XCTAssertEqual(EstimateFormat.rounded(1.83), 1.8, accuracy: 1e-9)
        XCTAssertEqual(EstimateFormat.rounded(3.4), 3.5, accuracy: 1e-9)
        XCTAssertEqual(EstimateFormat.rounded(7.3), 7.5, accuracy: 1e-9)
        XCTAssertTrue(EstimateFormat.text(1.83).hasPrefix("≈"))
        XCTAssertEqual(EstimateFormat.reliability(0.9), "good")
        XCTAssertEqual(EstimateFormat.reliability(0.2), "low")
    }
}

// MARK: - Lens metadata (diagnostic only)

final class LensMetadataTests: XCTestCase {
    private func packet(category: UInt8, parameter: UInt8, type: UInt8, payload: [UInt8]) -> Data {
        var b: [UInt8] = [0xFF, UInt8(4 + payload.count), 0x00, 0x00, category, parameter, type, 0x00] + payload
        while b.count % 4 != 0 { b.append(0) }
        return Data(b)
    }

    func testReadsLensNameAndDistanceText() {
        let name = packet(category: 12, parameter: 9, type: 5, payload: Array("Sigma 18-35mm".utf8))
        let dist = packet(category: 12, parameter: 12, type: 5, payload: Array("1.2m".utf8) + [0])
        XCTAssertEqual(BMDProtocol.lensType(in: name), "Sigma 18-35mm")
        XCTAssertEqual(BMDProtocol.lensDistance(in: dist), "1.2m")
        XCTAssertNil(BMDProtocol.lensDistance(in: name))
        XCTAssertNil(BMDProtocol.focusValue(in: dist))       // never mistaken for a focus command
    }

    func testDistanceTextFormats() {
        XCTAssertEqual(BMDProtocol.metres(fromLensDistance: "1.2m")!, 1.2, accuracy: 1e-9)
        XCTAssertEqual(BMDProtocol.metres(fromLensDistance: "1200mm")!, 1.2, accuracy: 1e-9)
        XCTAssertEqual(BMDProtocol.metres(fromLensDistance: "120 cm")!, 1.2, accuracy: 1e-9)
        XCTAssertEqual(BMDProtocol.metres(fromLensDistance: "4ft")!, 1.2192, accuracy: 1e-9)
        XCTAssertEqual(BMDProtocol.metres(fromLensDistance: "Inf"), .infinity)
        XCTAssertNil(BMDProtocol.metres(fromLensDistance: "unknown"))
        XCTAssertNil(BMDProtocol.metres(fromLensDistance: "1.2parsecs"))
    }
}

// MARK: - Lens presets

final class LensPresetTests: XCTestCase {
    func testRenameDuplicateAndFocalLength() {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "face") { $0.add(distance: 1, focus: 0.3); $0.add(distance: 2, focus: 0.5) }
        lib.renameActive("  Panasonic 7-14 @ 10  ")
        XCTAssertEqual(lib.active.name, "Panasonic 7-14 @ 10")
        lib.renameActive("   ")                                   // empty names are ignored
        XCTAssertEqual(lib.active.name, "Panasonic 7-14 @ 10")
        lib.setActiveFocalLength(10)
        XCTAssertEqual(lib.active.focalLengthMM, 10)
        let original = lib.active
        lib.duplicateActive()
        XCTAssertEqual(lib.profiles.count, 2)
        XCTAssertNotEqual(lib.active.id, original.id)
        XCTAssertEqual(lib.active.name, "Panasonic 7-14 @ 10 copy")
        XCTAssertEqual(lib.active.map, original.map)              // marks copied
        lib.updateActive(subject: "face") { $0.removeAll() }      // editing the copy...
        XCTAssertEqual(lib.profiles.first { $0.id == original.id }!.map, original.map)   // ...leaves the original
    }

    func testSummaryShowsWhatIsCalibrated() {
        var p = FocusProfile(name: "Test", focalLengthMM: 10)
        XCTAssertEqual(LensPresetMenu.summary(p), "10 mm · Not calibrated yet")
        p.update(subject: "object") { $0.add(distance: 1, focus: 0.3); $0.add(distance: 2.5, focus: 0.6) }
        p.update(subject: "face") { $0.add(distance: 1, focus: 0.3); $0.add(distance: 2, focus: 0.5) }
        XCTAssertEqual(p.calibratedModes, ["face", "object"])
        XCTAssertEqual(LensPresetMenu.summary(p), "10 mm · Face, Object calibrated")
    }
}

// MARK: - Solo Body calibration helpers

final class SoloBodyCalibrationTests: XCTestCase {
    func testTargetsSitInsideTheFaceCalibration() {
        var face = FocusMap()
        face.add(distance: 0.8, focus: 0.2); face.add(distance: 1.8, focus: 0.5); face.add(distance: 3.5, focus: 0.7)
        let t = FocusController.learningTargets(for: face)
        XCTAssertEqual(t.count, 4)
        XCTAssertGreaterThanOrEqual(t[0], 1.0); XCTAssertLessThan(t[2], 3.5)   // not closer than 1 m; inside the far end
        XCTAssertLessThan(t[0], t[1]); XCTAssertLessThan(t[1], t[2])          // near to far
        XCTAssertEqual(t[3], 5.25, accuracy: 1e-9)                            // 4th: 1.5x the far Face mark
        XCTAssertEqual(FocusController.learningTargets(for: FocusMap()), [1.5, 2.2, 3.0, 4.5])   // fallback
    }

    func testFarExtensionKeepsGoingPastTheFaceCurve() {
        var face = FocusMap()
        face.add(distance: 1.0, focus: 0.30); face.add(distance: 2.0, focus: 0.60)
        let held = face.focus(forDistance: 4.0)!                       // normal curve: held after 25 %
        let extended = face.focusExtendingFar(forInverseDistance: 1 / 4.0)!
        XCTAssertGreaterThan(extended, held)                          // keeps extending towards far
        XCTAssertLessThanOrEqual(extended, 1)
        XCTAssertEqual(face.focusExtendingFar(forInverseDistance: 1 / 1.5)!, face.focus(forDistance: 1.5)!, accuracy: 1e-12)
        XCTAssertEqual(face.focusExtendingFar(forInverseDistance: 1 / 50)!, face.focusExtendingFar(forInverseDistance: 1 / 4.0)!, accuracy: 1e-12)   // capped at 2x
    }

    func testSpokenDistances() {
        XCTAssertEqual(FocusController.spoken(0.5), "half a metre")
        XCTAssertEqual(FocusController.spoken(-0.31), "30 centimetres")
        XCTAssertEqual(FocusController.spoken(0.02), "10 centimetres")
        XCTAssertEqual(FocusController.spoken(1.0), "1 metre")
        XCTAssertEqual(FocusController.spoken(1.46), "1.5 metres")
    }
}

// MARK: - Lens closest-focus anchor

final class ClosestFocusAnchorTests: XCTestCase {
    func testAnchorAddsTheLensLimitBelowTheNearestMark() {
        var m = FocusMap()
        m.add(distance: 1.0, focus: 0.40); m.add(distance: 3.0, focus: 0.80)
        let a = m.anchoredNear(at: 0.25)
        XCTAssertEqual(a.points.count, 3)
        XCTAssertEqual(a.focus(forDistance: 0.25)!, 0.0, accuracy: 1e-9)
        XCTAssertLessThan(a.focus(forDistance: 0.3)!, m.focus(forDistance: 0.3)!)      // near the limit: heads for it
        XCTAssertLessThan(a.focus(forDistance: 0.4)!, a.focus(forDistance: 0.6)!)      // and keeps going nearer
        XCTAssertEqual(a.focus(forDistance: 2.0)!, m.focus(forDistance: 2.0)!, accuracy: 0.02)   // far side barely moves
        XCTAssertEqual(m.points.count, 2)                                                // original untouched
    }

    func testNoAnchorWithoutRealMarksOrWhenItIsNotNearer() {
        var one = FocusMap(); one.add(distance: 1.0, focus: 0.4)
        XCTAssertEqual(one.anchoredNear(at: 0.25).points.count, 1)                       // one mark: no anchor
        var m = FocusMap(); m.add(distance: 0.3, focus: 0.1); m.add(distance: 2, focus: 0.7)
        XCTAssertEqual(m.anchoredNear(at: 0.29).points.count, 2)                         // too close to a real mark
    }

    func testPanasonicPresetsKnowTheirClosestFocus() {
        var p = FocusProfile(name: "7-14mm @ 14", focalLengthMM: 14)
        XCTAssertEqual(p.effectiveClosestFocus, 0.25)
        XCTAssertTrue(p.anchorEnabled)
        p.useClosestAnchor = false
        XCTAssertFalse(p.anchorEnabled)
        let other = FocusProfile(name: "Sigma 18-35", focalLengthMM: 24)
        XCTAssertNil(other.effectiveClosestFocus)
        XCTAssertFalse(other.anchorEnabled)
    }
}

// MARK: - Animal mode left out

final class OfferedModesTests: XCTestCase {
    func testAnimalIsNotOfferedButItsDataIsKept() {
        XCTAssertEqual(Subject.offered, [.face, .body, .object])
        var lib = ProfileLibrary()
        lib.updateActive(subject: "animal") { $0.add(distance: 1, focus: 0.3); $0.add(distance: 2, focus: 0.5) }
        XCTAssertEqual(lib.active.map(for: "animal").points.count, 2)      // saved Animal marks untouched
        XCTAssertFalse(lib.active.calibratedModes.contains("animal"))       // but not listed
    }
}


// MARK: - Offset change keeps calibration valid

final class OffsetShiftTests: XCTestCase {
    func testShiftingMarksKeepsFocusForTheSamePhoneReading() {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "face") { $0.add(distance: 1.0, focus: 0.4, confirmed: 0.8); $0.add(distance: 3.0, focus: 0.8) }
        lib.updateActive(subject: "object") { $0.add(distance: 0.5, focus: 0.2); $0.add(distance: 0.7, focus: 0.3) }
        // At a mark the same phone reading gives exactly the same focus after the shift. Between marks the
        // curve is interpolated in 1/distance, which a shift in metres bends slightly, so allow 0.02 there
        // (the test failed at 1e-9 on 30 Nov 2026: 0.667 vs 0.679 halfway across a 1-3 m gap with an 18 cm shift).
        let face = lib.active.map(for: "face")
        let atMark = face.focus(forDistance: 1.0)!, between = face.focus(forDistance: 1.8)!
        lib.shiftAllMarks(by: -0.18)                             // offset changed 20 cm -> 2 cm
        let shifted = lib.active.map(for: "face")
        XCTAssertEqual(shifted.focus(forDistance: 1.0 - 0.18)!, atMark, accuracy: 1e-9)
        XCTAssertEqual(shifted.focus(forDistance: 1.8 - 0.18)!, between, accuracy: 0.02)
        XCTAssertEqual(lib.active.map(for: "face").points.first { $0.confirmed != nil }!.confirmed, 0.8)   // tape value kept
        let object = lib.active.map(for: "object").points.map(\.distance).sorted()
        XCTAssertEqual(object[0], 0.32, accuracy: 1e-9)
        XCTAssertEqual(object[1], 0.52, accuracy: 1e-9)
    }
}

// MARK: - Shallow Focus Mode

final class ShallowFocusTests: XCTestCase {
    func testStandardModeIsUnchanged() {
        let p = FocusController.engineParams(smoothing: 0.15, predictive: true, shallow: nil, closest: 0.28)
        XCTAssertEqual(p.tau, 0.15, accuracy: 1e-12)
        XCTAssertEqual(p.stillTau, 0.50, accuracy: 1e-12)
        XCTAssertEqual(p.lead, 0.10, accuracy: 1e-12)
        XCTAssertFalse(p.fadeLeadWithMotion)
        XCTAssertNil(p.maxTargetInverse)
        var off = ShallowFocusSettings(); off.enabled = false            // saved but switched off = standard
        XCTAssertEqual(FocusController.engineParams(smoothing: 0.15, predictive: true, shallow: off, closest: 0.28), p)
    }

    func testShallowModeAppliesItsSettings() {
        let s = ShallowFocusSettings(enabled: true, settle: 0.30, predictionMs: 150, fadePredictionWhenSlowing: true)
        let p = FocusController.engineParams(smoothing: 0.15, predictive: true, shallow: s, closest: 0.28)
        XCTAssertEqual(p.stillTau, 0.30, accuracy: 1e-12)
        XCTAssertEqual(p.lead, 0.15, accuracy: 1e-12)
        XCTAssertTrue(p.fadeLeadWithMotion)
        XCTAssertEqual(p.maxTargetInverse!, 1 / 0.28, accuracy: 1e-9)
        XCTAssertEqual(FocusController.engineParams(smoothing: 0.15, predictive: false, shallow: s, closest: nil).lead, 0)
        XCTAssertEqual(FocusController.engineParams(smoothing: 0.40, predictive: true, shallow: s, closest: nil).stillTau,
                       0.40, accuracy: 1e-12)                            // never calmer than the user's own smoothing
    }

    func testSettingsAreSavedPerLensAndOldPresetsDecode() throws {
        var lib = ProfileLibrary()
        let first = lib.activeID
        lib.setActiveShallow(ShallowFocusSettings(enabled: true, settle: 0.05, predictionMs: 900))
        XCTAssertEqual(lib.active.shallow!.settle, ShallowFocusSettings.settleRange.lowerBound)   // clamped
        XCTAssertEqual(lib.active.shallow!.predictionMs, 250)                                       // clamped
        lib.add(name: "Sigma 18-35 @ 25", focalLengthMM: 25)
        XCTAssertNil(lib.active.shallow)                                                            // new lens: off
        XCTAssertEqual(lib.profiles.first { $0.id == first }!.shallow?.enabled, true)               // first lens kept
        let back = try JSONDecoder().decode(ProfileLibrary.self, from: JSONEncoder().encode(lib))
        XCTAssertEqual(back, lib)
        let old = #"{"id":"\#(UUID().uuidString)","name":"Old","map":{"points":[]}}"#
        XCTAssertNil(try JSONDecoder().decode(FocusProfile.self, from: Data(old.utf8)).shallow)
    }

    func testPredictionFadesWhenTheSubjectStops() {
        var p = EngineParams(); p.tau = 0.15; p.stillTau = 0.30; p.lead = 0.15; p.fadeLeadWithMotion = true
        var e = FocusEngine(params: p)
        var t = 0.0
        for i in 0..<60 { t += 0.05; e.update(time: t, z: 0.4 + 0.02 * Double(i), confidence: 0.95, slope: 0.5) }
        let moving = e.output(t)!
        XCTAssertGreaterThan(moving.target, moving.smoothed)               // still predicts while moving
        for _ in 0..<80 { t += 0.05; e.update(time: t, z: 1.6, confidence: 0.95, slope: 0.5) }
        let stopped = e.output(t)!
        XCTAssertEqual(stopped.target, stopped.smoothed, accuracy: 0.01)   // no lead once still
    }

    func testPredictionNeverAimsPastTheLensLimit() {
        var p = EngineParams(); p.lead = 0.25; p.leadCap = 0.5; p.maxTargetInverse = 1 / 0.9
        var e = FocusEngine(params: p)
        var t = 0.0
        for i in 0..<60 { t += 0.05; e.update(time: t, z: 0.5 + 0.01 * Double(i), confidence: 0.95, slope: 0.5) }
        XCTAssertLessThanOrEqual(e.output(t)!.target, max(1 / 0.9, e.x) + 1e-12)
    }
}

// MARK: - Re-sync and preset switching

final class ResyncTests: XCTestCase {
    func testShiftFocusSlidesEveryModeOfActivePresetOnly() {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "face") { $0.add(distance: 0.9, focus: 0.726); $0.add(distance: 1.5, focus: 0.816) }
        lib.updateActive(subject: "body") { $0.add(distance: 1.5, focus: 0.80); $0.add(distance: 3, focus: 0.85) }
        let sigmaID = lib.activeID
        lib.add(name: "Panasonic", focalLengthMM: 14)
        lib.updateActive(subject: "face") { $0.add(distance: 1, focus: 0.3); $0.add(distance: 2, focus: 0.5) }
        let panasonic = lib.active
        lib.activeID = sigmaID
        lib.shiftActiveFocus(by: -0.09)
        let s = lib.active
        XCTAssertEqual(s.map.focus(forDistance: 0.9)!, 0.636, accuracy: 1e-9)
        XCTAssertEqual(s.map.focus(forDistance: 1.5)!, 0.726, accuracy: 1e-9)
        XCTAssertEqual(s.map(for: "body").focus(forDistance: 3)!, 0.76, accuracy: 1e-9)
        XCTAssertEqual(s.map.points.map(\.distance).sorted(), [0.9, 1.5])            // distances unchanged
        XCTAssertEqual(lib.profiles.first { $0.id == panasonic.id }, panasonic)       // other lens untouched
    }

    func testShiftFocusClampsAndRestoreUndoes() {
        var lib = ProfileLibrary()
        lib.updateActive(subject: "face") { $0.add(distance: 1, focus: 0.05); $0.add(distance: 2, focus: 0.98) }
        let before = lib.active
        lib.shiftActiveFocus(by: 0.1)
        XCTAssertEqual(lib.active.map.points.map(\.focus).max()!, 1.0, accuracy: 1e-12)
        lib.restoreProfile(before)
        XCTAssertEqual(lib.active, before)
    }

    func testNearestPrefersActiveTwinWithSameFocalLength() {
        var lib = ProfileLibrary()
        lib.renameActive("25 mm"); lib.setActiveFocalLength(25)
        let first = lib.activeID
        lib.duplicateActive()                       // "25 mm copy", also 25 mm, now active
        let copy = lib.activeID
        XCTAssertEqual(lib.nearest(toMM: 25, preferring: copy)?.id, copy)    // stays on the copy
        XCTAssertEqual(lib.nearest(toMM: 25, preferring: first)?.id, first)
        XCTAssertNotNil(lib.nearest(toMM: 25))                               // old behaviour still answers
        lib.add(name: "35 mm", focalLengthMM: 35)
        XCTAssertEqual(lib.nearest(toMM: 35, preferring: copy)?.name, "35 mm")  // a better match still wins
    }
}

final class LensReportedTests: XCTestCase {
    func testMarkStoresLensReportedAndInfinityIsCapped() {
        var m = FocusMap()
        m.add(distance: 1.5, focus: 0.8, lensReported: 1.42)
        m.add(distance: 3.0, focus: 0.9, lensReported: .infinity)
        m.add(distance: 0.9, focus: 0.7)
        XCTAssertEqual(m.points.first { $0.distance == 1.5 }?.lensReported, 1.42)
        XCTAssertEqual(m.points.first { $0.distance == 3.0 }?.lensReported, 1000)
        XCTAssertNil(m.points.first { $0.distance == 0.9 }?.lensReported)
        let data = try! JSONEncoder().encode(m)                       // infinity never reaches JSON
        XCTAssertEqual(try! JSONDecoder().decode(FocusMap.self, from: data), m)
    }

    func testOldMarksWithoutLensReportedStillDecode() {
        let json = #"{"points":[{"id":"6F9619FF-8B86-D011-B42D-00C04FC964FF","distance":1.5,"focus":0.8}]}"#
        let m = try! JSONDecoder().decode(FocusMap.self, from: Data(json.utf8))
        XCTAssertEqual(m.points.count, 1)
        XCTAssertNil(m.points[0].lensReported)
    }
}

/// Uses the real Sigma 18-35 + Metabones numbers from 30 Nov 2026: marks (focus, lens report)
/// 0.537/15 cm, 0.639/35 cm, 0.682/59 cm; the slider sweep earlier in the same session showed
/// 0.821 -> 15 cm, 0.872 -> 21 cm, 0.915 -> 35 cm, i.e. the scale had slid by about +0.28.
final class LensSyncTests: XCTestCase {
    private var marks: [FocusPoint] {
        [FocusPoint(distance: 2.50, focus: 0.682, lensReported: 0.59),
         FocusPoint(distance: 1.47, focus: 0.639, lensReported: 0.35),
         FocusPoint(distance: 0.85, focus: 0.537, lensReported: 0.15)]
    }

    func testMarkFocusHitsMarksExactly() {
        XCTAssertEqual(LensSync.markFocus(forLensReport: 0.35, points: marks)!, 0.639, accuracy: 1e-9)
        XCTAssertEqual(LensSync.markFocus(forLensReport: 0.15, points: marks)!, 0.537, accuracy: 1e-9)
    }

    func testRealSweepGivesAConsistentSlide() {
        let e = [(0.821, 0.15), (0.872, 0.21), (0.915, 0.35)].compactMap {
            LensSync.estimate(sentFocus: $0.0, lensReport: $0.1, points: marks)
        }
        XCTAssertEqual(e.count, 3)
        for v in e { XCTAssertEqual(v, 0.28, accuracy: 0.015) }
        XCTAssertEqual(LensSync.combine(e)!, 0.28, accuracy: 0.015)
    }

    func testRefusesWhatItCannotPlace() {
        XCTAssertNil(LensSync.markFocus(forLensReport: .infinity, points: marks))
        XCTAssertNil(LensSync.markFocus(forLensReport: 0.06, points: marks))      // far outside the marks
        XCTAssertNil(LensSync.estimate(sentFocus: 0.95, lensReport: 0.15, points: marks)) // slide 0.41 > max
        let old = marks.map { FocusPoint(distance: $0.distance, focus: $0.focus) }  // marks without reports
        XCTAssertNil(LensSync.markFocus(forLensReport: 0.35, points: old))
        let bad = [FocusPoint(distance: 2.5, focus: 0.5, lensReported: 0.59),       // focus falls as lens goes far
                   FocusPoint(distance: 1.5, focus: 0.6, lensReported: 0.35)]
        XCTAssertNil(LensSync.markFocus(forLensReport: 0.45, points: bad))
    }

    func testCombineNeedsAgreement() {
        XCTAssertNil(LensSync.combine([0.28, 0.27]))                   // too few
        XCTAssertEqual(LensSync.combine([0.28, 0.27, 0.29])!, 0.28, accuracy: 1e-9)
        XCTAssertNil(LensSync.combine([0.0, 0.28, 0.1, 0.2]))          // scattered
    }
}

// MARK: - End-stop guard and reconnect check (directive v2, items 1.1, 1.3, 4.2)

final class SafetyTests: XCTestCase {
    private var sigma: FocusMap {
        var m = FocusMap()
        m.add(distance: 2.50, focus: 0.682); m.add(distance: 1.47, focus: 0.639); m.add(distance: 0.85, focus: 0.537)
        return m
    }

    func testSafeRangeIsMarksPlusMarginWithoutAnchor() {
        let r = FocusController.safeFocusRange(marks: sigma, anchorOn: false)
        XCTAssertEqual(r.lowerBound, 0.437, accuracy: 1e-9)
        XCTAssertEqual(r.upperBound, 0.782, accuracy: 1e-9)
    }

    func testAnchorAllowsTheNearEnd() {
        let r = FocusController.safeFocusRange(marks: sigma, anchorOn: true)
        XCTAssertEqual(r.lowerBound, 0)
        XCTAssertEqual(r.upperBound, 0.782, accuracy: 1e-9)
    }

    func testRangeStaysInsideZeroToOne() {
        var m = FocusMap(); m.add(distance: 1, focus: 0.03); m.add(distance: 3, focus: 0.97)
        let r = FocusController.safeFocusRange(marks: m, anchorOn: false)
        XCTAssertEqual(r.lowerBound, 0); XCTAssertEqual(r.upperBound, 1)
        XCTAssertEqual(FocusController.safeFocusRange(marks: FocusMap(), anchorOn: false), 0...1)
    }

    func testMapExtrapolationInsideTheMarksStaysUnclamped() {
        // 25 % nearer than the nearest mark is the furthest the map extrapolates; it must fit the margin.
        let m = sigma
        let r = FocusController.safeFocusRange(marks: m, anchorOn: false)
        let f = m.focus(forDistance: 0.85 * 0.75)!
        XCTAssertTrue(r.contains(f), "extrapolated \(f) outside \(r)")
    }

    func testReconnectCheck() {
        typealias C = FocusController
        XCTAssertTrue(C.reconnectNeedsCheck(awayFor: nil, presetWantsCheck: true, hasMarks: true))    // first connect
        XCTAssertFalse(C.reconnectNeedsCheck(awayFor: 1.5, presetWantsCheck: true, hasMarks: true))   // radio blip
        XCTAssertTrue(C.reconnectNeedsCheck(awayFor: 30, presetWantsCheck: true, hasMarks: true))     // restarted
        // A preset selected just after connecting (focal length reported a moment later) is checked too.
        XCTAssertTrue(C.presetSwitchNeedsCheck(sinceConnect: 3, connectionWasRestart: true, presetWantsCheck: true, hasMarks: true, alreadyAsked: false))
        XCTAssertFalse(C.presetSwitchNeedsCheck(sinceConnect: 3, connectionWasRestart: true, presetWantsCheck: true, hasMarks: true, alreadyAsked: true))
        XCTAssertFalse(C.presetSwitchNeedsCheck(sinceConnect: 60, connectionWasRestart: true, presetWantsCheck: true, hasMarks: true, alreadyAsked: false))
        XCTAssertFalse(C.presetSwitchNeedsCheck(sinceConnect: 3, connectionWasRestart: false, presetWantsCheck: true, hasMarks: true, alreadyAsked: false))
        XCTAssertFalse(C.presetSwitchNeedsCheck(sinceConnect: 3, connectionWasRestart: true, presetWantsCheck: false, hasMarks: true, alreadyAsked: false))
        XCTAssertFalse(C.presetSwitchNeedsCheck(sinceConnect: nil, connectionWasRestart: true, presetWantsCheck: true, hasMarks: true, alreadyAsked: false))
        XCTAssertFalse(C.reconnectNeedsCheck(awayFor: 30, presetWantsCheck: false, hasMarks: true))   // "don't ask"
        XCTAssertFalse(C.reconnectNeedsCheck(awayFor: nil, presetWantsCheck: true, hasMarks: false))  // nothing to check
    }

    func testCheckOnConnectIsOptionalAndPerPreset() {
        var lib = ProfileLibrary()
        XCTAssertNil(lib.active.checkOnConnect)
        lib.setActiveCheckOnConnect(false)
        XCTAssertEqual(lib.active.checkOnConnect, false)
        let data = try! JSONEncoder().encode(lib)
        XCTAssertEqual(try! JSONDecoder().decode(ProfileLibrary.self, from: data).active.checkOnConnect, false)
    }
}

// MARK: - Lens-specific calibration distances (directive v2, item 1.9)

final class LensRecommendationTests: XCTestCase {
    func testIdentifyFromReportedNameOrPresetName() {
        typealias L = LensRecommendations
        XCTAssertEqual(L.identify(lensType: ".7x Sigma DC 18-35/1.7 HSM", presetName: "25 mm"), .sigma1835OnBooster)
        XCTAssertEqual(L.identify(lensType: nil, presetName: "Sigma 25"), .sigma1835OnBooster)
        XCTAssertEqual(L.identify(lensType: nil, presetName: "7-14mm @ 14"), .panasonic714)
        XCTAssertEqual(L.identify(lensType: nil, presetName: "25 mm"), .unknown)
    }

    func testPanasonicAndUnknownKeepTheGeneralDefaults() {
        XCTAssertNil(LensRecommendations.recommendation(for: .panasonic714, mode: "face"))
        XCTAssertNil(LensRecommendations.recommendation(for: .unknown, mode: "body"))
    }

    func testSigmaFaceRecommendationIsValidAndListsExtras() {
        let rec = LensRecommendations.recommendation(for: .sigma1835OnBooster, mode: "face")!
        XCTAssertTrue(rec.main.isValid)
        XCTAssertEqual(rec.all, [0.7, 0.9, 1.2, 1.5, 2.5])
        for mode in ["body", "object"] {
            XCTAssertTrue(LensRecommendations.recommendation(for: .sigma1835OnBooster, mode: mode)!.main.isValid, mode)
        }
    }

    func testMissingUsesTapeDistanceAndFivePercent() {
        let rec = LensRecommendations.recommendation(for: .sigma1835OnBooster, mode: "face")!
        var m = FocusMap()
        m.add(distance: 0.85, focus: 0.537, confirmed: 0.9)     // read 0.85, tape 0.9 -> covers 0.9
        m.add(distance: 1.47, focus: 0.639, confirmed: 1.5)
        m.add(distance: 2.50, focus: 0.682, confirmed: 2.5)
        XCTAssertEqual(LensRecommendations.missing(rec, in: m), [0.7, 1.2])
    }

    func testPlanStorePrefersPresetEditsThenRecommendation() {
        let d = UserDefaults(suiteName: "LensRecommendationTests")!
        d.removePersistentDomain(forName: "LensRecommendationTests")
        let sigma = UUID(), other = UUID()
        let rec = CalibrationPlan(near: 0.9, middle: 1.5, far: 2.5)
        XCTAssertEqual(CalibrationPlanStore.load(.face, preset: sigma, recommended: rec, defaults: d), rec)
        var edited = rec; edited.set(2, to: 3.0)
        CalibrationPlanStore.save(edited, for: .face, preset: sigma, defaults: d)
        XCTAssertEqual(CalibrationPlanStore.load(.face, preset: sigma, recommended: rec, defaults: d), edited)
        XCTAssertEqual(CalibrationPlanStore.load(.face, preset: other, defaults: d), .defaults(for: .face)) // not shared
        CalibrationPlanStore.reset(.face, preset: sigma, defaults: d)
        XCTAssertEqual(CalibrationPlanStore.load(.face, preset: sigma, recommended: rec, defaults: d), rec)
    }

    func testLensTypeIsRecordedOnceAndDecodesOptional() {
        var lib = ProfileLibrary()
        lib.recordActiveLensTypeIfUnset(".7x Sigma DC 18-35/1.7 HSM")
        lib.recordActiveLensTypeIfUnset("Something else")
        XCTAssertEqual(lib.active.lensType, ".7x Sigma DC 18-35/1.7 HSM")
        let back = try! JSONDecoder().decode(ProfileLibrary.self, from: try! JSONEncoder().encode(lib))
        XCTAssertEqual(back.active.lensType, lib.active.lensType)
    }
}

// MARK: - Field 30 Nov evening: child reads too far; turned face held a stale focus

final class PersonAndTurnedFaceTests: XCTestCase {
    func testChildScalesFaceAndBodyOnly() {
        XCTAssertEqual(PersonSize.adult.scale(for: .face), 1)
        XCTAssertEqual(PersonSize.child.scale(for: .face), 0.85, accuracy: 1e-12)
        XCTAssertEqual(PersonSize.child.scale(for: .body), 0.75, accuracy: 1e-12)
        XCTAssertEqual(PersonSize.child.scale(for: .object), 1)
    }

    func testTurnedFaceCorrectionIsGentleAndBounded() {
        let c = DepthTracker.turnedFaceCorrection
        XCTAssertEqual(c(0), 1, accuracy: 1e-12)                       // straight on: unchanged
        XCTAssertEqual(c(0.45), cos(0.45).squareRoot(), accuracy: 1e-12) // just turned: about 5 % nearer
        XCTAssertEqual(c(1.5), 0.8, accuracy: 1e-12)                   // side-on: never more than 20 %
        XCTAssertEqual(c(-0.6), c(0.6), accuracy: 1e-12)
        for y in stride(from: 0.0, through: 1.5, by: 0.1) { XCTAssertTrue((0.8...1.0).contains(c(y))) }
    }

    /// Field, 2 Dec: looking down at her hands read too far. Looking down or up now counts as turning away, with
    /// the same limits as a sideways turn; a small tilt (Vision jitters on a level face) changes nothing.
    func testLookingDownOrUpCountsAsTurningAway() {
        let turn = DepthTracker.headTurn
        XCTAssertEqual(turn(0.3, 0.1), 0.3, accuracy: 1e-12)              // level-ish face: sideways only
        XCTAssertEqual(turn(0, -0.1), 0, accuracy: 1e-12)                 // tilt jitter ignored
        XCTAssertEqual(turn(0, 0.65), 0.5, accuracy: 1e-12)               // looking down: past the 0.45 limit
        XCTAssertEqual(turn(0, -0.65), turn(0, 0.65), accuracy: 1e-12)    // up and down alike
        XCTAssertEqual(turn(0.3, 0.55), 0.5, accuracy: 1e-12)             // combined: hypot(0.3, 0.4)
        XCTAssertLessThan(turn(0, 0.5), 0.45)                             // a modest nod is still measured as is
        XCTAssertGreaterThan(turn(0, 1.2), DepthTracker.partTurnLimit)    // head right down: the body takes over
        XCTAssertEqual(DepthTracker.turnWord(yaw: 0.1, pitch: 0.6), "tilted")
        XCTAssertEqual(DepthTracker.turnWord(yaw: 0.6, pitch: 0.2), "turned")
    }

    func testTiltCorrectionIsGentleAndMatchesTheSidewaysRuleWhenLevel() {
        let c = DepthTracker.headTurnCorrection
        for y in stride(from: 0.0, through: 1.5, by: 0.1) {
            XCTAssertEqual(c(y, 0), DepthTracker.turnedFaceCorrection(yaw: y), accuracy: 1e-12)
        }
        XCTAssertEqual(c(0, 0.1), 1, accuracy: 1e-12)
        XCTAssertLessThan(c(0, 0.8), 1)                                   // tilted: read a little nearer
        XCTAssertGreaterThanOrEqual(c(0, 1.5), 0.9 - 1e-12)               // tilt alone never more than 10 %
        XCTAssertEqual(c(0, 0.8), c(0, -0.8), accuracy: 1e-12)
        for y in stride(from: 0.0, through: 1.5, by: 0.25) {
            for p in stride(from: -1.5, through: 1.5, by: 0.25) { XCTAssertTrue((0.75...1.0).contains(c(y, p))) }
        }
    }

    func testTurnedFaceStaysAboveTheEngineCutOff() {
        XCTAssertGreaterThan(DepthTracker.turnedFaceConfidence, EngineParams().minConfidence)
        XCTAssertGreaterThan(DepthTracker.partTurnConfidence, EngineParams().minConfidence)
    }

    func testPartlyTurnedFaceFollowsRelativelyWithoutAJump() {
        let d = DepthTracker.partlyTurnedDistance
        // Same width, same turn: exactly the distance the turn started at.
        XCTAssertEqual(d(1.5, 200, 0.9, 200, 0.9), 1.5, accuracy: 1e-12)
        // Face 25 % wider at the same turn: 25 % nearer.
        XCTAssertEqual(d(1.5, 200, 0.9, 250, 0.9), 1.2, accuracy: 1e-12)
        // Turning further narrows the face; the correction ratio cancels most of that.
        // Turning further without moving: the face narrows in step with the correction, distance unchanged.
        XCTAssertEqual(d(1.5, 200, 0.9, 200 * 0.85 / 0.9, 0.85), 1.5, accuracy: 1e-9)
        XCTAssertLessThan(DepthTracker.partTurnLimit, 1.2)
        XCTAssertGreaterThan(DepthTracker.partTurnLimit, 0.45)
    }
}

// MARK: - Flight recorder

final class FlightRecorderTests: XCTestCase {
    func testRowColumnsMatchHeaderAndEmptiesAreBlank() {
        let row = FlightRow(t: 1.2345, rawM: 1.5, confidence: 0.8, engineState: "tracking", commanded: 0.6391,
                            sent: true, afOn: true, status: "Following face")
        let cols = row.csv.split(separator: ",", omittingEmptySubsequences: false)
        XCTAssertEqual(cols.count, FlightRow.header.split(separator: ",").count)
        XCTAssertEqual(cols[0], "1.2345")   // a tenth of a millisecond, so replays line up exactly
        XCTAssertEqual(cols[2], "")         // detect_ms missing -> blank, not 0
        XCTAssertEqual(cols[14], "0.63910")
        XCTAssertEqual(cols[15], "1")
    }

    func testStatusIsQuotedSafely() {
        XCTAssertEqual(FlightRow.quote("Face lost, following \"body\"\nnow"), "\"Face lost, following \"\"body\"\" now\"")
    }

    func testFileNamesSortByTime() {
        let a = FlightRecorder.fileName(for: Date(timeIntervalSince1970: 1_800_000_000))
        let b = FlightRecorder.fileName(for: Date(timeIntervalSince1970: 1_800_000_060))
        XCTAssertTrue(a.hasPrefix("flight-") && a.hasSuffix(".csv"))
        XCTAssertLessThan(a, b)
    }

    func testRecordsAndWritesAFile() {
        let rec = FlightRecorder()
        rec.start(header: ["test"])
        XCTAssertTrue(rec.isRecording)
        rec.log(FlightRow(t: 0, rawM: 1.0, status: "a"), at: 100.0)
        rec.log(FlightRow(t: 0, rawM: 1.1, status: "b"), at: 100.05)
        rec.stop()
        let url = rec.lastFile!
        let exp = expectation(description: "flushed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
        let text = try! String(contentsOf: url)
        let lines = text.split(separator: "\n")
        XCTAssertEqual(lines.first, "# test")
        XCTAssertEqual(String(lines[1]), FlightRow.header)
        XCTAssertTrue(lines[2].hasPrefix("0.0000,reading"))
        XCTAssertTrue(lines[3].hasPrefix("0.0500,reading"))
        FlightRecorder.delete(url)
    }

    private func columns(_ line: String) -> [String: String] {
        let names = FlightRow.header.split(separator: ",").map(String.init)
        let values = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        XCTAssertEqual(names.count, values.count)
        return Dictionary(uniqueKeysWithValues: zip(names, values))
    }

    /// Review of Test 03: what the driver asked for, what really went over Bluetooth and what the lens reported
    /// are three different things and get their own columns. The lens distance text is kept exactly as sent.
    func testCommandTransmissionAndLensReportAreSeparateColumns() {
        let row = FlightRow(t: 0, commanded: 0.8, sent: true, lensDistanceM: 0.178, txFocus: 0.79, txAt: 100.02,
                            txAckMs: 61.54, lensDistanceRaw: "0.178m", lensDistanceAt: 99.5, status: "x")
        let c = columns(row.csv)
        XCTAssertEqual(c["commanded"], "0.80000")
        XCTAssertEqual(c["sent"], "1")
        XCTAssertEqual(c["tx_focus"], "0.79000")
        XCTAssertEqual(c["tx_t_s"], "100.0200")
        XCTAssertEqual(c["tx_ack_ms"], "61.5")
        XCTAssertEqual(c["lens_focus"], "")          // never reported (the Sigma on the Metabones): blank, not 0
        XCTAssertEqual(c["lens_focus_t_s"], "")
        XCTAssertEqual(c["lens_dist_m"], "0.178")
        XCTAssertEqual(c["lens_dist_raw"], "\"0.178m\"")
        XCTAssertEqual(c["lens_dist_t_s"], "99.5000")
        // A packet still in flight has no acknowledgement yet.
        XCTAssertEqual(columns(FlightRow(t: 0, txFocus: 0.79, txAt: 1, status: "x").csv)["tx_ack_ms"], "")
    }

    /// The Bluetooth and lens-report times are written on the log's own clock, like t_s, so the lag from a packet
    /// to the lens report can be read straight off the file. A report older than the log comes out negative.
    func testTransmissionAndReportTimesUseTheLogClock() {
        let rec = FlightRecorder()
        rec.start(header: ["test"])
        rec.log(FlightRow(t: 0, rawM: 1.0, status: "a"), at: 100.0)
        rec.log(FlightRow(t: 0, rawM: 1.0, txFocus: 0.8, txAt: 100.02, lensDistanceRaw: "1.2m",
                          lensDistanceAt: 99.5, status: "b"), at: 100.05)
        rec.stop()
        let url = rec.lastFile!
        let exp = expectation(description: "flushed")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exp.fulfill() }
        wait(for: [exp], timeout: 2)
        let lines = try! String(contentsOf: url).split(separator: "\n").map(String.init)
        let c = columns(lines[3])
        XCTAssertEqual(c["t_s"], "0.0500")
        XCTAssertEqual(c["tx_t_s"], "0.0200")
        XCTAssertEqual(c["lens_dist_t_s"], "-0.5000")
        XCTAssertEqual(c["lens_focus_t_s"], "")
        FlightRecorder.delete(url)
    }
}
