import Foundation
import Combine

/// Turns LiDAR distance readings into smooth focus commands for the camera.
///
/// distance -> (offset) -> low-pass filter in diopters -> FocusMap -> speed limiter -> Bluetooth
final class FocusController: ObservableObject {
    let camera = BMDCamera()
    let tracker = DepthTracker()

    @Published var autofocusOn = false {
        didSet { if autofocusOn { snapOnNextUpdate = true } }
    }
    @Published private(set) var library: ProfileLibrary
    var focusMap: FocusMap { library.active.map(for: tracker.subject.rawValue) }
    var activeProfile: FocusProfile { library.active }

    /// Switch profiles by the focal length the camera reports (zoom lenses).
    @Published var autoSwitchByZoom: Bool = UserDefaults.standard.bool(forKey: "settings.autoSwitchByZoom") {
        didSet { UserDefaults.standard.set(autoSwitchByZoom, forKey: "settings.autoSwitchByZoom") }
    }
    @Published private(set) var distance: Double?        // smoothed metres, for display
    @Published private(set) var commandedFocus: Double = 0.5

    /// Time constant of the distance filter, seconds. Higher = calmer, slower to react.
    @Published var smoothing: Double = Settings.load("smoothing", default: 0.25) {
        didSet { Settings.save("smoothing", smoothing) }
    }
    /// Maximum focus travel per second (1.0 = the full ring in one second).
    @Published var maxSpeed: Double = Settings.load("maxSpeed", default: 0.8) {
        didSet { Settings.save("maxSpeed", maxSpeed) }
    }
    /// Distance between the phone's LiDAR and the lens' sensor plane, centimetres.
    /// Positive if the phone is in front of the sensor plane.
    @Published var offsetCm: Double = Settings.load("offsetCm", default: 0) {
        didSet { Settings.save("offsetCm", offsetCm) }
    }

    private var filteredInverse: Double?
    private var lastTimestamp: TimeInterval?
    private var lastSent: Double = -1
    private var snapOnNextUpdate = false

    private var cancellables = Set<AnyCancellable>()

    init() {
        library = ProfileStore.load()
        tracker.onDistance = { [weak self] d, t in self?.ingest(distance: d, time: t) }
        camera.$reportedZoomMM
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mm in self?.zoomChanged(mm) }
            .store(in: &cancellables)
        tracker.$subject
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subjectChanged() }
            .store(in: &cancellables)
    }

    /// A different tracking mode has its own calibration, so stop and start fresh.
    private func subjectChanged() {
        autofocusOn = false
        filteredInverse = nil
        distance = nil
        objectWillChange.send()
    }

    private func zoomChanged(_ mm: Int?) {
        guard autoSwitchByZoom, let mm, let p = library.nearest(toMM: mm), p.id != library.activeID else { return }
        selectProfile(p.id)
    }

    // MARK: - Live loop (main thread)

    private func ingest(distance raw: Double?, time: TimeInterval) {
        defer { lastTimestamp = time }
        guard let raw else { return }   // no reading: hold the current focus

        let dt = min(max(time - (lastTimestamp ?? time), 0.001), 0.25)
        let metres = max(0.15, raw + offsetCm / 100.0)
        let x = 1.0 / metres

        if let f = filteredInverse {
            let alpha = 1.0 - exp(-dt / max(smoothing, 0.01))
            filteredInverse = f + alpha * (x - f)
        } else {
            filteredInverse = x
        }
        guard let filtered = filteredInverse else { return }

        let shown = 1.0 / filtered
        if let d = distance { if abs(d - shown) / shown > 0.01 { distance = shown } } else { distance = shown }

        guard autofocusOn, let target = focusMap.focus(forInverseDistance: filtered) else { return }

        if snapOnNextUpdate {
            snapOnNextUpdate = false
            // Start from where the lens really is if the camera tells us, else jump to the target.
            commandedFocus = camera.reportedFocus ?? target
        }
        let maxStep = maxSpeed * dt
        commandedFocus += max(-maxStep, min(maxStep, target - commandedFocus))

        if abs(commandedFocus - lastSent) >= 0.0015 {
            camera.sendFocus(commandedFocus)
            lastSent = commandedFocus
        }
    }

    // MARK: - Calibration

    /// Move the lens by hand from the app. Turns autofocus off so the two don't fight.
    func manualFocus(_ value: Double) {
        autofocusOn = false
        commandedFocus = value
        lastSent = value
        camera.sendFocus(value)
    }

    /// Records "the lens is sharp on the subject right now".
    func markSharp(focus: Double) {
        guard let d = distance else { return }
        library.updateActive(subject: tracker.subject.rawValue) { $0.add(distance: d, focus: focus) }
        ProfileStore.save(library)
    }

    func removePoint(_ id: UUID) {
        library.updateActive(subject: tracker.subject.rawValue) { $0.remove(id: id) }
        ProfileStore.save(library)
    }

    func resetCalibration() {
        library.updateActive(subject: tracker.subject.rawValue) { $0.removeAll() }
        ProfileStore.save(library)
        autofocusOn = false
    }

    // MARK: - Lens setups

    func selectProfile(_ id: UUID) {
        guard library.profiles.contains(where: { $0.id == id }) else { return }
        library.activeID = id
        ProfileStore.save(library)
    }

    func addProfile(name: String, focalLengthMM: Int?) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        library.add(name: trimmed.isEmpty ? "Setup \(library.profiles.count + 1)" : trimmed,
                    focalLengthMM: focalLengthMM)
        ProfileStore.save(library)
    }

    /// Ready-made setups for the Panasonic Lumix G Vario 7-14mm f/4 (focal lengths 7, 10 and 14 mm).
    func addPanasonic7to14Presets() {
        for mm in [7, 10, 14] where !library.profiles.contains(where: { $0.name == "7-14mm @ \(mm)" }) {
            library.add(name: "7-14mm @ \(mm)", focalLengthMM: mm)
        }
        ProfileStore.save(library)
    }

    func deleteActiveProfile() {
        library.removeActive()
        ProfileStore.save(library)
    }
}

private enum Settings {
    static func load(_ key: String, default value: Double) -> Double {
        UserDefaults.standard.object(forKey: "settings.\(key)") as? Double ?? value
    }
    static func save(_ key: String, _ value: Double) {
        UserDefaults.standard.set(value, forKey: "settings.\(key)")
    }
}
