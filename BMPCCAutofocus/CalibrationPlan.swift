import Foundation

/// The three distances the guided calibration asks you to use, for ONE tracking mode.
/// Each mode has its own plan, stored separately, so editing one never touches another.
struct CalibrationPlan: Codable, Equatable {
    var near: Double
    var middle: Double
    var far: Double

    var distances: [Double] { [near, middle, far] }

    static let labels = ["Near", "Middle", "Far"]

    /// Allowed range for any one distance, metres.
    static let limits: ClosedRange<Double> = 0.3...15
    /// Each distance must be at least this much further than the one before (ratio), or the three
    /// marks would be too close together to say anything about the lens.
    static let minRatio = 1.25

    /// Starting recommendations. They are defaults, not standards: faces, bodies, animals and
    /// objects are usually filmed at different working distances.
    static func defaults(for subject: Subject) -> CalibrationPlan { defaults(forKey: subject.rawValue) }

    static func defaults(forKey key: String) -> CalibrationPlan {
        switch key {
        case "face": return CalibrationPlan(near: 0.8, middle: 1.8, far: 3.5)
        case "body": return CalibrationPlan(near: 1.5, middle: 3.0, far: 5.0)
        case "animal": return CalibrationPlan(near: 1.0, middle: 2.5, far: 4.0)
        // Object mode is for products on a table (bottles, cologne, packaging): the camera works about
        // 1 to 1.5 ft away (0.30-0.46 m). Far sits a hair past 1.5 ft so the furthest shot is inside the
        // calibrated range; nearer than Near, focus heads for the lens's closest-focus anchor.
        case "object": return CalibrationPlan(near: 0.30, middle: 0.38, far: 0.48)
        default: return CalibrationPlan(near: 1.0, middle: 2.5, far: 5.0)
        }
    }

    /// Plain-language problems, empty when the plan is fine.
    func problems() -> [String] {
        var out: [String] = []
        for (label, d) in zip(Self.labels, distances) where !Self.limits.contains(d) {
            out.append("\(label) must be between \(Self.limits.lowerBound) and \(Self.limits.upperBound) m.")
        }
        let slack = 1.0 - 1e-9     // tolerate floating-point rounding right at the 25% boundary
        if middle < near * Self.minRatio * slack { out.append("Middle should be at least 25% further than Near.") }
        if far < middle * Self.minRatio * slack { out.append("Far should be at least 25% further than Middle.") }
        return out
    }

    var isValid: Bool { problems().isEmpty }

    /// Sets one distance (0 = near, 1 = middle, 2 = far), nudging the later ones out of the way if
    /// needed so the plan stays valid. Values are kept to 1 cm (product work is done at 30-50 cm).
    mutating func set(_ index: Int, to value: Double) {
        let v = (min(max(value, Self.limits.lowerBound), Self.limits.upperBound) * 100).rounded() / 100
        switch index {
        case 0: near = v
        case 1: middle = v
        default: far = v
        }
        // Keep the order and spacing valid, moving later distances outwards (never earlier ones).
        if middle < near * Self.minRatio { middle = ((near * Self.minRatio) * 100).rounded(.up) / 100 }
        if far < middle * Self.minRatio { far = ((middle * Self.minRatio) * 100).rounded(.up) / 100 }
        far = min(far, Self.limits.upperBound)
    }
}

/// Stores one `CalibrationPlan` per tracking mode. Only plans the user has edited are written, so
/// a mode with no saved plan always follows the current recommended defaults.
enum CalibrationPlanStore {
    static let key = "calibration.plans.v1"

    /// The plan for one mode. Order: this preset's own edits, then the lens's recommended distances
    /// (LensRecommendations), then the older shared edits (kept so nothing earlier is lost), then defaults.
    static func load(_ subject: Subject, preset: UUID? = nil, recommended: CalibrationPlan? = nil,
                     defaults: UserDefaults = .standard) -> CalibrationPlan {
        let all = loadAll(defaults)
        if let preset, let plan = all[presetKey(preset, subject)], plan.isValid { return plan }
        if let recommended, recommended.isValid { return recommended }
        if let plan = all[subject.rawValue], plan.isValid { return plan }
        return .defaults(for: subject)
    }

    /// Saves an edited plan: for this preset when given (each lens keeps its own), else shared.
    static func save(_ plan: CalibrationPlan, for subject: Subject, preset: UUID? = nil,
                     defaults: UserDefaults = .standard) {
        var all = loadAll(defaults)
        all[preset.map { presetKey($0, subject) } ?? subject.rawValue] = plan
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    /// Forget this mode's edits (this preset's and the shared ones) so it follows the recommendation again.
    static func reset(_ subject: Subject, preset: UUID? = nil, defaults: UserDefaults = .standard) {
        var all = loadAll(defaults)
        all[subject.rawValue] = nil
        if let preset { all[presetKey(preset, subject)] = nil }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    static func presetKey(_ preset: UUID, _ subject: Subject) -> String { preset.uuidString + "|" + subject.rawValue }

    private static func loadAll(_ defaults: UserDefaults) -> [String: CalibrationPlan] {
        guard let data = defaults.data(forKey: key),
              let all = try? JSONDecoder().decode([String: CalibrationPlan].self, from: data) else { return [:] }
        return all
    }
}
