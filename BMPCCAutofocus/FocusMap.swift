import Foundation

/// One calibration mark: "at this distance, this lens focus value is sharp".
struct FocusPoint: Codable, Equatable, Identifiable {
    var id = UUID()
    var distance: Double   // metres, as the phone READ it when the mark was made
    var focus: Double      // 0...1 as used by the camera's Lens/Focus parameter
    /// Added in v2 (optional so older saved marks still decode unchanged).
    var confirmed: Double? = nil    // the distance the user said the subject was at (tape measure)
    var quality: Double? = nil      // tracking confidence 0...1 when the mark was taken
    /// Added in v3: the focus distance the LENS itself reported (camera metadata 12.12) when the mark was
    /// made, in metres (1000 = infinity). nil if the lens reported nothing. Recorded for diagnosing and,
    /// later, automatically re-syncing lenses whose adapter loses its place. Never used for focusing yet.
    var lensReported: Double? = nil
    var inverse: Double { 1.0 / distance }
}

/// Maps subject distance to the camera's normalised focus value for the mounted lens.
/// Interpolates in inverse distance (diopters), which is close to linear for most lenses'
/// focus travel. Outside the calibrated range it extrapolates and clamps to 0...1.
struct FocusMap: Codable, Equatable {
    private(set) var points: [FocusPoint] = []   // sorted far -> near (ascending inverse distance)

    var isUsable: Bool { points.count >= 2 }

    /// How far beyond the end marks (as a fraction of distance) the curve may extrapolate before it
    /// holds the end value. Chosen from the map study in the simulation (25 %).
    static let extrapolationMargin = 0.25

    /// Adds a mark. A mark within 3 % of an existing distance REPLACES that one (this is how a point
    /// is retried); every other mark is left alone.
    mutating func add(distance: Double, focus: Double, confirmed: Double? = nil, quality: Double? = nil,
                      lensReported: Double? = nil) {
        guard distance > 0.05, distance.isFinite, focus.isFinite else { return }
        points.removeAll { abs($0.distance - distance) / distance < 0.03 }
        let lens = lensReported.flatMap { $0 > 0 ? min($0, 1000) : nil }
        points.append(FocusPoint(distance: distance, focus: min(max(focus, 0), 1),
                                 confirmed: confirmed, quality: quality, lensReported: lens))
        points.sort { $0.inverse < $1.inverse }
    }

    // MARK: Marks that cannot be right
    //
    // Focus runs 0 = near to 1 = far, so a nearer subject never needs a further focus. A mark that breaks this
    // against most of the other marks was recorded wrong. Field, Test 03 (1 Dec): the 0.70 m mark was saved at
    // focus 1.000 (the far end) while the lens itself reported a near distance; the 0.90 m mark is at 0.734.
    // Autofocus followed it and would have sent the lens towards infinity for anyone nearer than 0.9 m.
    // A warning existed (`problems()`), but only in Calibrate, and the mark was still used.
    static let orderDistanceTolerance = 0.03   // marks this close in distance are a retry, not a contradiction
    static let orderFocusTolerance = 0.01      // smaller focus differences are within measuring noise

    /// True when marks `a` and `b` cannot both be right. Pure.
    static func contradict(_ a: FocusPoint, _ b: FocusPoint) -> Bool {
        let near = a.distance < b.distance ? a : b
        let far = a.distance < b.distance ? b : a
        guard near.distance < far.distance * (1 - orderDistanceTolerance) else { return false }
        return near.focus > far.focus + orderFocusTolerance
    }

    /// Marks that contradict more than half of the other marks (with two marks that contradict, both).
    var inconsistentIDs: Set<UUID> {
        let n = points.count
        guard n >= 2 else { return [] }
        var out = Set<UUID>()
        for p in points {
            let clashes = points.filter { $0.id != p.id && Self.contradict(p, $0) }.count
            if Double(clashes) > Double(n - 1) / 2 { out.insert(p.id) }
        }
        return out
    }

    /// The marks autofocus can trust: all of them, minus the inconsistent ones. Computed, never saved: the
    /// stored marks stay exactly as they are until the user redoes or deletes them.
    var consistent: FocusMap {
        let bad = inconsistentIDs
        guard !bad.isEmpty else { return self }
        var copy = self
        copy.points.removeAll { bad.contains($0.id) }
        return copy
    }

    /// Existing marks that a new mark (`distance`, `focus`) would contradict. A mark within 3 % of the new
    /// distance is not counted: the new one replaces it.
    func contradictions(distance: Double, focus: Double) -> [FocusPoint] {
        guard distance > 0, distance.isFinite, focus.isFinite else { return [] }
        let probe = FocusPoint(distance: distance, focus: focus)
        return points.filter { abs($0.distance - distance) / distance >= Self.orderDistanceTolerance
                               && Self.contradict(probe, $0) }
    }

    mutating func remove(id: UUID) { points.removeAll { $0.id == id } }
    mutating func removeAll() { points.removeAll() }

    /// Moves every mark's recorded distance by `metres`. Used when the phone-to-sensor offset changes:
    /// a mark stores (phone reading + offset), so shifting it by the same change keeps focus exactly the
    /// same for the same phone reading. Tape-measure (`confirmed`) distances are true distances and stay.
    /// A shift that would put a mark at or under 5 cm is not applied to that mark.
    mutating func shiftDistances(by metres: Double) {
        guard metres != 0, metres.isFinite else { return }
        for i in points.indices where points[i].distance + metres > 0.05 {
            points[i].distance += metres
        }
        points.sort { $0.inverse < $1.inverse }
    }

    /// Moves every mark's focus value by `delta` (clamped to 0...1). Used by Re-sync when the lens or
    /// adapter has lost its place: the curve keeps its shape and slides along the focus scale.
    /// Distances are untouched.
    mutating func shiftFocus(by delta: Double) {
        guard delta != 0, delta.isFinite else { return }
        for i in points.indices { points[i].focus = min(max(points[i].focus + delta, 0), 1) }
    }

    /// Re-expresses every mark after the assumed subject width changed by `factor` (new / old). A reading is
    /// proportional to the assumed width, so (distance - offset) scales by the same factor and the focus for
    /// the same subject stays exactly the same. Tape (`confirmed`) distances are true distances and stay.
    /// The same marks placed at their TAPE distances instead of the phone's reading at the time. Field, 2 Dec: the
    /// marks were made on a face on a laptop screen, whose size is not a real face's, so the readings were off by up
    /// to 12 % and every child was then focused against that wrong scale. At the tape distance a mark is true
    /// whoever stood in for it. Nil unless every mark has a tape distance (mixing the two would bend the curve).
    /// Computed, never saved.
    var atTapeDistances: FocusMap? {
        guard !points.isEmpty, points.allSatisfy({ ($0.confirmed ?? 0) > 0.1 }) else { return nil }
        var m = self
        for i in m.points.indices { m.points[i].distance = m.points[i].confirmed ?? m.points[i].distance }
        m.points.sort { $0.inverse < $1.inverse }
        return m
    }

    mutating func scaleDistances(by factor: Double, offsetM: Double) {
        guard factor.isFinite, factor > 0, abs(factor - 1) > 1e-9 else { return }
        for i in points.indices {
            let raw = points[i].distance - offsetM
            let scaled = raw * factor + offsetM
            if raw > 0, scaled > 0.05 { points[i].distance = scaled }
        }
        points.sort { $0.inverse < $1.inverse }
    }

    /// The inverse distance (1/metres) at which the curve gives `value`, inside the marked range only: nil
    /// outside it or where the curve is flat. Between marks the curve is monotone (PCHIP), so bisection finds
    /// it to well under 1e-9. Used to read a Body mark back in Face terms (BodyFromFace).
    func inverseDistance(forFocus value: Double) -> Double? {
        guard isUsable, let first = points.first, let last = points.last, value.isFinite else { return nil }
        let lo = first.inverse, hi = last.inverse
        guard hi > lo, let fLo = focus(forInverseDistance: lo), let fHi = focus(forInverseDistance: hi) else { return nil }
        let minF = min(fLo, fHi), maxF = max(fLo, fHi)
        guard maxF - minF > 1e-6, value >= minF - 1e-12, value <= maxF + 1e-12 else { return nil }
        let rising = fHi > fLo          // normally false: focus 1 = far, 0 = near
        var a = lo, b = hi
        for _ in 0..<64 {
            let m = (a + b) / 2
            guard let f = focus(forInverseDistance: m) else { return nil }
            if (f < value) == rising { a = m } else { b = m }
        }
        return (a + b) / 2
    }

    func focus(forDistance d: Double) -> Double? {
        guard d > 0 else { return nil }
        return focus(forInverseDistance: 1.0 / d)
    }

    /// A copy with the lens's closest focus added as a fixed point (focus 0.0 = the camera's "near" end) at
    /// `closest` metres. Only when there are real marks (at least two) and the anchor is clearly nearer
    /// than the nearest mark; otherwise returns the map unchanged. Never saved.
    func anchoredNear(at closest: Double) -> FocusMap {
        guard isUsable, let nearest = points.last?.distance, closest > 0.05, closest < nearest * 0.9 else { return self }
        var copy = self
        copy.add(distance: closest, focus: 0.0)
        return copy
    }

    /// Fraction of the distance by which `x` (1/metres) lies outside the marked range. 0 inside.
    /// For example 0.2 means the subject is 20 % nearer than the nearest mark (or 20 % further than
    /// the furthest one).
    func outsideFraction(forInverse x: Double) -> Double {
        guard points.count > 1, let first = points.first, let last = points.last, x > 0 else { return 0 }
        if x < first.inverse { return first.inverse / x - 1.0 }      // further than the far mark
        if x > last.inverse { return 1.0 - last.inverse / x }        // nearer than the near mark
        return 0
    }

    /// Monotone cubic (PCHIP) interpolation in 1/distance between the marks. It passes through every
    /// mark and never overshoots between them, which a plain cubic can. With two marks it is the
    /// same straight line as before. Beyond the end marks it extrapolates linearly, but only up to
    /// `extrapolationMargin`, then holds. No allocation, safe to call every frame.
    func focus(forInverseDistance xIn: Double) -> Double? {
        guard let first = points.first else { return nil }
        guard points.count > 1, let last = points.last, xIn.isFinite, xIn > 0 else { return first.focus }
        let n = points.count
        var x = xIn
        if x <= first.inverse || x >= last.inverse {
            let lo = first.inverse / (1.0 + Self.extrapolationMargin)
            let hi = last.inverse / (1.0 - Self.extrapolationMargin)
            x = min(max(x, lo), hi)
            let (a, b) = x <= first.inverse ? (points[0], points[1]) : (points[n - 2], points[n - 1])
            let slope = (b.focus - a.focus) / (b.inverse - a.inverse)
            let base = x <= first.inverse ? a : b
            return min(max(base.focus + slope * (x - base.inverse), 0), 1)
        }
        var k = 0
        while k + 1 < n - 1 && points[k + 1].inverse < x { k += 1 }
        let p0 = points[k], p1 = points[k + 1]
        let h = p1.inverse - p0.inverse
        let t = (x - p0.inverse) / h
        let m0 = tangent(at: k), m1 = tangent(at: k + 1)
        let h00 = 2 * t * t * t - 3 * t * t + 1
        let h10 = t * t * t - 2 * t * t + t
        let h01 = -2 * t * t * t + 3 * t * t
        let h11 = t * t * t - t * t
        let y = h00 * p0.focus + h10 * h * m0 + h01 * p1.focus + h11 * h * m1
        return min(max(y, 0), 1)
    }

    /// PCHIP tangent at mark `i` (Fritsch-Carlson, harmonic mean; end marks use the end slope).
    private func tangent(at i: Int) -> Double {
        let n = points.count
        func slope(_ j: Int) -> Double {
            (points[j + 1].focus - points[j].focus) / (points[j + 1].inverse - points[j].inverse)
        }
        if i == 0 { return slope(0) }
        if i == n - 1 { return slope(n - 2) }
        let d0 = slope(i - 1), d1 = slope(i)
        if d0 * d1 <= 0 { return 0 }
        let h0 = points[i].inverse - points[i - 1].inverse
        let h1 = points[i + 1].inverse - points[i].inverse
        let w1 = 2 * h1 + h0, w2 = h1 + 2 * h0
        return (w1 + w2) / (w1 / d0 + w2 / d1)
    }

    /// Like `focus(forInverseDistance:)`, but beyond the FAR end it keeps extending the far segment in a
    /// straight line (in 1/distance) out to `maxFactor` times the far mark's distance, instead of holding
    /// after 25 %. Used only by solo Body calibration's 4th point. Far away, focus changes slowly with
    /// distance, so this is a reasonable estimate there; it is never used for the near side.
    func focusExtendingFar(forInverseDistance x: Double, maxFactor: Double = 2.0) -> Double? {
        guard points.count > 1, let first = points.first, x.isFinite, x > 0, x < first.inverse else {
            return focus(forInverseDistance: x)
        }
        let a = points[0], b = points[1]
        let slope = (b.focus - a.focus) / (b.inverse - a.inverse)
        let xx = max(x, first.inverse / maxFactor)
        return min(max(a.focus + slope * (xx - a.inverse), 0), 1)
    }

    /// Local steepness of focus per diopter around `x` (used by the engine to judge how much a
    /// distance change matters). Cheap: two map lookups.
    func slope(atInverse x: Double) -> Double {
        let e = max(0.01, 0.03 * x)
        guard let a = focus(forInverseDistance: x + e), let b = focus(forInverseDistance: max(x - e, 1e-3)) else { return 0.5 }
        return abs(a - b) / (2 * e)
    }

    /// Display-only: converts what the phone READS into the distance you CONFIRMED with a tape
    /// measure, by interpolating between marks that carry a confirmed distance. It never changes
    /// focus. Returns nil when fewer than two marks have confirmed distances.
    func confirmedDistance(forReading d: Double) -> Double? {
        let pairs = points.compactMap { p -> (Double, Double)? in p.confirmed.map { (p.inverse, 1.0 / $0) } }
        guard pairs.count >= 2, d > 0 else { return nil }
        let x = 1.0 / d
        let s = pairs.sorted { $0.0 < $1.0 }
        var i = 0
        while i + 1 < s.count - 1 && s[i + 1].0 < x { i += 1 }
        let a = s[i], b = s[i + 1]
        guard b.0 > a.0 else { return nil }
        let t = min(max((x - a.0) / (b.0 - a.0), -0.3), 1.3)   // mild extrapolation only
        let y = a.1 + t * (b.1 - a.1)
        return y > 0 ? 1.0 / y : nil
    }
}

extension FocusMap {
    /// Plain-language problems with the marks. Empty if they look sensible.
    /// The camera's focus value is 0.0 for near and 1.0 for far, so going from near to far the
    /// value should only ever rise. A mark that breaks that is almost always a mistake.
    func problems() -> [String] {
        guard points.count >= 2, let farthest = points.first, let nearest = points.last else { return [] }
        var out: [String] = []
        if nearest.distance > 0, farthest.distance / nearest.distance < 1.5 {
            out.append("All your marks are at similar distances. Add one much nearer or further away.")
        }
        // `points` runs far to near.
        for i in 1..<points.count {
            let far = points[i - 1], near = points[i]
            if near.focus > far.focus + 0.01 {
                out.append(String(format: "The mark at %.2f m focuses further away than the mark at %.2f m. One of them is probably wrong.",
                                  near.distance, far.distance))
            }
        }
        return out
    }
}

/// One lens setup (for example "Sigma 18-35 at 24 mm") and its calibration.
/// Zoom lenses need one profile per focal length you use, because the focus map shifts as you zoom.
/// Per-lens Shallow Focus Mode: faster settling and conservative prediction for shallow depth of field.
/// Intended for the Sigma 18-35 f/1.8 + Metabones 0.71x at f/2.0; off (standard mode) for the Panasonic 7-14 f/4.
/// Defaults chosen in simulation (tools/simulation/shallowsim.py); see docs/SHALLOW_FOCUS.md.
struct ShallowFocusSettings: Codable, Equatable {
    var enabled = false
    /// Seconds the focus takes to settle on a still subject. Standard mode uses 0.50. Lower = faster to
    /// follow movement, but more small corrections on a still subject.
    var settle = 0.30
    /// How far ahead to aim at a moving subject, in milliseconds (standard mode: 100).
    var predictionMs = 150.0
    /// Prediction shrinks as the subject slows, so a sudden stop does not overshoot.
    var fadePredictionWhenSlowing = true

    static let settleRange: ClosedRange<Double> = 0.20...0.50
    static let predictionRange: ClosedRange<Double> = 0...250
}

struct FocusProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var focalLengthMM: Int?      // used for automatic switching, nil = manual selection only
    var map = FocusMap()                       // calibration for Face (the original single map)
    var otherMaps: [String: FocusMap]? = nil   // calibration for Body / Animal / Object
    /// The lens's closest focus distance in metres (from the sensor), if known. Optional, so older saved
    /// presets decode unchanged.
    var closestFocusM: Double? = nil
    /// Whether to use that closest focus as a fixed point at the near end of every mode's curve.
    var useClosestAnchor: Bool? = nil
    /// Shallow Focus Mode for this lens (optional, so older saved presets decode unchanged; nil = off).
    var shallow: ShallowFocusSettings? = nil
    /// Ask for a quick focus check (Re-sync) when the camera connects or comes back after a restart.
    /// Optional, nil = yes. Set false with "Don't ask for this lens" (e.g. a native lens that never drifts).
    var checkOnConnect: Bool? = nil
    /// The lens name the camera reported the first time this preset was used with it (metadata 12.9), for
    /// lens-specific calibration advice. Optional; recorded once, never overwritten automatically.
    var lensType: String? = nil

    /// Known closest focus: the saved value, or 25 cm for the Panasonic 7-14mm presets (its published
    /// minimum focus distance, the same at every focal length).
    var effectiveClosestFocus: Double? {
        closestFocusM ?? (name.hasPrefix("7-14mm @") ? 0.25 : nil)
    }
    /// On by default whenever a closest focus is known; the user can switch it off per preset.
    var anchorEnabled: Bool { useClosestAnchor ?? (effectiveClosestFocus != nil) }

    /// Which tracking modes have enough marks to focus (for the preset list).
    var calibratedModes: [String] {
        ["face", "body", "object"].filter { map(for: $0).isUsable }
    }

    /// Each tracking mode measures distance differently, so each keeps its own marks.
    func map(for subject: String) -> FocusMap {
        subject == "face" ? map : (otherMaps?[subject] ?? FocusMap())
    }

    mutating func update(subject: String, _ change: (inout FocusMap) -> Void) {
        if subject == "face" {
            change(&map)
        } else {
            var m = otherMaps?[subject] ?? FocusMap()
            change(&m)
            var all = otherMaps ?? [:]
            all[subject] = m
            otherMaps = all
        }
    }
}

struct ProfileLibrary: Codable, Equatable {
    var profiles: [FocusProfile]
    var activeID: UUID

    init() {
        let p = FocusProfile(name: "Default")
        profiles = [p]
        activeID = p.id
    }

    var active: FocusProfile { profiles.first { $0.id == activeID } ?? profiles[0] }

    mutating func updateActive(subject: String = "face", _ change: (inout FocusMap) -> Void) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].update(subject: subject, change)
    }

    mutating func add(name: String, focalLengthMM: Int?) {
        let p = FocusProfile(name: name, focalLengthMM: focalLengthMM)
        profiles.append(p)
        activeID = p.id
    }

    /// Re-expresses one mode's marks on EVERY preset after that mode's assumed width changed (see
    /// `FocusMap.scaleDistances`): each lens keeps focusing exactly as before for the same person.
    mutating func scaleAllMarks(subject: String, by factor: Double, offsetM: Double) {
        for i in profiles.indices where !profiles[i].map(for: subject).points.isEmpty {
            profiles[i].update(subject: subject) { $0.scaleDistances(by: factor, offsetM: offsetM) }
        }
    }

    /// Shifts the marks of every preset and every mode (see `FocusMap.shiftDistances`).
    mutating func shiftAllMarks(by metres: Double) {
        for i in profiles.indices {
            profiles[i].map.shiftDistances(by: metres)
            if var others = profiles[i].otherMaps {
                for key in others.keys { others[key]?.shiftDistances(by: metres) }
                profiles[i].otherMaps = others
            }
        }
    }

    /// Re-sync: slides the focus values of every mode's marks in the ACTIVE preset by `delta`.
    /// Other presets are not touched (each lens or adapter can drift on its own).
    mutating func shiftActiveFocus(by delta: Double) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].map.shiftFocus(by: delta)
        if var others = profiles[i].otherMaps {
            for key in others.keys { others[key]?.shiftFocus(by: delta) }
            profiles[i].otherMaps = others
        }
    }

    /// Puts back a saved copy of a preset (Undo for Re-sync). Ignored if that preset no longer exists.
    mutating func restoreProfile(_ saved: FocusProfile) {
        guard let i = profiles.firstIndex(where: { $0.id == saved.id }) else { return }
        profiles[i] = saved
    }

    mutating func setActiveShallow(_ settings: ShallowFocusSettings) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        var s = settings
        s.settle = min(max(s.settle, ShallowFocusSettings.settleRange.lowerBound), ShallowFocusSettings.settleRange.upperBound)
        s.predictionMs = min(max(s.predictionMs, 0), ShallowFocusSettings.predictionRange.upperBound)
        profiles[i].shallow = s
    }

    mutating func renameActive(_ name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].name = trimmed
    }

    mutating func setActiveClosestFocus(_ metres: Double?) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].closestFocusM = metres.flatMap { $0 > 0.05 ? $0 : nil }
    }

    /// Records the reported lens name on the active preset, only if it has none yet.
    mutating func recordActiveLensTypeIfUnset(_ name: String) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }), profiles[i].lensType == nil,
              !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        profiles[i].lensType = name
    }

    mutating func setActiveCheckOnConnect(_ on: Bool) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].checkOnConnect = on
    }

    mutating func setActiveUseClosestAnchor(_ on: Bool) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].useClosestAnchor = on
    }

    mutating func setActiveFocalLength(_ mm: Int?) {
        guard let i = profiles.firstIndex(where: { $0.id == activeID }) else { return }
        profiles[i].focalLengthMM = mm.flatMap { $0 > 0 ? $0 : nil }
    }

    /// Copies the active preset, marks and all, and makes the copy active (handy for a similar lens).
    mutating func duplicateActive() {
        var copy = active
        copy.id = UUID()
        copy.name = active.name + " copy"
        profiles.append(copy)
        activeID = copy.id
    }

    mutating func removeActive() {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == activeID }
        activeID = profiles[0].id
    }

    /// The profile whose focal length is closest to `mm`, if any is within `tolerance` mm.
    /// When several presets match equally well (for example "25 mm" and "25 mm copy"), the `preferring`
    /// preset wins if it is one of them, so automatic switching never jumps away from the preset the
    /// user picked to a twin with the same focal length.
    func nearest(toMM mm: Int, tolerance: Int = 2, preferring preferredID: UUID? = nil) -> FocusProfile? {
        let candidates = profiles
            .compactMap { p -> (FocusProfile, Int)? in
                guard let f = p.focalLengthMM else { return nil }
                return (p, abs(f - mm))
            }
            .filter { $0.1 <= tolerance }
        guard let best = candidates.min(by: { $0.1 < $1.1 }) else { return nil }
        if let id = preferredID, let mine = candidates.first(where: { $0.0.id == id }), mine.1 == best.1 {
            return mine.0
        }
        return best.0
    }
}

enum ProfileStore {
    static let key = "profiles.v1"
    static let legacyKey = "focusMap.v1"
    /// A verbatim copy of the saved marks, taken once before this version first rewrites them.
    static let backupKey = "profiles.v1.backup-before-engine"
    /// If saved marks ever fail to decode, the raw bytes are parked here instead of being overwritten.
    static let rescueKey = "profiles.v1.undecodable"

    /// Marks saved by older versions load unchanged: every field added since is optional.
    static func load(defaults: UserDefaults = .standard) -> ProfileLibrary {
        if let data = defaults.data(forKey: key) {
            if defaults.data(forKey: backupKey) == nil { defaults.set(data, forKey: backupKey) }
            if let lib = try? JSONDecoder().decode(ProfileLibrary.self, from: data) { return lib }
            defaults.set(data, forKey: rescueKey)      // never silently erase what could not be read
        }
        var lib = ProfileLibrary()
        // Carry over a calibration saved by the first version of the app.
        if let data = defaults.data(forKey: legacyKey),
           let old = try? JSONDecoder().decode(FocusMap.self, from: data) {
            lib.profiles[0].map = old
        }
        return lib
    }

    static func save(_ lib: ProfileLibrary, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(lib) {
            defaults.set(data, forKey: key)
        }
    }
}

/// Auto-sync for lenses whose adapter loses its place (EF lenses on a Metabones): the lens itself reports
/// a focus distance (camera metadata 12.12) that survives power cycles, and every mark saved with this
/// build remembers what the lens reported at that mark. Comparing "what we sent" with "what the marks say
/// the lens's report means" gives how far the focus scale has slid. Pure, so it is unit-tested.
enum LensSync {
    /// Largest slide auto-sync will correct. Bigger is more likely a wrong preset or bad data.
    static let maxOffset = 0.35
    /// Estimates must agree this well (median absolute deviation) before the offset is used.
    static let maxScatter = 0.03
    static let minEstimates = 3

    /// The focus value (in the scale the marks were made in) that the marks say goes with lens report `r`
    /// (metres). Interpolates in 1/r between the two nearest marks that have a report. nil with fewer than
    /// two such marks, outside their range (5 % margin), if the marks disagree with each other (focus not
    /// rising as the lens report rises), or for infinity.
    static func markFocus(forLensReport r: Double, points: [FocusPoint]) -> Double? {
        guard r.isFinite, r > 0, r < 1000 else { return nil }
        let pairs = points.compactMap { p -> (Double, Double)? in
            guard let l = p.lensReported, l > 0, l < 1000 else { return nil }
            return (1.0 / l, p.focus)
        }.sorted { $0.0 < $1.0 }                         // far (small 1/r) first
        guard pairs.count >= 2 else { return nil }
        for k in 1..<pairs.count {                        // far -> near: focus must fall, reports must differ
            guard pairs[k].0 > pairs[k - 1].0 * 1.001, pairs[k].1 < pairs[k - 1].1 else { return nil }
        }
        let x = 1.0 / r
        guard x >= pairs.first!.0 * 0.95, x <= pairs.last!.0 * 1.05 else { return nil }
        var i = 0
        while i < pairs.count - 2 && x > pairs[i + 1].0 { i += 1 }
        let (x0, f0) = pairs[i], (x1, f1) = pairs[i + 1]
        return f0 + (f1 - f0) * (x - x0) / (x1 - x0)
    }

    /// One estimate of the slide: the focus we sent minus the focus the marks associate with the lens's
    /// report. nil if the report can't be placed or the slide is implausibly large.
    static func estimate(sentFocus: Double, lensReport: Double, points: [FocusPoint]) -> Double? {
        guard sentFocus.isFinite, let f = markFocus(forLensReport: lensReport, points: points) else { return nil }
        let e = sentFocus - f
        return abs(e) <= maxOffset ? e : nil
    }

    /// The offset to use from recent estimates: their median, once there are enough and they agree.
    static func combine(_ estimates: [Double]) -> Double? {
        guard estimates.count >= minEstimates else { return nil }
        let med = StabilityMonitor.median(estimates)
        let mad = StabilityMonitor.median(estimates.map { abs($0 - med) })
        return mad <= maxScatter ? med : nil
    }
}
