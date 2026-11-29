import Foundation
import Combine
import UIKit

/// Turns distance readings into smooth focus commands for the camera.
///
/// One shared pipeline for every tracking mode:
/// reading + confidence -> (offset) -> FocusEngine (outlier gate, adaptive smoothing, velocity,
/// conservative prediction) -> FocusMap (this mode's calibration) -> FocusDriver (dead zone, speed
/// limit, 0...1 clamp) -> Bluetooth.
/// The previous filter is kept as "classic" so it can be switched back on if the new one misbehaves.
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
    @Published private(set) var distance: Double?        // smoothed metres (after the mount offset)
    @Published private(set) var commandedFocus: Double = 0.5
    /// Reliability of the current estimate, 0...1, and what the subject is doing. Display only.
    @Published private(set) var confidence: Double = 0
    @Published private(set) var trend: MotionTrend = .unknown
    /// Set when the subject is outside the calibrated range or the body is standing in for the face.
    @Published private(set) var rangeNote: String?
    @Published private(set) var viaBody = false
    /// When presets or marks were last written to storage (they save automatically on every change).
    @Published private(set) var lastSaved: Date?

    /// New in this version. Keys are new; existing saved settings are not touched.
    /// Anticipate subject motion by about 0.1 s (always corrected by the next reading).
    @Published var predictiveFocus: Bool = UserDefaults.standard.object(forKey: "settings.predictiveFocus") as? Bool ?? true {
        didSet { UserDefaults.standard.set(predictiveFocus, forKey: "settings.predictiveFocus") }
    }
    /// false = the previous filter (median + low-pass), as a fallback.
    @Published var useNewEngine: Bool = UserDefaults.standard.object(forKey: "settings.useNewEngine") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useNewEngine, forKey: "settings.useNewEngine"); engine.reset(); filteredInverse = nil }
    }
    /// EXPERIMENTAL and off by default: feed the phone's own forward motion (ARKit) into the prediction.
    @Published var useCameraMotion: Bool = UserDefaults.standard.object(forKey: "settings.useCameraMotion") as? Bool ?? false {
        didSet { UserDefaults.standard.set(useCameraMotion, forKey: "settings.useCameraMotion") }
    }

    /// Distance as shown to the user: an estimate, rounded, mapped to the tape-measure distances you
    /// confirmed during calibration when there are at least two of them.
    var estimateText: String {
        guard let d = distance else { return "— m" }
        return EstimateFormat.text(focusMap.confirmedDistance(forReading: d) ?? d)
    }

    /// Time constant of the distance filter, seconds. Higher = calmer, slower to react.
    @Published var smoothing: Double = Settings.load("smoothing", default: 0.25) {
        didSet { Settings.save("smoothing", smoothing) }
    }
    /// Maximum focus travel per second (1.0 = the full ring in one second).
    @Published var maxSpeed: Double = Settings.load("maxSpeed", default: 0.8) {
        didSet { Settings.save("maxSpeed", maxSpeed) }
    }
    /// Focus changes smaller than this (0...1 of the focus range) are ignored, so the lens
    /// doesn't hunt when the subject is standing still.
    @Published var deadZone: Double = Settings.load("deadZone", default: 0.004) {
        didSet { Settings.save("deadZone", deadZone) }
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
    private var recent: [Double] = []      // classic path: last few readings (as 1/metres), for the median
    private var missing = 0
    private var moving = false

    // New engine path
    private var engine = FocusEngine(params: EngineParams())
    private var driver = FocusDriver(start: 0.5)
    private var stability = StabilityMonitor()
    private var lastShownConfidence = 0.0
    private var pendingTrend: MotionTrend = .unknown
    private var pendingTrendSince: TimeInterval = 0

    /// Heat or battery problems worth telling the user about.
    @Published private(set) var warning: String?

    private var cancellables = Set<AnyCancellable>()

    init() {
        library = ProfileStore.load()
        tracker.onMeasurement = { [weak self] m in self?.ingest(m) }
        camera.$reportedZoomMM
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mm in self?.zoomChanged(mm) }
            .store(in: &cancellables)
        tracker.$subject
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.subjectChanged() }
            .store(in: &cancellables)

        UIDevice.current.isBatteryMonitoringEnabled = true
        let names: [Notification.Name] = [ProcessInfo.thermalStateDidChangeNotification,
                                          UIDevice.batteryLevelDidChangeNotification,
                                          UIDevice.batteryStateDidChangeNotification]
        for name in names {
            NotificationCenter.default.publisher(for: name)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.refreshWarning() }
                .store(in: &cancellables)
        }
        refreshWarning()
    }

    private func refreshWarning() {
        var parts: [String] = []
        let thermal = ProcessInfo.processInfo.thermalState
        if thermal == .serious || thermal == .critical {
            parts.append("Phone is hot, so tracking is slowed down to cool it.")
        }
        let level = UIDevice.current.batteryLevel
        if level >= 0, level < 0.2, UIDevice.current.batteryState == .unplugged {
            parts.append("Battery low (\(Int(level * 100))%). Plug in a power bank.")
        }
        warning = parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// A different tracking mode has its own calibration, so stop and start fresh.
    private func subjectChanged() {
        autofocusOn = false
        filteredInverse = nil
        recent.removeAll()
        engine.reset()
        stability.reset()
        distance = nil
        confidence = 0
        trend = .unknown
        rangeNote = nil
        viaBody = false
        objectWillChange.send()
    }

    private func zoomChanged(_ mm: Int?) {
        guard autoSwitchByZoom, let mm, let p = library.nearest(toMM: mm), p.id != library.activeID else { return }
        selectProfile(p.id)
    }

    // MARK: - Live loop (main thread)

    private func ingest(_ m: FocusReading) {
        if m.lost { engine.reset(); stability.reset() }
        if useNewEngine { ingestEngine(m) } else { ingestClassic(distance: m.distance, time: m.time) }
    }

    private func ingestEngine(_ m: FocusReading) {
        defer { lastTimestamp = m.time }
        let dt = min(max(m.time - (lastTimestamp ?? m.time), 0.001), 0.25)

        // Distance from the sensor plane, in diopters. nil if there is no usable reading.
        var z: Double?
        if let raw = m.distance, raw.isFinite {
            let metres = max(0.15, raw + offsetCm / 100.0)
            z = 1.0 / metres
            stability.add(time: m.time, inverse: 1.0 / metres, confidence: m.confidence)
        }

        // Settings that belong to the user flow straight into the engine. Nothing is overwritten.
        engine.params.tau = max(smoothing, 0.01)
        engine.params.stillTau = max(0.50, smoothing)
        engine.params.lead = predictiveFocus ? 0.10 : 0
        let map = focusMap
        let slope = engine.ready ? map.slope(atInverse: engine.x) : 0.5
        let ego = (useCameraMotion && z != nil) ? m.egoForwardSpeed * engine.x * engine.x : 0
        guard let out = engine.update(time: m.time, z: z, confidence: m.confidence, slope: slope, egoRate: ego) else {
            clearEstimate("Subject lost: holding focus.")     // nothing to show: never leave an old number up as if live
            return
        }

        // Outside the calibrated range the focus is a guess: no prediction, lower confidence, a note.
        let outside = map.isUsable ? map.outsideFraction(forInverse: out.smoothed) : 0
        engine.predictionEnabled = outside == 0
        publish(out, outside: outside, map: map, viaBody: m.viaBody)

        guard autofocusOn, let target = map.focus(forInverseDistance: out.target) else { return }
        if snapOnNextUpdate {
            snapOnNextUpdate = false
            // Start from where the lens really is if the camera tells us, else from the target.
            driver.jump(to: camera.reportedFocus ?? target)
            commandedFocus = driver.command
        }
        // A lost subject holds focus; it never wanders off on a stale prediction.
        if out.state == .lost { return }
        commandedFocus = driver.step(target: target, dt: dt, maxSpeed: maxSpeed, deadZone: deadZone)
        if abs(commandedFocus - lastSent) >= 0.0015 {
            camera.sendFocus(commandedFocus)
            lastSent = commandedFocus
        }
    }

    /// Only touches @Published values when the displayed result would actually change.
    private func publish(_ out: EngineOutput, outside: Double, map: FocusMap, viaBody body: Bool) {
        if out.state == .lost {                // no reading for 1.5 s: the number on screen would be stale
            clearEstimate("Subject lost: holding focus.")
            return
        }
        let shown = 1.0 / max(out.smoothed, 0.02)
        if let d = distance { if abs(d - shown) / shown > 0.01 { distance = shown } } else { distance = shown }

        let penalty = min(outside * 1.5, 0.6)
        let c = (out.state == .tracking ? out.confidence : out.confidence * 0.5) * (1 - penalty) * (body ? 0.8 : 1)
        if abs(c - lastShownConfidence) >= 0.05 { lastShownConfidence = c; confidence = c }
        // The motion word only changes once the new state has held for 0.4 s (it flickered in clip 1).
        if engine.trend != pendingTrend { pendingTrend = engine.trend; pendingTrendSince = lastTimestamp ?? 0 }
        if pendingTrend != trend, let now = lastTimestamp, now - pendingTrendSince >= 0.4 { trend = pendingTrend }
        if body != viaBody { viaBody = body }

        var note: String?
        if outside > FocusMap.extrapolationMargin {
            note = "Far outside your calibrated range: holding the end focus. Add a mark there."
        } else if outside > 0.03 {
            note = "Outside your calibrated range: focus is an extrapolation. Add a mark there."
        }   // "following the body" is on the status line already; not repeated here
        if note != rangeNote { rangeNote = note }
    }

    /// Clears the distance, confidence and trend so the screen never shows an old estimate as if it were live.
    /// (Focus itself holds at its last safe value; it does not move.)
    private func clearEstimate(_ note: String) {
        if distance != nil { distance = nil }
        if confidence != 0 { confidence = 0; lastShownConfidence = 0 }
        if trend != .unknown { trend = .unknown }
        if viaBody { viaBody = false }
        if rangeNote != note { rangeNote = note }
    }

    /// The previous live loop, unchanged: median-5 -> low-pass in 1/d -> map -> dead zone -> rate limit.
    private func ingestClassic(distance raw: Double?, time: TimeInterval) {
        defer { lastTimestamp = time }
        guard let raw else {            // no reading: hold the current focus
            missing += 1
            if missing > 15 { recent.removeAll() }
            return
        }
        missing = 0

        let dt = min(max(time - (lastTimestamp ?? time), 0.001), 0.25)
        let metres = max(0.15, raw + offsetCm / 100.0)

        // A median of the last 5 readings throws out one-frame spikes before the smoothing.
        recent.append(1.0 / metres)
        if recent.count > 5 { recent.removeFirst() }
        let x = recent.sorted()[recent.count / 2]

        if let f = filteredInverse {
            let alpha = 1.0 - exp(-dt / max(smoothing, 0.01))
            filteredInverse = f + alpha * (x - f)
        } else {
            filteredInverse = x
        }
        guard let filtered = filteredInverse else { return }

        let shown = 1.0 / filtered
        if let d = distance { if abs(d - shown) / shown > 0.01 { distance = shown } } else { distance = shown }
        stability.add(time: time, inverse: 1.0 / metres, confidence: 0.8)

        guard autofocusOn, let target = focusMap.focus(forInverseDistance: filtered) else { return }

        if snapOnNextUpdate {
            snapOnNextUpdate = false
            commandedFocus = camera.reportedFocus ?? target
            moving = false
        }
        let error = target - commandedFocus
        if moving || abs(error) > deadZone {
            moving = abs(error) > deadZone * 0.4
            let maxStep = maxSpeed * dt
            commandedFocus += max(-maxStep, min(maxStep, error))
        }

        if abs(commandedFocus - lastSent) >= 0.0015 {
            camera.sendFocus(commandedFocus)
            lastSent = commandedFocus
        }
    }

    // MARK: - Calibration

    /// Move the lens by hand from the app. Turns autofocus off so the two don't fight.
    func manualFocus(_ value: Double) {
        autofocusOn = false
        let safe = min(max(value.isFinite ? value : 0.5, 0), 1)
        commandedFocus = safe
        lastSent = safe
        driver.jump(to: safe)
        camera.sendFocus(safe)
    }

    /// What the wizard needs to know right now: is the reading steady and confident enough to record?
    func calibrationReading() -> StabilityMonitor.Reading {
        stability.assess(now: ProcessInfo.processInfo.systemUptime)
    }

    enum MarkResult: Equatable {
        case recorded(distance: Double)
        case rejected(String)
    }

    /// Records "the lens is sharp on the subject right now". With `requireSteady` (the guided
    /// wizard) the mark is refused unless the last second of readings was steady and confident, and
    /// the recorded distance is the median of that second rather than a single frame. Marks at other
    /// distances are never touched; a mark within 3 % of the same distance replaces it (a retry).
    @discardableResult
    func markSharp(focus: Double, confirmed: Double? = nil, requireSteady: Bool = false) -> MarkResult {
        let reading = calibrationReading()
        let d: Double
        var quality: Double?
        if reading.isGood, let steady = reading.distance {
            d = steady; quality = reading.confidence
        } else if requireSteady {
            return .rejected(reading.advice)
        } else if let current = distance {
            d = current
        } else {
            return .rejected("No subject found")
        }
        library.updateActive(subject: tracker.subject.rawValue) {
            $0.add(distance: d, focus: focus, confirmed: confirmed, quality: quality)
        }
        persist()
        return .recorded(distance: d)
    }

    func removePoint(_ id: UUID) {
        library.updateActive(subject: tracker.subject.rawValue) { $0.remove(id: id) }
        persist()
    }

    func resetCalibration() {
        library.updateActive(subject: tracker.subject.rawValue) { $0.removeAll() }
        persist()
        autofocusOn = false
    }

    // MARK: - Backup

    /// Every lens setup and mark, as text you can paste somewhere safe.
    func backupJSON() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(library)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
    }

    /// Replaces everything with a backup made by `backupJSON()`. Returns false if the text isn't one.
    @discardableResult
    func restore(fromJSON text: String) -> Bool {
        guard let data = text.data(using: .utf8),
              let restored = try? JSONDecoder().decode(ProfileLibrary.self, from: data),
              !restored.profiles.isEmpty,
              restored.profiles.contains(where: { $0.id == restored.activeID }) else { return false }
        autofocusOn = false
        library = restored
        persist()
        return true
    }

    // MARK: - Lens setups

    func selectProfile(_ id: UUID) {
        guard library.profiles.contains(where: { $0.id == id }) else { return }
        library.activeID = id
        persist()
    }

    func addProfile(name: String, focalLengthMM: Int?) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        library.add(name: trimmed.isEmpty ? "Setup \(library.profiles.count + 1)" : trimmed,
                    focalLengthMM: focalLengthMM)
        persist()
    }

    /// Ready-made setups for the Panasonic Lumix G Vario 7-14mm f/4 (focal lengths 7, 10 and 14 mm).
    func addPanasonic7to14Presets() {
        for mm in [7, 10, 14] where !library.profiles.contains(where: { $0.name == "7-14mm @ \(mm)" }) {
            library.add(name: "7-14mm @ \(mm)", focalLengthMM: mm)
        }
        persist()
    }

    func deleteActiveProfile() {
        library.removeActive()
        persist()
    }

    func renameActiveProfile(_ name: String) {
        library.renameActive(name)
        persist()
    }

    func setActiveFocalLength(_ mm: Int?) {
        library.setActiveFocalLength(mm)
        persist()
    }

    func duplicateActiveProfile() {
        library.duplicateActive()
        persist()
    }

    /// Every change to presets and marks goes through here, so nothing waits for a "Save" button.
    private func persist() {
        ProfileStore.save(library)
        lastSaved = Date()
    }
}

enum Settings {
    static func load(_ key: String, default value: Double) -> Double {
        UserDefaults.standard.object(forKey: "settings.\(key)") as? Double ?? value
    }
    static func save(_ key: String, _ value: Double) {
        UserDefaults.standard.set(value, forKey: "settings.\(key)")
    }
}
