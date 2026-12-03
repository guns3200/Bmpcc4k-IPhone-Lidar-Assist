import XCTest
import Vision
import UIKit
@testable import BMPCCAutofocus

// Regression tests asked for by the independent review of Test 03 (1 Dec 2026): distance mapping across the whole
// range, calibration storage, tracking loss, settling, and a still subject not hunting. They run the REAL Swift
// map, engine and driver with the settings and marks of that test (Sigma 18-35 at 25 mm on the 0.71x Metabones).
// They check software behaviour only. Whether the eyes are sharp is decided by camera footage, never by these.

/// The five face marks from the Test 03 log header, exactly as saved (distance as the phone read it incl. the
/// 20 cm offset, focus, tape-measure distance, lens report). The 0.70 m mark was saved at the far end by mistake.
enum Test03 {
    static let marks: [(d: Double, f: Double, tape: Double, lens: Double)] = [
        (0.746, 1.0000, 0.70, 0.088), (0.893, 0.7343, 0.90, 0.124), (1.219, 0.8240, 1.20, 0.178),
        (1.492, 0.8655, 1.50, 0.262), (2.311, 0.9123, 2.20, 0.354)]
    static let badFocus = 1.0000

    static func savedMap() -> FocusMap {
        var m = FocusMap()
        for k in marks { m.add(distance: k.d, focus: k.f, confirmed: k.tape, lensReported: k.lens) }
        return m
    }

    /// What autofocus uses: FocusController.focusCurve = the marks minus the ones that contradict the others.
    static var curve: FocusMap { savedMap().consistent }

    /// Half the depth of field in diopters for that lens setting (f/2.0, 25 mm, 0.71x): ±0.068 D.
    static let halfDOF = 0.068

    /// How far a focus value sits from a subject at `distance`, in half depths of field (focus error divided by
    /// the curve's local focus-per-diopter slope there; also valid just beyond the end marks).
    static func dofError(focus: Double, distance: Double) -> Double {
        let x = 1.0 / distance
        let slope = curve.slope(atInverse: x)
        guard let ideal = curve.focus(forInverseDistance: x), slope > 1e-6 else { return .infinity }
        return abs(focus - ideal) / slope / halfDOF
    }

    /// Distance and focus of each mark, for comparing maps whose marks have different ids.
    static func values(_ m: FocusMap) -> [[Double]] { m.points.map { [$0.distance, $0.focus] } }
}

/// SplitMix64 with Box-Muller: the same sequence as the Python sizing script, so thresholds carry over.
struct SeededNoise {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    private mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
    private mutating func uniform() -> Double { Double(next() >> 11) * 0x1.0p-53 }
    mutating func gauss() -> Double {
        let u1 = max(uniform(), 1e-12), u2 = uniform()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}

// MARK: - Distance mapping

final class MappingRegressionTests: XCTestCase {
    /// Nearer subject = lower focus value, everywhere from 30 cm to 8 m, and always inside 0...1.
    func testTest03CurveNeverRunsBackwardsAcrossTheWholeRange() {
        let curve = Test03.curve
        var previous = Double.infinity
        var x = 1.0 / 8.0
        while x <= 1.0 / 0.30 {
            let f = curve.focus(forInverseDistance: x)!
            XCTAssertLessThanOrEqual(f, previous + 1e-12, String(format: "focus runs backwards at %.3f m", 1 / x))
            XCTAssertTrue((0...1).contains(f))
            previous = f
            x += 0.002
        }
        // The marks as saved fold back below 0.9 m (that is what the consistency filter is for).
        let saved = Test03.savedMap()
        XCTAssertGreaterThan(saved.focus(forDistance: 0.78)!, saved.focus(forDistance: 0.85)!)
    }

    /// The curve goes through every trusted mark and never overshoots between two neighbours.
    func testTest03CurvePassesThroughEveryTrustedMarkWithoutOvershoot() {
        let pts = Test03.curve.points
        XCTAssertEqual(pts.count, 4)
        for p in pts { XCTAssertEqual(Test03.curve.focus(forInverseDistance: p.inverse)!, p.focus, accuracy: 1e-9) }
        for (a, b) in zip(pts, pts.dropFirst()) {
            for i in 1..<20 {
                let x = a.inverse + (b.inverse - a.inverse) * Double(i) / 20
                let f = Test03.curve.focus(forInverseDistance: x)!
                XCTAssertGreaterThanOrEqual(f, min(a.focus, b.focus) - 1e-12)
                XCTAssertLessThanOrEqual(f, max(a.focus, b.focus) + 1e-12)
            }
        }
    }

    /// Beyond the end marks the curve carries on for 25 % of the distance, then holds: 2.311 m x 1.25 = 2.889 m
    /// at the far end, 0.893 m x 0.75 = 0.670 m at the near end. (Test 03's far still subject at 2.7-2.9 m sat
    /// right at this limit; a far mark at about 4 m would let focus follow further.)
    func testTest03EndsExtrapolateTwentyFivePercentThenHold() {
        let c = Test03.curve
        XCTAssertLessThan(c.focus(forDistance: 2.6)!, c.focus(forDistance: 2.88)!)
        XCTAssertEqual(c.focus(forDistance: 2.89)!, c.focus(forDistance: 4.0)!, accuracy: 1e-9)
        XCTAssertEqual(c.focus(forDistance: 4.0)!, c.focus(forDistance: 20.0)!, accuracy: 1e-9)
        XCTAssertGreaterThan(c.focus(forDistance: 0.75)!, c.focus(forDistance: 0.68)!)
        XCTAssertEqual(c.focus(forDistance: 0.669)!, c.focus(forDistance: 0.40)!, accuracy: 1e-9)
        XCTAssertLessThan(c.focus(forDistance: 0.40)!, 0.7343)               // never further than the 0.9 m mark
    }

    /// Leaving the bad mark out changes only the stretch next to it; from the 1.2 m mark outwards the curve is
    /// exactly what it was.
    func testIgnoringTheBadMarkLeavesTheRestOfTheCurveUntouched() {
        let saved = Test03.savedMap(), used = Test03.curve
        var d = 1.219
        while d <= 6 {
            XCTAssertEqual(used.focus(forDistance: d)!, saved.focus(forDistance: d)!, accuracy: 1e-12)
            d += 0.01
        }
        XCTAssertLessThan(abs(used.focus(forDistance: 1.0)! - saved.focus(forDistance: 1.0)!), 0.02)
    }

    /// Reading the curve backwards (focus -> distance) gives the same distance, inside the marked range.
    func testTest03CurveReadsBackToTheSameDistance() {
        var d = 0.90
        while d <= 2.30 {
            let f = Test03.curve.focus(forDistance: d)!
            XCTAssertEqual(Test03.curve.inverseDistance(forFocus: f)!, 1 / d, accuracy: 1e-6)
            d += 0.05
        }
    }
}

// MARK: - Calibration storage

final class CalibrationStorageTests: XCTestCase {
    private func withDefaults(_ body: (UserDefaults) -> Void) {
        let suite = "review-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        body(defaults)
        defaults.removePersistentDomain(forName: suite)
    }

    /// Saving and loading gives back every mark exactly, the bad one included: it is ignored for focusing, never
    /// deleted, and still flagged after a restart.
    func testSavedMarksComeBackExactlyIncludingTheIgnoredOne() {
        withDefaults { defaults in
            var lib = ProfileLibrary()
            lib.updateActive(subject: "face") { $0 = Test03.savedMap() }
            ProfileStore.save(lib, defaults: defaults)
            let back = ProfileStore.load(defaults: defaults)
            XCTAssertEqual(back, lib)
            let map = back.active.map(for: "face")
            XCTAssertEqual(map.points.count, 5)
            XCTAssertEqual(map.points.map(\.focus).sorted(), Test03.marks.map { $0.f }.sorted())
            XCTAssertEqual(map.points.compactMap(\.confirmed).sorted(), Test03.marks.map { $0.tape }.sorted())
            let bad = map.inconsistentIDs
            XCTAssertEqual(bad.count, 1)
            XCTAssertEqual(map.points.first(where: { bad.contains($0.id) })?.focus, Test03.badFocus)
            XCTAssertEqual(Test03.values(map.consistent), Test03.values(Test03.curve))
        }
    }

    /// Working out the trusted curve never writes anything back: the stored marks stay as they were.
    func testUsingTheTrustedCurveNeverRewritesTheStoredMarks() {
        withDefaults { defaults in
            var lib = ProfileLibrary()
            lib.updateActive(subject: "face") { $0 = Test03.savedMap() }
            ProfileStore.save(lib, defaults: defaults)
            var loaded = ProfileStore.load(defaults: defaults)
            for _ in 0..<3 { _ = loaded.active.map(for: "face").consistent.focus(forDistance: 1.0) }
            ProfileStore.save(loaded, defaults: defaults)
            loaded = ProfileStore.load(defaults: defaults)
            XCTAssertEqual(loaded.active.map(for: "face").points.count, 5)
            XCTAssertEqual(loaded, lib)
        }
    }
}

// MARK: - Engine, curve and driver together

/// FocusController.ingestEngine without the UI, with the Test 03 settings: Shallow on (settle 0.30, prediction
/// 150 ms, fade on), smoothing 0.30, max speed 2.85/s, dead zone 0.004, closest focus 0.28 m, anchor off, and the
/// trusted Test 03 curve. Keep in step with ingestEngine (as ReplayMirrorTests is).
private struct Test03Pipeline {
    let curve = Test03.curve
    var engine: FocusEngine
    var driver = FocusDriver(start: 0.5)
    var commanded = 0.5, lastSent = -1.0
    var lastT: Double?
    var snap = true                       // AF switched on before the first reading
    let maxSpeed = 2.85, deadZone = 0.004
    let params: EngineParams

    init() {
        var s = ShallowFocusSettings()
        s.enabled = true; s.settle = 0.30; s.predictionMs = 150; s.fadePredictionWhenSlowing = true
        params = FocusController.engineParams(smoothing: 0.30, predictive: true, shallow: s, closest: nil)
        engine = FocusEngine(params: params)
    }

    /// One reading; returns true when a command went to the camera.
    @discardableResult
    mutating func reading(t: Double, raw: Double?, confidence: Double = 0.85, lost: Bool = false) -> Bool {
        if lost { engine.reset() }
        let dt = min(max(t - (lastT ?? t), 0.001), 0.25)
        lastT = t
        let z: Double? = raw.map { 1.0 / max(0.15, $0) }
        engine.params = params
        let slope = engine.ready ? curve.slope(atInverse: engine.x) : 0.5
        guard let out = engine.update(time: t, z: z, confidence: raw == nil ? 0 : confidence, slope: slope) else { return false }
        engine.predictionEnabled = curve.outsideFraction(forInverse: out.smoothed) == 0
        guard let mapTarget = curve.focus(forInverseDistance: out.target) else { return false }
        let range = FocusController.safeFocusRange(marks: curve, anchorOn: false)
        let target = min(max(mapTarget, range.lowerBound), range.upperBound)
        if snap { snap = false; driver.jump(to: target); commanded = driver.command }
        if out.state == .lost { return false }           // a lost subject holds focus
        commanded = driver.step(target: target, dt: dt, maxSpeed: maxSpeed, deadZone: deadZone)
        if abs(commanded - lastSent) >= 0.0015 { lastSent = commanded; return true }
        return false
    }
}

private struct Step { let t: Double; let truth: Double?; let commanded: Double; let sent: Bool; let state: EngineState }

/// Runs a path (time, true distance or nil = no reading) with multiplicative reading noise.
private func simulate(_ path: [(Double, Double?)], seed: UInt64, noise: Double, lostFlag: (Double) -> Bool = { _ in false }) -> [Step] {
    var p = Test03Pipeline()
    var rng = SeededNoise(seed: seed)
    var out: [Step] = []
    for (t, d) in path {
        var raw: Double? = nil
        if let d = d { raw = d * (1 + noise * rng.gauss()) }
        let sent = p.reading(t: t, raw: raw, lost: lostFlag(t))
        out.append(Step(t: t, truth: d, commanded: p.commanded, sent: sent, state: p.engine.state))
    }
    return out
}

/// Readings every 50 ms for `seconds` after `t0` at distance `d` (nil = no reading), times rounded to 0.1 ms.
private func still(_ d: Double?, seconds: Double, from t0: Double = 0) -> [(Double, Double?)] {
    (1...Int((seconds / 0.05).rounded())).map { (((t0 + 0.05 * Double($0)) * 1e4).rounded() / 1e4, d) }
}

/// Walking from `from` metres by `step` metres per reading, `count` readings after `t0`.
private func walk(from: Double, step: Double, count: Int, after t0: Double) -> [(Double, Double?)] {
    (1...count).map { i -> (Double, Double?) in (t0 + 0.05 * Double(i), from + step * Double(i)) }
}

private func reversals(_ steps: [Step]) -> Int {
    let moves = zip(steps, steps.dropFirst()).map { $1.commanded - $0.commanded }.filter { abs($0) > 1e-9 }
    return zip(moves, moves.dropFirst()).filter { $0 * $1 < 0 }.count
}

final class FocusPipelineRegressionTests: XCTestCase {
    /// A still subject with face-level reading noise (2 %, about twice what Test 03 showed) keeps the lens still:
    /// at most a few small corrections in 10 s, always well inside the depth of field.
    func testStillSubjectDoesNotHunt() {
        for (d, seed, maxSends) in [(1.2, UInt64(1), 4), (2.8, UInt64(2), 1)] {
            let steps = simulate(still(d, seconds: 12), seed: seed, noise: 0.02).filter { $0.t > 2 }
            let sends = steps.filter(\.sent).count
            XCTAssertLessThanOrEqual(sends, maxSends, "\(d) m: \(sends) commands")
            XCTAssertLessThanOrEqual(reversals(steps), 4, "\(d) m")
            let worst = steps.map { Test03.dofError(focus: $0.commanded, distance: d) }.max()!
            XCTAssertLessThan(worst, 0.5, "\(d) m: \(worst) half depths of field")
        }
    }

    /// With twice that noise (4 %: a small face, or body readings) the command makes small corrections at 1.2 m,
    /// but never leaves the middle of the depth of field. Watch item: if footage of a still subject close up ever
    /// shows focus breathing, the dead zone needs scaling to the depth of field at the near end.
    func testNoisierStillSubjectStaysInsideTheDepthOfField() {
        for (d, seed) in [(1.2, UInt64(4)), (1.6, UInt64(3))] {
            let steps = simulate(still(d, seconds: 12), seed: seed, noise: 0.04).filter { $0.t > 2 }
            let worst = steps.map { Test03.dofError(focus: $0.commanded, distance: d) }.max()!
            XCTAssertLessThan(worst, 0.5, "\(d) m: \(worst) half depths of field")
            let travel = zip(steps, steps.dropFirst()).map { abs($1.commanded - $0.commanded) }.reduce(0, +)
            XCTAssertLessThan(travel, 0.2, "\(d) m")
        }
    }

    /// Readings stop while the subject approaches: the engine coasts briefly in the direction it was moving, then
    /// reports lost and the lens holds exactly where it is, with no commands, until the subject is found again.
    func testLostSubjectHoldsFocusUntilFoundAgain() {
        var path = still(1.6, seconds: 3)
        path += walk(from: 1.6, step: -0.025, count: 16, after: 3)          // to 1.2 m at 0.5 m/s
        let gapStart = path.last!.0
        path += still(nil, seconds: 3, from: gapStart)
        let gapEnd = path.last!.0
        path += still(2.0, seconds: 3, from: gapEnd)
        let steps = simulate(path, seed: 7, noise: 0.02)

        let atGap = steps.last(where: { $0.t <= gapStart })!.commanded
        let gap = steps.filter { $0.t > gapStart && $0.t <= gapEnd }
        guard let lostAt = gap.first(where: { $0.state == .lost })?.t else { return XCTFail("never reported lost") }
        XCTAssertLessThan(lostAt - gapStart, 2.0)
        for s in gap {
            XCTAssertLessThanOrEqual(s.commanded, atGap + 1e-9, "coasting must not turn towards far")
            XCTAssertGreaterThan(s.commanded, atGap - 0.03, "coasting must stay small")
        }
        let afterLost = gap.filter { $0.t >= lostAt }
        XCTAssertFalse(afterLost.contains { $0.sent })
        XCTAssertEqual(afterLost.map(\.commanded).max()!, afterLost.map(\.commanded).min()!, accuracy: 1e-12)
        // Found again at 2.0 m: in focus within a second.
        let back = steps.filter { $0.t > gapEnd }
        guard let inFocus = back.first(where: { Test03.dofError(focus: $0.commanded, distance: 2.0) <= 0.5 })?.t else {
            return XCTFail("never refocused")
        }
        XCTAssertLessThan(inFocus - gapEnd, 1.0)
    }

    /// The tracker's own "lost" flag (no subject at all) resets the engine: nothing is sent and the lens holds.
    func testTrackerLostFlagHoldsFocus() {
        var path = still(1.5, seconds: 3)
        path += still(nil, seconds: 3, from: 3)
        let steps = simulate(path, seed: 11, noise: 0.02, lostFlag: { $0 > 3 })
        let held = steps.filter { $0.t > 3 }
        let before = steps.last(where: { $0.t <= 3 })!.commanded
        XCTAssertFalse(held.contains { $0.sent })
        for s in held { XCTAssertEqual(s.commanded, before, accuracy: 1e-12) }
    }

    /// Walking in from 2.0 m to 1.3 m at 0.7 m/s and stopping: the lens never steps the wrong way during the walk;
    /// at the stop the prediction carries it at most about one half depth of field too near, and it is back within
    /// half of that inside 2 s, then stays put. (Simulation: 0.8-1.0 half-DOF overshoot, settled in 1.25-1.45 s.)
    func testFocusSettlesAfterAWalkWithoutGoingTheWrongWay() {
        var path = still(2.0, seconds: 3)
        path += walk(from: 2.0, step: -0.035, count: 20, after: 3)          // to 1.3 m at 0.7 m/s
        let stop = path.last!.0
        path += still(1.3, seconds: 4, from: stop)
        for (noise, seed) in [(0.0, UInt64(8)), (0.02, UInt64(9))] {
            let steps = simulate(path, seed: seed, noise: noise)
            let walk = steps.filter { $0.t > 3 && $0.t <= stop }
            let wrongWay = zip(walk, walk.dropFirst()).filter { $1.commanded > $0.commanded + 1e-9 }.count
            XCTAssertEqual(wrongWay, 0, "noise \(noise)")
            let after = steps.filter { $0.t > stop }
            let ideal = Test03.curve.focus(forDistance: 1.3)!
            let overshoot = after.filter { $0.commanded < ideal }
                .map { Test03.dofError(focus: $0.commanded, distance: 1.3) }.max() ?? 0
            XCTAssertLessThan(overshoot, 1.25, "noise \(noise)")
            let settledIndex = after.firstIndex(where: { s in
                after.drop(while: { $0.t < s.t }).allSatisfy { Test03.dofError(focus: $0.commanded, distance: 1.3) <= 0.5 }
            })
            let settled = settledIndex.map { after[$0].t - stop }
            XCTAssertNotNil(settled)
            XCTAssertLessThan(settled ?? .infinity, 2.0, "noise \(noise)")
            XCTAssertLessThanOrEqual(after.filter { $0.t > stop + 1.5 && $0.sent }.count, 5, "noise \(noise)")
        }
    }
}

// MARK: - Modes

final class ModeRegressionTests: XCTestCase {
    /// The consistency filter applies to every mode's own marks: good marks are all kept in Face, Body and Object,
    /// and a bad mark in one mode leaves the other modes' curves exactly as they were.
    func testTrustedCurveKeepsGoodMarksInEveryModeAndABadMarkStaysInItsMode() {
        var p = FocusProfile(name: "test")
        let good: [String: [(Double, Double)]] = [
            "face": [(0.9, 0.73), (1.2, 0.82), (2.3, 0.91)],
            "body": [(1.0, 0.76), (1.8, 0.88), (3.0, 0.93)],
            "object": [(0.6, 0.55), (1.0, 0.76), (1.5, 0.86)]]
        for (mode, marks) in good {
            p.update(subject: mode) { m in for (d, f) in marks { m.add(distance: d, focus: f) } }
        }
        for mode in ["face", "body", "object"] {
            XCTAssertEqual(p.map(for: mode).consistent, p.map(for: mode), mode)
        }
        let faceBefore = p.map(for: "face"), bodyBefore = p.map(for: "body")
        p.update(subject: "object") { $0.add(distance: 0.45, focus: 0.99) }   // saved at the far end by mistake
        XCTAssertEqual(p.map(for: "object").points.count, 4)
        XCTAssertEqual(p.map(for: "object").consistent.points.count, 3)
        XCTAssertEqual(p.map(for: "face"), faceBefore)
        XCTAssertEqual(p.map(for: "body"), bodyBefore)
        XCTAssertEqual(p.calibratedModes, ["face", "body", "object"])
    }
}

// MARK: - Marks at tape distances, and measuring a face (field, 2 Dec: calibrated on a face on a laptop screen)

final class TapeDistanceTests: XCTestCase {
    /// The 2 Dec 08:39 marks: the screen face read 0.741 m at the 0.70 m tape, 1.158 m at 1.20 m, and so on.
    private func screenFaceMarks() -> FocusMap {
        var m = FocusMap()
        for (d, f, tape) in [(0.741, 0.7704, 0.70), (0.899, 0.8253, 0.90), (1.158, 0.8628, 1.20), (1.471, 0.8842, 1.50), (2.070, 0.9110, 2.10)] {
            m.add(distance: d, focus: f, confirmed: tape)
        }
        return m
    }

    func testMarksMoveToTheirTapeDistancesWithTheSameFocus() {
        let saved = screenFaceMarks()
        guard let tape = saved.atTapeDistances else { return XCTFail("every mark has a tape distance") }
        XCTAssertEqual(tape.points.map { $0.distance }, [2.10, 1.50, 1.20, 0.90, 0.70])
        XCTAssertEqual(tape.points.map { $0.focus }, [0.9110, 0.8842, 0.8628, 0.8253, 0.7704])
        XCTAssertEqual(tape.focus(forDistance: 1.20)!, 0.8628, accuracy: 1e-9)
        XCTAssertEqual(saved.points.count, 5)
        XCTAssertEqual(saved.focus(forDistance: 1.158)!, 0.8628, accuracy: 1e-9)   // the saved marks are untouched
    }

    func testOneMarkWithoutATapeDistanceKeepsThePhoneReadings() {
        var m = screenFaceMarks()
        m.add(distance: 3.0, focus: 0.93)
        XCTAssertNil(m.atTapeDistances)
        XCTAssertNil(FocusMap().atTapeDistances)
    }

    func testMeasuringAFaceSetsTheWidthThatReadsTheTapeDistance() {
        let w = FocusController.measuredWidth
        // Width 15.5 cm, offset 0.20 m: a child at 1.20 m on the tape reads 1.40 m (smaller face, looks further).
        // phone distances 1.00 true vs 1.20 read: width x 1.00/1.20.
        XCTAssertEqual(w(15.5, 1.20, 1.40, 0.20)!, 15.5 / 1.2, accuracy: 1e-9)
        XCTAssertEqual(w(15.5, 1.20, 1.20, 0.20)!, 15.5, accuracy: 1e-12)          // already right: unchanged
        XCTAssertNil(w(15.5, 1.20, 3.00, 0.20))                                     // not the same face / wrong tape
        XCTAssertNil(w(15.5, 0.30, 0.35, 0.20))                                     // too close to judge
        XCTAssertNil(w(0, 1.20, 1.30, 0.20))
    }
}

final class FaceScanTests: XCTestCase {
    /// Scanned people survive a restart exactly, names and widths included.
    func testScannedPeopleSaveAndLoad() throws {
        let people = [FocusController.ScannedPerson(name: "Mia", widthCm: 12.4),
                      FocusController.ScannedPerson(name: "Dad", widthCm: 15.8)]
        let back = try JSONDecoder().decode([FocusController.ScannedPerson].self, from: JSONEncoder().encode(people))
        XCTAssertEqual(back, people)
    }

    /// Selfie scan: the width comes out of the same rule the tracking uses (distance = focal x width / box), so
    /// a face the selfie measured reads back at exactly the depth camera's distance.
    func testSelfieWidthIsTheInverseOfTheTrackingRule() {
        let w = DepthTracker.widthFromSelfie(boxWidthPx: 900, focalPx: 1500, distanceM: 0.25)!
        XCTAssertEqual(w, 0.15, accuracy: 1e-12)
        XCTAssertEqual(1500 * w / 900, 0.25, accuracy: 1e-12)
        XCTAssertNil(DepthTracker.widthFromSelfie(boxWidthPx: 900, focalPx: 1500, distanceM: 2.0))   // not a selfie
        XCTAssertNil(DepthTracker.widthFromSelfie(boxWidthPx: 10, focalPx: 1500, distanceM: 0.4))
    }

    /// The selfie result is the median of the steady readings, and says how much they scattered.
    func testSelfieResultTakesTheMedianAndMeasuresTheSpread() {
        XCTAssertNil(FocusController.selfieResult([13, 13, 13]))                  // too few readings
        let steady = FocusController.selfieResult([12.9, 13.0, 13.1, 13.0, 12.95, 13.05, 13.0, 13.02, 12.98, 13.0])!
        XCTAssertEqual(steady.width, 13.0, accuracy: 1e-9)
        XCTAssertLessThan(steady.spread, 0.04)
        let shaky = FocusController.selfieResult([11, 15, 12, 14, 13, 11.5, 14.5, 12.5])!
        XCTAssertGreaterThan(shaky.spread, 0.04)
    }

    /// A small child's face fits the width range now (it used to stop at 12 cm).
    func testFaceWidthRangeFitsSmallChildrenAndAdults() {
        XCTAssertTrue(Subject.face.widthRange.contains(10.5))
        XCTAssertTrue(Subject.face.widthRange.contains(16.5))
    }
}

final class RecognitionTests: XCTestCase {
    private func print(of color: UIColor, stripe: UIColor) -> VNFeaturePrintObservation? {
        let size = CGSize(width: 96, height: 96)
        let image = UIGraphicsImageRenderer(size: size).image { ctx in
            color.setFill(); ctx.fill(CGRect(origin: .zero, size: size))
            stripe.setFill(); ctx.fill(CGRect(x: 30, y: 0, width: 20, height: 96))
        }
        let req = VNGenerateImageFeaturePrintRequest()
        try? VNImageRequestHandler(cgImage: image.cgImage!, options: [:]).perform([req])
        return req.results?.first as? VNFeaturePrintObservation
    }

    /// The closest known person wins, and a saved print comes back from storage unchanged.
    func testClosestKnownPersonAndPrintsSurviveSaving() throws {
        guard let a = print(of: .white, stripe: .black), let b = print(of: .blue, stripe: .yellow) else {
            throw XCTSkip("Vision feature prints not available here")
        }
        let people = [DepthTracker.KnownFace(id: UUID(), name: "A", prints: [a]),
                      DepthTracker.KnownFace(id: UUID(), name: "B", prints: [b])]
        let m = try XCTUnwrap(DepthTracker.closest(a, among: people))
        XCTAssertEqual(m.person.name, "A")
        XCTAssertEqual(m.dist, 0, accuracy: 1e-4)
        XCTAssertGreaterThan(m.next ?? 0, m.dist)
        let back = try XCTUnwrap(FocusController.unarchive(try XCTUnwrap(FocusController.archive(a))))
        XCTAssertEqual(try XCTUnwrap(DepthTracker.closest(back, among: people)).person.name, "A")
        XCTAssertNil(DepthTracker.closest(a, among: []))
    }
}
