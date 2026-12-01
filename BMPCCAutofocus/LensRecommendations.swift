import Foundation

/// Calibration DISTANCES recommended for each known lens and tracking mode: where to put the subject when
/// calibrating. They are never focus values (those differ per lens copy and, on an adapter, can slide), and
/// they never change saved marks. When field tests show a lens needs another mark, the distance is added
/// here in the next build, and the app lists it as "recommended, not marked yet" so only that one mark is
/// needed, not a full recalibration.
struct LensRecommendation: Equatable {
    /// The three distances the guided calibration walks through.
    let main: CalibrationPlan
    /// More marks worth adding for this lens, offered one at a time on the last calibration screen.
    let extras: [Double]
    /// Why these distances (shown under the list).
    let note: String

    var all: [Double] { (main.distances + extras).sorted() }
}

enum LensRecommendations {
    enum Lens: Equatable { case sigma1835OnBooster, panasonic714, unknown }

    /// Which known lens a preset is: from the lens name the camera reported when the preset was in use
    /// (".7x Sigma DC 18-35/1.7 HSM" on the Metabones), else from the preset's name.
    static func identify(lensType: String?, presetName: String) -> Lens {
        let text = ((lensType ?? "") + " " + presetName).lowercased()
        if text.contains("18-35") || text.contains("sigma") { return .sigma1835OnBooster }
        if text.contains("7-14") { return .panasonic714 }
        return .unknown
    }

    /// nil = no advice; the general per-mode defaults apply.
    ///
    /// A known lens gets its own field-tested distances. ANY other lens with Shallow Focus on gets the plan
    /// proven on the Sigma at f/2.0: what made it work (more marks where focus changes fastest, close up)
    /// comes from the thin depth of field, not from that particular lens. So a future fast lens starts from
    /// what was learned instead of from scratch.
    static func recommendation(for lens: Lens, mode: String, shallow: Bool = false) -> LensRecommendation? {
        if let own = known(lens, mode: mode) { return own }
        guard shallow, lens != .sigma1835OnBooster, let proven = known(.sigma1835OnBooster, mode: mode) else { return nil }
        return LensRecommendation(main: proven.main, extras: proven.extras,
                                  note: "Shallow depth of field: the marks that worked on the Sigma 18-35 at f/2.0. " + proven.note)
    }

    /// Field-tested advice for one known lens; nil when there is none.
    private static func known(_ lens: Lens, mode: String) -> LensRecommendation? {
        switch (lens, mode) {
        // Sigma 18-35 on the 0.71x booster, primary physical f/2.0 (depth of field about +/-5 cm at 0.9 m).
        // Field, 30 Nov 2026: sharp at 1.3-2 m; slightly soft at 0.8-1.1 m, at and past the 0.85 m mark.
        // So a 0.7 m mark covers close work and 1.2 m splits the steep near part of the curve.
        case (.sigma1835OnBooster, "face"):
            return LensRecommendation(main: CalibrationPlan(near: 0.9, middle: 1.5, far: 2.5), extras: [0.7, 1.2],
                                      note: "Shallow depth of field at f/2.0: close marks matter most.")
        // Full-body framing at 25 mm starts around 2-3 m; nearer than that the face mode takes over.
        case (.sigma1835OnBooster, "body"):
            return LensRecommendation(main: CalibrationPlan(near: 1.5, middle: 2.5, far: 4.0), extras: [3.2],
                                      note: "Full-body shots at 25 mm sit around 2.5-4 m.")
        // Products: Sigma closest focus is 28 cm, so the same 30-48 cm plan works.
        case (.sigma1835OnBooster, "object"):
            return LensRecommendation(main: CalibrationPlan(near: 0.30, middle: 0.38, far: 0.48), extras: [],
                                      note: "Product distances; closest focus 28 cm.")
        default:
            return nil      // Panasonic 7-14 and unknown lenses: the field-tested general defaults
        }
    }

    /// Recommended distances with no mark within 5 % (by tape distance when the mark has one).
    static func missing(_ rec: LensRecommendation, in map: FocusMap) -> [Double] {
        let marked = map.points.map { $0.confirmed ?? $0.distance }
        return rec.all.filter { d in !marked.contains { abs($0 - d) / d < 0.05 } }
    }
}
