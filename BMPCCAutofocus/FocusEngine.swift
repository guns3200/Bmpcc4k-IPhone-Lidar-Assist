import Foundation

// The focus engine: cheap, allocation-free maths that turns timestamped distance readings into a
// calm, conservatively predicted focus target. Expensive detection (Vision) lives in DepthTracker
// and only supplies readings; everything here runs in microseconds and can run on every reading.
//
// This file is a line-for-line port of the Python reference model that was stress-tested in
// simulation (see CONTINUATION.md). The simulation is NOT proof of real-world performance.

@inline(__always) private func clamped(_ v: Double, _ lo: Double, _ hi: Double) -> Double {
    v < lo ? lo : (v > hi ? hi : v)
}

// MARK: - Parameters

/// Tuned in simulation across 13 scenarios x 9 mismatch cases. `tau` is the user's saved
/// "smoothing" setting and is never replaced by a source default.
struct EngineParams: Equatable {
    var tau: Double = 0.25            // base smoothing time constant, seconds (user setting)
    var stillTau: Double = 0.50       // smoothing time constant when the subject is still
    var v0: Double = 0.025            // focus units per second that count as "moving"
    var lead: Double = 0.10           // seconds of anticipation. 0 turns prediction off.
    var leadCap: Double = 0.15        // prediction never moves the target by more than this fraction
    var gateRel: Double = 0.35        // readings further than this fraction from the prediction are outliers
    var reacquire: Int = 3            // this many outliers in a row means the subject really jumped
    var coastTau: Double = 0.5        // velocity decay while there are no readings, seconds
    var stale: Double = 0.25          // prediction fades out as the last reading ages past 0.1 s + this
    var lostAfter: Double = 1.5       // seconds without readings before the subject counts as lost
    var minConfidence: Double = 0.30  // readings below this confidence are ignored
    /// Shallow Focus Mode only: prediction shrinks as the subject slows (lead x (1 - stillness)), so a
    /// sudden stop does not carry focus past the subject. Off in standard mode, which is unchanged.
    var fadeLeadWithMotion: Bool = false
    /// Optional nearest distance the prediction may aim at, in diopters (the lens's closest focus).
    var maxTargetInverse: Double? = nil
}

// MARK: - Engine

enum EngineState: String { case idle, tracking, coasting, lost }

/// What the subject's distance is doing. Indicative only (it is derived from a noisy estimate).
enum MotionTrend: String {
    case unknown, still, approaching, retreating, accelerating, decelerating, reversing

    var label: String {
        switch self {
        case .unknown: return "—"
        case .still: return "still"
        case .approaching: return "approaching"
        case .retreating: return "retreating"
        case .accelerating: return "speeding up"
        case .decelerating: return "slowing"
        case .reversing: return "changing direction"
        }
    }
}

struct EngineOutput {
    var smoothed: Double      // filtered subject position, in diopters (1/metres)
    var target: Double        // smoothed + conservative prediction, in diopters
    var confidence: Double    // 0...1
    var state: EngineState
}

/// Alpha-beta tracker in diopters (x = 1/distance), with real timestamps, an outlier gate,
/// confidence weighting, adaptive smoothing and confidence-gated prediction.
///
/// Why diopters: a subject moving at constant speed changes focus very non-linearly in metres but
/// close to linearly in 1/metres, so a constant-velocity model fits better.
struct FocusEngine {
    var params: EngineParams
    /// Master switch for prediction (turned off when the subject is outside the calibrated range).
    var predictionEnabled = true

    private(set) var ready = false
    private(set) var x = 0.0              // position, diopters
    private(set) var v = 0.0              // velocity, diopters per second
    private(set) var confidence = 0.0
    private(set) var state: EngineState = .idle
    private(set) var lastTau = 0.0        // instrumentation: tau actually used on the last reading
    private(set) var lastStillness = 0.0  // instrumentation: 1 = still, 0 = moving
    private(set) var trend: MotionTrend = .unknown

    private var t = 0.0
    private var lastObservation = 0.0
    private var outliers = 0
    private var vSlow = 0.0               // slow average of v, for acceleration/reversal cues

    init(params: EngineParams) { self.params = params }

    mutating func reset() {
        ready = false; x = 0; v = 0; confidence = 0; state = .idle; outliers = 0
        vSlow = 0; trend = .unknown; lastTau = 0; lastStillness = 0
    }

    /// Feed one timestamped reading (or `nil` when the detector found nothing).
    ///
    /// - Parameters:
    ///   - time: seconds, from a monotonic clock (ARFrame.timestamp). Irregular spacing is fine.
    ///   - z: distance reading in diopters (1/metres).
    ///   - confidence: 0...1 from the tracker.
    ///   - slope: |d focus / d diopter| around the current position, from the focus map.
    ///   - egoRate: optional diopters/s caused by the phone's OWN forward motion (ARKit). 0 when unused.
    @discardableResult
    mutating func update(time: Double, z: Double?, confidence conf: Double, slope: Double,
                         egoRate: Double = 0) -> EngineOutput? {
        let p = params
        let zValid: Double? = (z != nil && z!.isFinite && z! > 0) ? z : nil
        if !ready {
            guard let z0 = zValid else { return output(time) }
            x = z0; v = 0; t = time; lastObservation = time
            confidence = clamped(conf, 0, 1); ready = true; state = .tracking
            return output(time)
        }

        // Real elapsed time, bounded so a long gap or a duplicate timestamp cannot blow up the maths.
        let dt = clamped(time - t, 1e-3, 0.5)
        t = time
        let xp = x + (v + egoRate) * dt
        let usable = zValid != nil && conf >= p.minConfidence

        guard usable, let zz = zValid else {
            // No usable reading: coast, let the velocity die away and lose confidence.
            v *= exp(-dt / p.coastTau)
            x = max(xp, 0.02)
            confidence = max(0, confidence - dt / p.lostAfter)
            state = (time - lastObservation > p.lostAfter) ? .lost : .coasting
            trend = state == .lost ? .unknown : trend
            return output(time)
        }

        let r = zz - xp
        let gap = time - lastObservation
        let gate = p.gateRel * max(xp, 0.05) * (1.0 + 1.5 * min(gap, 1.0))
        if abs(r) > gate {
            outliers += 1
            if outliers >= p.reacquire {          // the subject really did jump: re-acquire
                x = zz; v = 0; outliers = 0
                confidence = clamped(conf, 0, 1) * 0.6
                lastObservation = time
                state = .tracking
            } else {                              // one-off spike: ignore it
                x = max(xp, 0.02)
                confidence *= 0.9
                state = .coasting
            }
            return output(time)
        }
        outliers = 0

        // Adaptive smoothing: calmer when the subject is still, quicker when it moves.
        let motion = abs(v) * slope
        let stillness = 1.0 / (1.0 + (motion / max(p.v0, 1e-6)) * (motion / max(p.v0, 1e-6)))
        let tauEff = p.tau + max(p.stillTau - p.tau, 0) * stillness
        let w = 0.35 + 0.65 * clamped(conf, 0, 1)
        let a = (1.0 - exp(-dt / max(tauEff, 1e-3))) * w
        let b = a * a / (2.0 - a)
        x = max(xp + a * r, 0.02)
        v = clamped(v + b * r / dt, -2.0 * x - 0.5, 2.0 * x + 0.5)
        confidence = 0.8 * confidence + 0.2 * clamped(conf, 0, 1)
        lastObservation = time
        state = .tracking
        lastTau = tauEff
        lastStillness = stillness
        updateTrend(dt: dt)
        return output(time)
    }

    /// The current estimate at `time`, without feeding a reading (cheap; used between readings).
    func output(_ time: Double) -> EngineOutput? {
        guard ready else { return nil }
        let p = params
        let age = time - lastObservation
        let fresh = clamped(1.0 - (age - 0.1) / max(p.stale, 1e-3), 0, 1)
        var cf = clamped((confidence - 0.35) / 0.35, 0, 1)
        if outliers > 0 || state == .lost || !predictionEnabled { cf = 0 }
        var lead = p.lead * fresh * cf
        if p.fadeLeadWithMotion { lead *= (1.0 - lastStillness) }
        let dx = clamped(v * lead, -p.leadCap * x, p.leadCap * x)
        var target = max(x + dx, 0.02)
        if let limit = p.maxTargetInverse, limit > 0 { target = min(target, max(limit, x)) }   // never predict past the lens's limit
        return EngineOutput(smoothed: x, target: target, confidence: confidence, state: state)
    }

    // MARK: Motion classification (display and diagnostics only; does not drive focus directly)

    private mutating func updateTrend(dt: Double) {
        let d = 1.0 / max(x, 0.02)
        let vm = -v / (x * x)                               // metres per second, + = moving away
        vSlow += (1.0 - exp(-dt / 0.6)) * (v - vSlow)
        let vsm = -vSlow / (x * x)
        let thr = max(0.07, 0.04 * d)
        let speed = abs(vm), slow = abs(vsm)
        if speed < thr && slow < thr { trend = .still; return }
        if vm * vsm < 0 && speed > thr && slow > thr { trend = .reversing; return }
        if speed > slow * 1.5 + thr * 0.5 { trend = .accelerating; return }
        if slow > thr * 1.5 && speed < slow * 0.6 { trend = .decelerating; return }
        trend = vm < 0 ? .approaching : .retreating
    }

    /// Estimated speed along the lens axis, metres per second. Positive = moving away.
    var radialSpeed: Double { -v / (x * x) }
}

// MARK: - Output stage

/// Turns a target focus value into a safe command. Never moves faster than `maxSpeed` per second,
/// never leaves 0...1, ignores NaN, and has a dead zone with hysteresis so a still subject does not
/// make the lens hunt.
struct FocusDriver {
    private(set) var command: Double
    private var moving = false
    private var velocity = 0.0

    init(start: Double) { command = clamped(start.isFinite ? start : 0.5, 0, 1) }

    mutating func jump(to value: Double) {
        command = clamped(value.isFinite ? value : command, 0, 1)
        moving = false; velocity = 0
    }

    @discardableResult
    mutating func step(target: Double, dt: Double, maxSpeed: Double, deadZone: Double) -> Double {
        guard target.isFinite, dt > 0, maxSpeed > 0 else { return command }
        let e = target - command
        if moving || abs(e) > deadZone {
            moving = abs(e) > deadZone * 0.4 || abs(velocity) > 0.05 * maxSpeed
            let step = maxSpeed * dt
            let d = clamped(e, -step, step)
            command = clamped(command + d, 0, 1)
            velocity = d / dt
            if abs(e) < deadZone * 0.4 && abs(velocity) < 0.05 * maxSpeed {
                velocity = 0; moving = false
            }
        } else {
            velocity = 0
        }
        return command
    }
}

// MARK: - Stability gate for calibration

/// Watches the raw readings for about a second and a half and says whether they are steady enough
/// to record a calibration mark. Designed against simulated noise (see CONTINUATION.md):
/// - it judges how precisely the window pins down the distance (standard error of the median), not
///   the scatter of single frames, which would refuse a perfectly still subject;
/// - it fits a robust straight line (Theil-Sen) so a subject that is still walking is caught even
///   when the readings are noisy, and the scatter is measured AFTER removing that trend;
/// - the distance it returns is the fitted value at the newest reading, which is more accurate than
///   whichever single frame the button happened to land on.
/// The thresholds are assumptions about real noise. If a physically still subject is refused too
/// often on the rig, relax `maxStandardError` first.
struct StabilityMonitor {
    enum Verdict: Equatable {
        case noSubject          // nothing tracked recently
        case collecting         // not enough readings yet
        case unstable           // readings are too scattered to pin the distance down
        case drifting           // the subject (or phone) is still moving
        case lowConfidence      // tracking is not sure of itself
        case ok
    }

    struct Reading: Equatable {
        var verdict: Verdict = .noSubject
        var distance: Double? = nil      // metres, fitted at the newest reading
        var confidence: Double = 0
        var spread: Double = 0           // relative scatter after removing any trend
        var isGood: Bool { verdict == .ok }

        var advice: String {
            switch verdict {
            case .ok: return "Steady"
            case .noSubject: return "No subject found"
            case .collecting: return "Hold still, measuring…"
            case .unstable: return "Readings are jumpy. Hold still and keep the subject fully in view."
            case .drifting: return "Still moving. Hold position until the reading settles."
            case .lowConfidence: return "Tracking is unsure. Face the camera, add light, keep all of it in view."
            }
        }
    }

    static let window = 1.5
    static let minSamples = 10
    static let maxAge = 0.4
    static let maxScatter = 0.15
    static let maxStandardError = 0.03
    static let driftFloor = 0.025
    static let driftSigmas = 3.0
    static let minConfidence = 0.55

    private struct Sample { var t = 0.0; var x = 0.0; var c = 0.0 }
    private var ring = [Sample](repeating: Sample(), count: 48)
    private var count = 0, head = 0

    mutating func reset() { count = 0; head = 0 }

    mutating func add(time: Double, inverse x: Double, confidence c: Double) {
        guard x.isFinite, x > 0, time.isFinite else { return }
        ring[head] = Sample(t: time, x: x, c: c)
        head = (head + 1) % ring.count
        count = min(count + 1, ring.count)
    }

    func assess(now: Double) -> Reading {
        var ts: [Double] = [], xs: [Double] = [], cs: [Double] = []
        for i in 0..<count {
            let s = ring[(head - 1 - i + ring.count * 2) % ring.count]    // newest first
            guard now - s.t <= Self.window else { break }
            ts.append(s.t); xs.append(s.x); cs.append(s.c)
        }
        guard let newest = ts.first, now - newest <= Self.maxAge else { return Reading(verdict: .noSubject) }
        let n = xs.count
        let conf = Self.median(cs)
        guard n >= Self.minSamples else { return Reading(verdict: .collecting, confidence: conf) }

        let med = Self.median(xs)
        // Theil-Sen: the median of all pairwise slopes shrugs off the occasional wild reading.
        var slopes: [Double] = []
        slopes.reserveCapacity(n * (n - 1) / 2)
        for i in 0..<n { for j in (i + 1)..<n where ts[j] != ts[i] { slopes.append((xs[j] - xs[i]) / (ts[j] - ts[i])) } }
        let slope = Self.median(slopes)
        let intercept = Self.median((0..<n).map { xs[$0] - slope * ts[$0] })
        // Spread of the residuals as the interquartile range / 1.349 (same as the standard deviation for normal
        // noise). The earlier median-absolute-deviation collapsed to 0 when readings flip between two values
        // and half of them sit exactly on the median (unit test caught it, 30 Nov 2026), calling them steady.
        let residuals = (0..<n).map { xs[$0] - (intercept + slope * ts[$0]) }
        let scatter = (Self.quantile(residuals, 0.75) - Self.quantile(residuals, 0.25)) / 1.349 / med

        let meanT = ts.reduce(0, +) / Double(n)
        let sxx = ts.reduce(0) { $0 + ($1 - meanT) * ($1 - meanT) }
        let span = (ts.max() ?? 0) - (ts.min() ?? 0)
        let standardError = 1.2533 * scatter / Double(n).squareRoot()
        let driftSE = sxx > 0 ? 1.2 * scatter / sxx.squareRoot() * span : 0
        let drift = abs(slope) * span / med

        let fitted = intercept + slope * newest
        let dist = 1.0 / max(fitted > 0 ? fitted : med, 1e-3)
        var r = Reading(verdict: .ok, distance: dist, confidence: conf, spread: scatter)
        if scatter > Self.maxScatter || standardError > Self.maxStandardError { r.verdict = .unstable }
        else if drift > max(Self.driftFloor, Self.driftSigmas * driftSE) { r.verdict = .drifting }
        else if conf < Self.minConfidence { r.verdict = .lowConfidence }
        return r
    }

    /// Quantile with linear interpolation between neighbours (q in 0...1).
    static func quantile(_ v: [Double], _ q: Double) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        let pos = min(max(q, 0), 1) * Double(s.count - 1)
        let i = Int(pos.rounded(.down)), f = pos - Double(i)
        return i + 1 < s.count ? s[i] + (s[i + 1] - s[i]) * f : s[i]
    }

    static func median(_ v: [Double]) -> Double {
        guard !v.isEmpty else { return 0 }
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : 0.5 * (s[s.count / 2 - 1] + s[s.count / 2])
    }
}

// MARK: - Presentation

/// Distances here are ESTIMATES from the picture, so they are shown rounded, with a reliability word.
enum EstimateFormat {
    /// Rounds to a step that grows with distance, so the display never claims centimetre precision.
    static func rounded(_ d: Double) -> Double {
        let step: Double
        switch d {
        case ..<1.0: step = 0.05
        case ..<3.0: step = 0.1
        case ..<6.0: step = 0.25
        default: step = 0.5
        }
        return (d / step).rounded() * step
    }

    static func text(_ d: Double) -> String { "≈ " + String(format: "%g", rounded(d)) + " m" }

    static func reliability(_ confidence: Double) -> String {
        confidence >= 0.7 ? "good" : (confidence >= 0.45 ? "fair" : "low")
    }
}
