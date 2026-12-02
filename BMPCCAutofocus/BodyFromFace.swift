import Foundation

/// What one lens's Body calibration teaches about the PERSON, so that every lens can use it.
///
/// A Body mark says "when the phone read the body at b metres, focus f was sharp". On the same lens the
/// Face curve says at which face reading that same focus is sharp. Both readings are of the same person at
/// the same spot, so (face reading / body reading) depends on the person (real shoulder width against the
/// assumed one) and the phone, NOT on the lens. Learned once on any lens that has Face and Body marks (the
/// Panasonic 7-14), it lets
///  - Face mode turn a body reading into a face-equivalent distance whenever the body stands in for the face
///    and nothing has been learned live yet (instead of "following body (approximate)");
///  - Body mode work on a lens that has Face marks but no Body marks (the Sigma): a Body curve is worked out
///    from that lens's own Face marks.
/// Real Body marks on a lens always win. Nothing here is saved, and no mark is ever changed by it.
struct BodyRatio: Equatable {
    /// Face reading / body reading for the same person at the same spot (phone readings, mount offset removed).
    var ratio: Double
    /// Body marks that agreed (used) and that were checked in total.
    var samples: Int
    var checked: Int
    /// (largest / smallest) - 1 over the samples used.
    var spread: Double
    /// The presets it was learned from.
    var sources: [String]
}

enum BodyFromFace {
    /// Samples further than this from the median are left out (a mis-set mark, someone else in the frame).
    static let inlierBand = 0.12
    static let minSamples = 2
    /// The Face curve must actually change focus where a Body mark sits, or reading it back is meaningless.
    static let minSlope = 0.02          // focus units per diopter

    /// The person ratio from every preset that has a usable Face curve and Body marks. nil when there is no
    /// such preset, too few marks fall inside a Face curve, or they disagree.
    static func ratio(from profiles: [FocusProfile], offsetM: Double) -> BodyRatio? {
        var values: [(r: Double, preset: String)] = []
        var checked = 0
        for p in profiles {
            let face = p.map(for: "face").consistent, body = p.map(for: "body").consistent
            guard face.isUsable, !body.points.isEmpty else { continue }
            for b in body.points {
                checked += 1
                // Only Body marks inside the Face curve's range (solo calibration's 4th mark is beyond it).
                guard let x = face.inverseDistance(forFocus: b.focus), x > 0,
                      face.slope(atInverse: x) >= minSlope else { continue }
                let faceRaw = 1.0 / x - offsetM, bodyRaw = b.distance - offsetM
                guard faceRaw > 0.1, bodyRaw > 0.1 else { continue }
                let r = faceRaw / bodyRaw
                guard r > 0.4, r < 2.5 else { continue }       // the live face-body bridge uses the same limits
                values.append((r, p.name))
            }
        }
        guard values.count >= minSamples else { return nil }
        let med = median(values.map { $0.r })
        let inliers = values.filter { abs($0.r / med - 1) <= inlierBand }
        // Most marks must agree; otherwise the calibrations contradict each other and nothing is borrowed.
        guard inliers.count >= minSamples, Double(inliers.count) >= 0.6 * Double(values.count) else { return nil }
        let rs = inliers.map { $0.r }
        guard let lo = rs.min(), let hi = rs.max(), lo > 0 else { return nil }
        var names: [String] = []
        for v in inliers where !names.contains(v.preset) { names.append(v.preset) }
        return BodyRatio(ratio: median(rs), samples: inliers.count, checked: checked, spread: hi / lo - 1, sources: names)
    }

    /// A Body curve for a lens that has Face marks but no Body marks: each Face mark re-expressed as the body
    /// reading the same person gives at that spot. Same focus values; never saved.
    static func derivedBodyMap(face: FocusMap, ratio: Double, offsetM: Double) -> FocusMap {
        var out = FocusMap()
        guard ratio.isFinite, ratio > 0 else { return out }
        for p in face.points {
            let bodyRaw = (p.distance - offsetM) / ratio
            guard bodyRaw > 0.05 else { continue }
            out.add(distance: bodyRaw + offsetM, focus: p.focus, quality: p.quality)
        }
        return out
    }

    static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        guard !s.isEmpty else { return .nan }
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
