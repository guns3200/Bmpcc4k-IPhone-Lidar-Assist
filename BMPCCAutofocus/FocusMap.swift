import Foundation

/// One calibration mark: "at this distance, this lens focus value is sharp".
struct FocusPoint: Codable, Equatable, Identifiable {
    var id = UUID()
    var distance: Double   // metres
    var focus: Double      // 0...1 as used by the camera's Lens/Focus parameter
    var inverse: Double { 1.0 / distance }
}

/// Maps subject distance to the camera's normalised focus value for the mounted lens.
/// Interpolates in inverse distance (diopters), which is close to linear for most lenses'
/// focus travel. Outside the calibrated range it extrapolates and clamps to 0...1.
struct FocusMap: Codable, Equatable {
    private(set) var points: [FocusPoint] = []   // sorted far -> near (ascending inverse distance)

    var isUsable: Bool { points.count >= 2 }

    mutating func add(distance: Double, focus: Double) {
        guard distance > 0.05 else { return }
        points.removeAll { abs($0.distance - distance) / distance < 0.03 }
        points.append(FocusPoint(distance: distance, focus: min(max(focus, 0), 1)))
        points.sort { $0.inverse < $1.inverse }
    }

    mutating func remove(id: UUID) { points.removeAll { $0.id == id } }
    mutating func removeAll() { points.removeAll() }

    func focus(forDistance d: Double) -> Double? {
        guard d > 0 else { return nil }
        return focus(forInverseDistance: 1.0 / d)
    }

    func focus(forInverseDistance x: Double) -> Double? {
        guard let first = points.first else { return nil }
        guard points.count > 1, let last = points.last else { return first.focus }
        let a: FocusPoint
        let b: FocusPoint
        if x <= first.inverse {
            a = points[0]; b = points[1]
        } else if x >= last.inverse {
            a = points[points.count - 2]; b = last
        } else {
            var i = 0
            while i + 1 < points.count - 1 && points[i + 1].inverse < x { i += 1 }
            a = points[i]; b = points[i + 1]
        }
        let t = (x - a.inverse) / (b.inverse - a.inverse)
        return min(max(a.focus + t * (b.focus - a.focus), 0), 1)
    }
}

/// One lens setup (for example "Sigma 18-35 at 24 mm") and its calibration.
/// Zoom lenses need one profile per focal length you use, because the focus map shifts as you zoom.
struct FocusProfile: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var focalLengthMM: Int?      // used for automatic switching, nil = manual selection only
    var map = FocusMap()                       // calibration for Face (the original single map)
    var otherMaps: [String: FocusMap]? = nil   // calibration for Body / Animal / Object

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

    mutating func removeActive() {
        guard profiles.count > 1 else { return }
        profiles.removeAll { $0.id == activeID }
        activeID = profiles[0].id
    }

    /// The profile whose focal length is closest to `mm`, if any is within `tolerance` mm.
    func nearest(toMM mm: Int, tolerance: Int = 2) -> FocusProfile? {
        profiles
            .compactMap { p -> (FocusProfile, Int)? in
                guard let f = p.focalLengthMM else { return nil }
                return (p, abs(f - mm))
            }
            .filter { $0.1 <= tolerance }
            .min { $0.1 < $1.1 }?.0
    }
}

enum ProfileStore {
    private static let key = "profiles.v1"
    private static let legacyKey = "focusMap.v1"

    static func load() -> ProfileLibrary {
        if let data = UserDefaults.standard.data(forKey: key),
           let lib = try? JSONDecoder().decode(ProfileLibrary.self, from: data) { return lib }
        var lib = ProfileLibrary()
        // Carry over a calibration saved by the first version of the app.
        if let data = UserDefaults.standard.data(forKey: legacyKey),
           let old = try? JSONDecoder().decode(FocusMap.self, from: data) {
            lib.profiles[0].map = old
        }
        return lib
    }

    static func save(_ lib: ProfileLibrary) {
        if let data = try? JSONEncoder().encode(lib) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
