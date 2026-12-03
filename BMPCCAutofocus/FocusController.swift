import Foundation
import Combine
import UIKit
import AVFoundation
import Vision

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
        didSet {
            if autofocusOn { snapOnNextUpdate = true }
            if autofocusOn != oldValue {
                afSwitched()                 // may start the automatic log first, so "AF on" is in it
                flight.event(autofocusOn ? "AF on" : "AF off", afOn: autofocusOn)
            }
        }
    }

    /// Records a flight log by itself whenever AF is on (field, 1 Dec: logs kept being forgotten). On by default.
    @Published var autoFlightLog: Bool = UserDefaults.standard.object(forKey: "settings.autoFlightLog") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoFlightLog, forKey: "settings.autoFlightLog") }
    }
    private var flightAutoStarted = false
    private var flightUserStopped = false
    private var afOffSince: TimeInterval?
    private var flightSetup = ""
    /// An automatic log ends this long after AF was switched off (a pause between takes keeps one file).
    static let autoLogStopAfter: TimeInterval = 60

    enum AutoLogAction: Equatable { case nothing, start, stop, restart }

    /// What the automatic flight log should do now. Pure, so it is unit-tested. A recording the user
    /// started by hand is never touched; one the user stopped stays stopped until AF is next switched on.
    static func autoLogAction(enabled: Bool, afOn: Bool, recording: Bool, autoStarted: Bool,
                              userStopped: Bool, afOffFor: TimeInterval?, setupChanged: Bool) -> AutoLogAction {
        if recording {
            guard autoStarted else { return .nothing }
            if !afOn, let off = afOffFor, off >= autoLogStopAfter { return .stop }
            if afOn, setupChanged { return .restart }       // one setup per file, so a replay stays exact
            return .nothing
        }
        return enabled && afOn && !userStopped ? .start : .nothing
    }

    /// The setup a log's header describes (preset, mode, curve, offset, engine). A change starts a new file.
    private func flightSetupSignature() -> String {
        let pts = focusMapForFocusing.points.map { String(format: "%.4f:%.5f", $0.distance, $0.focus) }.joined(separator: ",")
        return "\(library.activeID)|\(tracker.subject.rawValue)|\(pts)|\(offsetCm)|\(String(describing: activeProfile.shallow))|\(smoothing)|\(tracker.person.rawValue)"
    }

    private func afSwitched() {
        let now = ProcessInfo.processInfo.systemUptime
        if autofocusOn { afOffSince = nil; flightUserStopped = false } else { afOffSince = now }
        applyAutoLog(checkSetup: autofocusOn)
    }

    /// Runs on every reading (cheap) and when AF is switched.
    private func applyAutoLog(checkSetup: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let changed = checkSetup && flight.isRecording && flightAutoStarted && flightSetupSignature() != flightSetup
        switch Self.autoLogAction(enabled: autoFlightLog, afOn: autofocusOn, recording: flight.isRecording,
                                  autoStarted: flightAutoStarted, userStopped: flightUserStopped,
                                  afOffFor: afOffSince.map { now - $0 }, setupChanged: changed) {
        case .nothing: break
        case .start: startFlightLog(auto: true)
        case .stop: stopFlightLog(byUser: false)
        case .restart: stopFlightLog(byUser: false); startFlightLog(auto: true)
        }
    }
    /// Flight log of the whole pipeline (Diagnostics, or the record button). Off unless started.
    let flight = FlightRecorder()
    @Published private(set) var library: ProfileLibrary
    /// Set when the camera connects for the first time this run, or comes back after being away long
    /// enough to have been switched off. AF is paused and the main screen offers a quick focus check.
    @Published var needsFocusCheck = false
    private var disconnectedAt: TimeInterval?
    private var hasConnectedThisRun = false
    /// When the current connection started, and whether it counted as a (re)start that needs a focus check.
    /// Kept so a preset that becomes active just AFTER connecting (switched by the reported focal length, or
    /// picked by hand) is still checked. Field, 1 Dec: the prompt stopped appearing because the check only
    /// looked at whichever preset happened to be active at the moment of connection.
    private var connectedAt: TimeInterval?
    private var connectionWasRestart = false
    private var askedThisConnection: Set<UUID> = []
    /// This mode's own saved marks on the active preset (what Calibrate lists and edits).
    var focusMap: FocusMap { library.active.map(for: tracker.subject.rawValue) }

    /// Learned from any preset that has Face AND Body marks (see BodyFromFace): how this person's body
    /// reading relates to their face reading. Lens-independent, so every lens benefits. Recomputed whenever
    /// marks or the offset change; nil until a Body calibration exists on some lens.
    @Published private(set) var bodyRatio: BodyRatio?

    /// Body mode on a lens with Face marks but fewer than 2 Body marks: a Body curve worked out from this
    /// lens's Face marks and `bodyRatio`. nil otherwise. Never saved; real Body marks always win.
    var derivedBodyCurve: FocusMap? {
        guard tracker.subject == .body, !focusMap.consistent.isUsable, let r = bodyRatio else { return nil }
        let face = activeProfile.map(for: "face").consistent
        guard face.isUsable else { return nil }
        let curve = BodyFromFace.derivedBodyMap(face: face, ratio: r.ratio, offsetM: offsetCm / 100.0)
        return curve.isUsable ? curve : nil
    }

    /// The curve the live loop uses for the current mode: this mode's marks, or the derived Body curve.
    /// Decides whether AF is allowed, the safe focus range, Re-sync and the flight log's marks.
    /// The marks as autofocus reads them: at their tape distances when every mark has one (the default, so the
    /// face used for calibrating doesn't matter), otherwise at the phone's readings as saved.
    var markBasis: FocusMap {
        guard marksFollowTape, let tape = focusMap.atTapeDistances else { return focusMap }
        return tape
    }
    var marksUseTape: Bool { marksFollowTape && focusMap.atTapeDistances != nil }
    /// Settings: marks follow the tape measure (default on). Off = the phone's readings at the time, as before.
    @Published var marksFollowTape: Bool = UserDefaults.standard.object(forKey: "settings.marksFollowTape") as? Bool ?? true {
        didSet { UserDefaults.standard.set(marksFollowTape, forKey: "settings.marksFollowTape"); engine.reset() }
    }

    var focusCurve: FocusMap {
        let marks = markBasis.consistent      // a mark that contradicts the others is left out (and flagged)
        return marks.isUsable ? marks : (derivedBodyCurve ?? marks)
    }

    /// Marks of the current mode that autofocus is ignoring because they contradict the others.
    var ignoredMarks: [FocusPoint] {
        let bad = markBasis.inconsistentIDs
        return focusMap.points.filter { bad.contains($0.id) }
    }

    /// One line for the screen when a mark is being ignored; nil otherwise.
    var ignoredMarkNote: String? {
        guard let p = ignoredMarks.first else { return nil }
        let at = p.confirmed ?? p.distance
        return String(format: "Your %.2f m mark (focus %.3f) doesn't fit your other marks, so autofocus is ignoring it. Mark it again using the slider in the app.", at, p.focus)
    }

    /// Why a new mark is refused when it contradicts existing marks. Pure, unit-tested.
    static func contradictionAdvice(newAt: Double, newFocus: Double, other: FocusPoint) -> String {
        let otherAt = other.confirmed ?? other.distance
        let nearer = newAt < otherAt
        return String(format: "Not saved: this doesn't fit your %.2f m mark. A %@ subject can't need a %@ focus (this %.3f, that one %.3f). "
                      + "If you turned the lens ring or focused with the camera, the app can't see it: focus with the slider here. "
                      + "If the %.2f m mark is the wrong one, delete it in Calibrate and mark it again.",
                      otherAt, nearer ? "nearer" : "further", nearer ? "further" : "nearer", newFocus, other.focus, otherAt)
    }

    /// One line for the UI when the Body curve is borrowed from the Face marks; nil otherwise.
    var derivedBodyNote: String? {
        // Where it was learned is kept in the flight log, not on screen.
        guard derivedBodyCurve != nil else { return nil }
        return "Ready: Body uses your Face marks. Add Body marks only if far shots look soft."
    }

    /// The curve the live loop focuses with: `focusCurve` plus, when enabled, the lens's closest
    /// focus as a fixed near point, so nearer than the nearest mark it heads for the lens's real limit
    /// instead of guessing.
    var focusMapForFocusing: FocusMap {
        let p = library.active
        let marks = focusCurve
        guard p.anchorEnabled, let closest = p.effectiveClosestFocus else { return marks }
        return marks.anchoredNear(at: closest)
    }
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

    /// Solo Body calibration: Body marks learned from the Face calibration while one person walks
    /// about on their own. nil when not running.
    struct BodyLearning: Equatable {
        /// Marks 1-3 sit inside the Face calibration. Mark 4 is further back than the furthest Face mark:
        /// Body is used at longer distances than Face, so it needs reach that Face cannot give directly.
        static let target = 4
        var targets: [Double] = []          // where to stand for each mark (phone readings, metres)
        var learned: [Double] = []
        /// The last saved mark: (face distance, body distance). Mark 4 measures how far you moved from
        /// here by the change in body size, because a face that far away may be too small to detect.
        var anchorFace: Double?
        var anchorBody: Double?
        var message = "Stand facing the camera with your shoulders in view, and hold still."
        var done = false
        var onSpot = false
    }
    @Published private(set) var bodyLearning: BodyLearning?

    // MARK: Face scan (one button, voice-guided): measure the face of whoever you film, adult or child

    /// A person whose face was scanned: their real face width, so the phone reads them at the true distance.
    struct ScannedPerson: Codable, Equatable, Identifiable {
        var id = UUID()
        var name: String
        var widthCm: Double
        /// Face prints for recognising them (archived Vision feature prints): a few from the selfie, more learned
        /// while filming them. Optional so lists saved before recognition still load.
        var prints: [Data]? = nil
    }
    /// The guided scan, one window that moves itself on: selfie (front depth camera) -> name -> done, with an
    /// optional check at a distance. Phones without the front depth camera measure at a distance instead.
    enum FaceScanPhase: Equatable { case selfie, distance, name, done }
    struct FaceScan: Equatable {
        var phase: FaceScanPhase = .selfie
        var tapeM: Double
        var message: String
        var holdStart: TimeInterval?
        var widthCm: Double?          // the measured width (selfie, or distance on phones without the depth camera)
        var name = ""
        var savedID: UUID?            // the person saved by this scan
        var checkWidthCm: Double?     // the optional check at a distance
        var done: Bool { phase == .done }
    }
    private var selfieWidths: [(t: TimeInterval, w: Double)] = []
    private var selfiePrints: [Data] = []
    private var lastLearnedPrint: TimeInterval = 0
    static let maxLearnedPrints = 24

    static func archive(_ p: VNFeaturePrintObservation) -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: p, requiringSecureCoding: true)
    }
    static func unarchive(_ d: Data) -> VNFeaturePrintObservation? {
        try? NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: d)
    }

    /// Hand the tracker everyone it may recognise (watch only: it shows and logs "looks like", nothing more).
    private func pushKnownFaces() {
        tracker.setKnownFaces(people.compactMap { p in
            let prints = (p.prints ?? []).compactMap(Self.unarchive)
            return prints.isEmpty ? nil : DepthTracker.KnownFace(id: p.id, name: p.name, prints: prints)
        })
    }

    /// Learn the selected person's face from the camera while filming them: only when theirs is the only face in
    /// view, at most every 3 s, up to `maxLearnedPrints`. These rear-camera prints match filming conditions far
    /// better than the close-up selfie ones.
    private func learnFace(_ print: VNFeaturePrintObservation, faces: Int) {
        let now = ProcessInfo.processInfo.systemUptime
        guard autofocusOn, faces == 1, let id = activePersonID, now - lastLearnedPrint >= 3,
              let i = people.firstIndex(where: { $0.id == id }), (people[i].prints?.count ?? 0) < Self.maxLearnedPrints,
              let d = Self.archive(print) else { return }
        lastLearnedPrint = now
        people[i].prints = (people[i].prints ?? []) + [d]
    }
    @Published private(set) var faceScan: FaceScan?
    @Published var people: [ScannedPerson] = FocusController.loadPeople() {
        didSet {
            if let d = try? JSONEncoder().encode(people) { UserDefaults.standard.set(d, forKey: "settings.people") }
            pushKnownFaces()
        }
    }
    @Published private(set) var activePersonID: UUID? =
        UserDefaults.standard.string(forKey: "settings.activePerson").flatMap(UUID.init(uuidString:))
    static func loadPeople() -> [ScannedPerson] {
        guard let d = UserDefaults.standard.data(forKey: "settings.people"),
              let p = try? JSONDecoder().decode([ScannedPerson].self, from: d) else { return [] }
        return p
    }

    /// New in this version. Keys are new; existing saved settings are not touched.
    /// Anticipate subject motion by about 0.1 s (always corrected by the next reading).
    @Published var predictiveFocus: Bool = UserDefaults.standard.object(forKey: "settings.predictiveFocus") as? Bool ?? true {
        didSet { UserDefaults.standard.set(predictiveFocus, forKey: "settings.predictiveFocus") }
    }
    /// false = the previous filter (median + low-pass), as a fallback.
    @Published var useNewEngine: Bool = UserDefaults.standard.object(forKey: "settings.useNewEngine") as? Bool ?? true {
        didSet { UserDefaults.standard.set(useNewEngine, forKey: "settings.useNewEngine"); engine.reset(); filteredInverse = nil }
    }
    /// Auto-sync: correct the focus scale from what the lens itself reports (only for marks saved with a
    /// lens report). On by default; it does nothing for lenses that report nothing.
    /// EXPERIMENTAL, off by default: in the first field test (30 Nov 2026) it pulled a correctly re-synced
    /// Sigma out of focus, so the lens report is not yet trusted. New key so earlier "on" is not carried over.
    @Published var autoSync: Bool = UserDefaults.standard.object(forKey: "settings.autoSyncLens.v2") as? Bool ?? false {
        didSet { UserDefaults.standard.set(autoSync, forKey: "settings.autoSyncLens.v2"); clearSync() }
    }
    /// The slide currently being corrected (added to every focus command). 0 when not in use.
    @Published private(set) var syncOffset: Double = 0
    @Published private(set) var syncEstimates: Int = 0
    private var syncSamples: [Double] = []
    private var lastSyncSampleAt: TimeInterval = 0
    private var lastSendChangeAt: TimeInterval = 0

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
    /// Changing the offset also shifts every saved mark by the same amount, so existing calibrations keep
    /// focusing exactly as before (a mark stores phone reading + offset). Nothing needs redoing.
    @Published var offsetCm: Double = Settings.load("offsetCm", default: 0) {
        didSet {
            Settings.save("offsetCm", offsetCm)
            let delta = (offsetCm - oldValue) / 100.0
            if delta != 0, delta.isFinite {
                library.shiftAllMarks(by: delta)
                persist()
                engine.reset()
                stability.reset()
            }
        }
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
    private var learnBody = StabilityMonitor()
    private var learnFace = StabilityMonitor()
    private var learnPauseUntil: TimeInterval = 0
    private let speech = AVSpeechSynthesizer()
    private var guideFace: Double?          // smoothed face distance for spoken directions
    private var holdStart: TimeInterval?    // when the person arrived on the spot (3 s countdown)
    private var lastDirectionAt: TimeInterval = -100   // last spoken "step forward/back"
    private static let holdSeconds = 3.0
    private static let directionGap = 2.5   // quiet time to move AFTER a sentence finishes, before the next one
    private var lastSpeakingAt: TimeInterval = -100   // last moment the voice was still talking
    /// True when the voice has finished and you have had time to act on it.
    private func voiceIsFree(_ now: TimeInterval) -> Bool {
        if speech.isSpeaking { lastSpeakingAt = now; return false }
        return now - lastSpeakingAt >= Self.directionGap
    }
    private var pendingTrend: MotionTrend = .unknown
    private var pendingTrendSince: TimeInterval = 0

    /// Heat or battery problems worth telling the user about.
    @Published private(set) var warning: String?

    private var cancellables = Set<AnyCancellable>()

    init() {
        library = ProfileStore.load()
        tracker.onMeasurement = { [weak self] m in self?.ingest(m) }
        tracker.onWidthChanged = { [weak self] subject, old, new in self?.widthChanged(subject: subject, from: old, to: new) }
        tracker.onFacePrint = { [weak self] print, faces in self?.learnFace(print, faces: faces) }
        pushKnownFaces()
        refreshBodyRatio()
        camera.$reportedZoomMM
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mm in self?.zoomChanged(mm) }
            .store(in: &cancellables)
        camera.$state
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in self?.cameraStateChanged(state) }
            .store(in: &cancellables)
        camera.$reportedLensType
            .receive(on: DispatchQueue.main)
            .sink { [weak self] name in
                guard let self, let name, self.camera.state == .connected,
                      self.library.active.lensType == nil else { return }
                self.library.recordActiveLensTypeIfUnset(name)
                self.persist()
            }
            .store(in: &cancellables)
        camera.$reportedLensDistance
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.sampleSync() }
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
        if tracker.subject != .body { stopBodyLearning() }
        objectWillChange.send()
    }

    private func zoomChanged(_ mm: Int?) {
        guard autoSwitchByZoom, let mm, let p = library.nearest(toMM: mm, preferring: library.activeID),
              p.id != library.activeID else { return }
        selectProfile(p.id)
    }

    // MARK: - Live loop (main thread)

    private func ingest(_ m: FocusReading) {
        applyAutoLog()
        if m.lost { engine.reset(); stability.reset() }
        if bodyLearning != nil { learnStep(m) }
        if faceScan != nil { faceScanStep(m) }
        if useNewEngine { ingestEngine(m) } else {
            ingestClassic(distance: m.distance, time: m.time)
            if flight.isRecording {
                flight.log(FlightRow(t: 0, rawM: m.distance.map { $0 + offsetCm / 100.0 }, confidence: m.confidence,
                                     viaBody: m.viaBody, lost: m.lost, engineState: "classic",
                                     commanded: commandedFocus, afOn: autofocusOn, status: tracker.status), at: m.time)
            }
        }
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
        let ingestedAt = ProcessInfo.processInfo.systemUptime
        engine.params = Self.engineParams(smoothing: smoothing, predictive: predictiveFocus,
                                          shallow: activeProfile.shallow,
                                          closest: activeProfile.anchorEnabled ? activeProfile.effectiveClosestFocus : nil)
        let map = focusMapForFocusing
        let slope = engine.ready ? map.slope(atInverse: engine.x) : 0.5
        let ego = (useCameraMotion && z != nil) ? m.egoForwardSpeed * engine.x * engine.x : 0
        guard let out = engine.update(time: m.time, z: z, confidence: m.confidence, slope: slope, egoRate: ego) else {
            clearEstimate("Subject lost: holding focus.")     // nothing to show: never leave an old number up as if live
            logFlight(m, ingestedAt: ingestedAt, out: nil, mapFocus: nil, sent: false)
            return
        }

        // Outside the calibrated range the focus is a guess: no prediction, lower confidence, a note.
        let outside = map.isUsable ? map.outsideFraction(forInverse: out.smoothed) : 0
        engine.predictionEnabled = outside == 0
        publish(out, outside: outside, map: map, viaBody: m.viaBody)

        sampleSync()
        guard autofocusOn, let mapTarget = map.focus(forInverseDistance: out.target) else {
            logFlight(m, ingestedAt: ingestedAt, out: out, mapFocus: map.focus(forInverseDistance: out.target), sent: false)
            return
        }
        let range = Self.safeFocusRange(marks: focusCurve, anchorOn: activeProfile.anchorEnabled)
        let target = min(max(mapTarget + (autoSync ? syncOffset : 0), range.lowerBound), range.upperBound)
        if snapOnNextUpdate {
            snapOnNextUpdate = false
            // Start from where the lens really is if the camera tells us, else from the target.
            driver.jump(to: camera.reportedFocus ?? target)
            commandedFocus = driver.command
        }
        // A lost subject holds focus; it never wanders off on a stale prediction.
        if out.state == .lost {
            record(m, ingestedAt: ingestedAt, out: out, sent: false)
            logFlight(m, ingestedAt: ingestedAt, out: out, mapFocus: mapTarget, sent: false)
            return
        }
        commandedFocus = driver.step(target: target, dt: dt, maxSpeed: maxSpeed, deadZone: deadZone)
        var sent = false
        if abs(commandedFocus - lastSent) >= 0.0015 {
            camera.sendFocus(commandedFocus)
            lastSent = commandedFocus
            lastSendChangeAt = ProcessInfo.processInfo.systemUptime
            sent = true
        }
        record(m, ingestedAt: ingestedAt, out: out, sent: sent)
        logFlight(m, ingestedAt: ingestedAt, out: out, mapFocus: mapTarget, sent: sent)
    }

    // MARK: - Flight log

    /// One row per reading while the flight recorder is on. Cheap when it is off.
    private func logFlight(_ m: FocusReading, ingestedAt: TimeInterval, out: EngineOutput?, mapFocus: Double?, sent: Bool) {
        guard flight.isRecording else { return }
        func metres(_ inverse: Double?) -> Double? { inverse.flatMap { $0 > 0 ? 1.0 / $0 : nil } }
        var row = FlightRow(t: 0)
        row.detectMs = m.detectedAt > 0 ? (m.detectedAt - m.time) * 1000 : nil
        row.handoffMs = m.detectedAt > 0 ? (ingestedAt - m.detectedAt) * 1000 : nil
        row.rawM = m.distance.map { max(0.15, $0 + offsetCm / 100.0) }
        row.confidence = m.confidence
        row.viaBody = m.viaBody
        row.lost = m.lost
        row.engineState = out?.state.rawValue
        row.smoothedM = metres(out?.smoothed)
        row.targetM = metres(out?.target)
        row.speedMS = engine.ready ? engine.radialSpeed : nil
        row.tau = engine.lastTau
        row.mapFocus = mapFocus
        row.commanded = commandedFocus
        row.sent = sent
        row.afOn = autofocusOn
        row.lensFocus = camera.reportedFocus
        row.lensDistanceM = lensReportedMetres.map { $0.isFinite ? $0 : 1000 }
        row.bluetoothMs = camera.writeRoundTrips.last.map { $0 * 1000 }
        row.faceWidthPx = m.diag.faceWidthPx
        row.yaw = m.diag.yaw
        row.pitch = m.diag.pitch
        row.who = m.diag.who
        row.whoDist = m.diag.whoDist
        row.whoNext = m.diag.whoNext
        row.faces = tracker.subject == .face ? m.diag.faces : nil
        row.bodyM = m.diag.bodyM
        row.check = m.diag.check ?? ""
        // What went over the air and what the camera said back, apart from `commanded` and `sent` above.
        row.txFocus = camera.lastWrittenFocus
        row.txAt = camera.lastWrittenAt > 0 ? camera.lastWrittenAt : nil
        row.txAckMs = camera.lastWriteAck.map { $0 * 1000 }
        row.lensFocusAt = camera.reportedFocusChangedAt > 0 ? camera.reportedFocusChangedAt : nil
        row.lensDistanceRaw = camera.reportedLensDistance
        row.lensDistanceAt = camera.lensDistanceChangedAt > 0 ? camera.lensDistanceChangedAt : nil
        row.status = tracker.status
        flight.log(row, at: m.time)
    }

    /// The setup at the start of a log: everything needed to read or replay it later.
    func flightHeader() -> [String] {
        // Built line by line: one big array literal of interpolated strings is slow for the compiler.
        let p = activeProfile
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let focal: String = p.focalLengthMM.map { "\($0)" } ?? "?"
        let lensName: String = p.lensType ?? camera.reportedLensType ?? "?"
        var shallowText = "off"
        if let sh = p.shallow {
            shallowText = String(format: "on=%@ settle=%.2f prediction=%.0fms fade=%@",
                                 sh.enabled ? "yes" : "no", sh.settle, sh.predictionMs,
                                 sh.fadePredictionWhenSlowing ? "yes" : "no")
        }
        var closestText = "not set"
        if let c = p.effectiveClosestFocus { closestText = String(format: "%.2f m", c) }
        var lines: [String] = []
        lines.append("BMPCC Autofocus flight log")
        lines.append("started: " + ISO8601DateFormatter().string(from: Date()))
        lines.append("app: \(version) (\(build))")
        lines.append("phone: \(Self.deviceModel()), LiDAR: \(tracker.hasLiDAR)")
        lines.append("preset: \(p.name), focal: \(focal) mm, lens reported: \(lensName)")
        lines.append("mode: \(tracker.subject.rawValue), person: \(tracker.person.rawValue), width: \(tracker.assumedWidthCm) cm")
        lines.append(String(format: "offset: %.1f cm, smoothing: %.2f s, max speed: %.2f/s, dead zone: %.4f",
                            offsetCm, smoothing, maxSpeed, deadZone))
        lines.append("predictive: \(predictiveFocus), new engine: \(useNewEngine), camera motion: \(useCameraMotion), auto-sync: \(autoSync)")
        lines.append("shallow: " + shallowText)
        lines.append("closest focus: \(closestText), anchor: \(p.anchorEnabled)")
        let curve = focusCurve
        for bad in ignoredMarks {
            lines.append(String(format: "ignored mark (contradicts the others): %.3f m -> %.4f", bad.distance, bad.focus))
        }
        let range = Self.safeFocusRange(marks: curve, anchorOn: p.anchorEnabled)
        lines.append(String(format: "safe focus range: %.3f-%.3f", range.lowerBound, range.upperBound))
        if let r = bodyRatio {
            lines.append(String(format: "body ratio: %.4f from %@ (%d of %d marks, spread %.3f)%@", r.ratio,
                                r.sources.joined(separator: " + "), r.samples, r.checked, r.spread,
                                derivedBodyCurve != nil ? ", body curve derived from face marks" : ""))
        }
        let marks = curve.points.sorted { $0.distance < $1.distance }.map { pt -> String in
            var s = String(format: "%.3f m -> %.4f", pt.distance, pt.focus)
            if let c = pt.confirmed { s += String(format: " (tape %.2f)", c) }
            if let l = pt.lensReported { s += String(format: " lens %.3f", l) }
            return s
        }
        lines.append("marks (\(tracker.subject.rawValue)): " + (marks.isEmpty ? "none" : marks.joined(separator: "; ")))
        lines.append(marksUseTape ? "marks placed at their tape distances (readings at the time not used)"
                                  : "marks placed at the phone's readings when saved")
        lines.append("columns: times in ms on the frame clock; raw_m includes the offset; focus values 0-1")
        lines.append("focus columns: commanded = driver output; sent = queued for Bluetooth on this row (a newer value can replace it); "
                     + "tx_focus = packet actually written, tx_t_s = when (log clock), tx_ack_ms = its round trip (blank in flight); "
                     + "lens_focus, lens_dist_raw/lens_dist_m = what the camera reported, *_t_s = when it last changed")
        return lines
    }

    func startFlightLog(auto: Bool = false) {
        flight.start(header: flightHeader() + [auto ? "started automatically (AF on)" : "started by hand"])
        guard flight.isRecording else { return }
        flightAutoStarted = auto
        flightUserStopped = false
        flightSetup = flightSetupSignature()
        flight.event(auto ? "recording started (auto)" : "recording started", afOn: autofocusOn)
    }
    func stopFlightLog(byUser: Bool = true) {
        guard flight.isRecording else { return }
        flight.event("recording stopped", afOn: autofocusOn)
        flight.stop()
        if byUser && flightAutoStarted { flightUserStopped = true }
        flightAutoStarted = false
    }
    /// A user mark in the log (for example the clap, or the start of a move).
    func markFlight(_ text: String = "mark") { flight.event(text, kind: "mark", afOn: autofocusOn) }

    static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    /// The engine settings for the active lens: standard (unchanged), or Shallow Focus Mode when it is on
    /// for this preset. Pure, so it is unit-tested.
    static func engineParams(smoothing: Double, predictive: Bool, shallow: ShallowFocusSettings?,
                             closest: Double?) -> EngineParams {
        var p = EngineParams()
        p.tau = max(smoothing, 0.01)
        if let s = shallow, s.enabled {
            p.stillTau = max(s.settle, smoothing)
            p.lead = predictive ? s.predictionMs / 1000.0 : 0
            p.fadeLeadWithMotion = s.fadePredictionWhenSlowing
            p.maxTargetInverse = closest.flatMap { $0 > 0.05 ? 1.0 / $0 : nil }
        } else {
            p.stillTau = max(0.50, smoothing)
            p.lead = predictive ? 0.10 : 0
        }
        return p
    }

    var shallowActive: Bool { activeProfile.shallow?.enabled == true }

    func setShallow(_ settings: ShallowFocusSettings) {
        library.setActiveShallow(settings)
        persist()
    }

    // MARK: - Diagnostics (where the delay is)

    struct Diagnostics {
        var readingsPerSecond: Double?
        var detectMs: Double?          // frame captured -> detection finished (Vision)
        var handoffMs: Double?         // detection finished -> focus engine (main thread)
        var processMs: Double?         // focus engine -> focus command handed to Bluetooth
        var bluetoothMs: Double?       // Bluetooth write -> camera acknowledged
        var commandIntervalMs: Double? // time between focus commands
        var lastRecoveryMs: Double?    // last time tracking was lost: how long until it came back
        var confidence: Double = 0
        var distance: Double?          // measured (filtered), metres
        var predicted: Double?         // where the prediction aims, metres
        var speed: Double?             // metres per second, + = moving away
        var state = "—"
        var shallow = false
    }

    private struct Sample { var frame = 0.0; var detected = 0.0; var ingested = 0.0; var commanded: Double? }
    private var samples: [Sample] = []
    private var lostSince: TimeInterval?
    private var lastRecovery: TimeInterval?
    private var lastOut: EngineOutput?

    private func record(_ m: FocusReading, ingestedAt: TimeInterval, out: EngineOutput, sent: Bool) {
        samples.append(Sample(frame: m.time, detected: m.detectedAt, ingested: ingestedAt,
                              commanded: sent ? ProcessInfo.processInfo.systemUptime : nil))
        if samples.count > 90 { samples.removeFirst() }
        lastOut = out
        if out.state == .tracking {
            if let since = lostSince { lastRecovery = m.time - since; lostSince = nil }
        } else if lostSince == nil {
            lostSince = m.time
        }
    }

    /// Medians over the last few seconds. Only what software can measure: the lens motor and the adapter
    /// are not visible to the app (use the lens step test for those).
    func diagnostics() -> Diagnostics {
        func median(_ v: [Double]) -> Double? { v.isEmpty ? nil : StabilityMonitor.median(v) * 1000 }
        var d = Diagnostics()
        if let first = samples.first, let last = samples.last, last.frame > first.frame, samples.count > 5 {
            d.readingsPerSecond = Double(samples.count - 1) / (last.frame - first.frame)
        }
        d.detectMs = median(samples.filter { $0.detected > 0 }.map { $0.detected - $0.frame })
        d.handoffMs = median(samples.filter { $0.detected > 0 }.map { $0.ingested - $0.detected })
        d.processMs = median(samples.compactMap { s in s.commanded.map { $0 - s.ingested } })
        d.bluetoothMs = median(camera.writeRoundTrips)
        let cmds = samples.compactMap(\.commanded)
        d.commandIntervalMs = cmds.count > 2 ? median(zip(cmds.dropFirst(), cmds).map { pair in pair.0 - pair.1 }) : nil
        d.lastRecoveryMs = lastRecovery.map { $0 * 1000 }
        if let o = lastOut {
            d.confidence = o.confidence
            d.distance = 1.0 / max(o.smoothed, 0.02)
            d.predicted = 1.0 / max(o.target, 0.02)
            d.speed = engine.ready ? engine.radialSpeed : nil
            d.state = o.state.rawValue
        }
        d.shallow = shallowActive
        return d
    }

    // MARK: - Lens step test (the part software cannot measure)

    /// Flashes on screen at the moment each step command is sent.
    @Published private(set) var stepFlash = false
    @Published private(set) var stepTestRunning = false

    /// Jumps the focus between two positions 3 times, 2 s apart, flashing the screen at each command.
    /// Film the phone screen and the camera's monitor together (or screen-record the phone while the camera
    /// records): the frames between the flash and the picture changing are the command-to-lens delay,
    /// Bluetooth, adapter and motor included. Turns autofocus off, like any manual focus move.
    func runLensStepTest() {
        guard camera.state == .connected, !stepTestRunning else { return }
        stepTestRunning = true
        let base = min(max(commandedFocus, 0.15), 0.85)
        let values = [base + 0.1, base - 0.1, base + 0.1, base - 0.1, base + 0.1, base]
        for (i, v) in values.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + Double(i) * 2.0) { [weak self] in
                guard let self else { return }
                self.manualFocus(v)
                self.flight.event(String(format: "step test command %d: %.4f", i + 1, v), afOn: self.autofocusOn)
                self.stepFlash = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { self.stepFlash = false }
                if i == values.count - 1 { self.stepTestRunning = false }
            }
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

        guard autofocusOn, let target = focusCurve.focus(forInverseDistance: filtered) else { return }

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
        lastSendChangeAt = ProcessInfo.processInfo.systemUptime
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
    /// The face width that makes the phone read `tapeM` for a face it now reads at `readingM` (both camera
    /// distances incl. the offset). Nil when the numbers can't be right. Pure, unit-tested.
    static func measuredWidth(current: Double, tapeM: Double, readingM: Double, offsetM: Double) -> Double? {
        let phoneTrue = tapeM - offsetM, phoneRead = readingM - offsetM
        guard current > 0, phoneTrue > 0.2, phoneRead > 0.2 else { return nil }
        let ratio = phoneTrue / phoneRead
        guard (0.6...1.6).contains(ratio) else { return nil }
        return current * ratio
    }

    /// Measure the face in front of the phone: the person stands at `tapeM` on the tape (from the camera's sensor)
    /// and looks at the phone; the width is set so the phone reads exactly that. Works for anyone, adult or child.
    /// The width is stored as the person's real width (Adult setting), so the Adult/Child choice can't skew it.
    func measureFaceWidth(tapeM: Double, apply: Bool = true) -> (ok: Bool, message: String, widthCm: Double?) {
        guard tracker.subject == .face else { return (false, "Switch to Face mode first.", nil) }
        let reading = calibrationReading()
        guard reading.isGood, let steady = reading.distance else { return (false, reading.advice, nil) }
        let old = tracker.assumedWidthCm * tracker.person.scale(for: .face)        // the width in use now
        guard let new = Self.measuredWidth(current: old, tapeM: tapeM, readingM: steady, offsetM: offsetCm / 100.0) else {
            return (false, String(format: "The phone reads %.2f m, too far from %.2f m to be the same face. Check the distance and that they look at the phone.", steady, tapeM), nil)
        }
        let range = Subject.face.widthRange
        let width = min(max(new, range.lowerBound), range.upperBound)
        guard abs(width - new) < 0.05 else {
            return (false, String(format: "That face measured %.1f cm, outside what a face can be. Check the tape distance and try again.", new), nil)
        }
        if apply { applyFaceWidth(width) }
        flight.event(String(format: "face scanned at tape %.2f m: read %.3f m, width %.1f -> %.1f cm", tapeM, steady, old, width), afOn: autofocusOn)
        return (true, String(format: "Face width %.1f cm. The phone now reads this face at %.2f m.", width, tapeM), width)
    }

    private func applyFaceWidth(_ widthCm: Double) {
        if tracker.person != .adult { tracker.person = .adult }      // the scanned width is the real one
        tracker.assumedWidthCm = widthCm
    }

    /// One button. With the front depth camera: a 3-second selfie measures the face, then a name, done. Without it:
    /// the person stands at `tapeM` on the tape and the rear camera measures. Voice-guided like solo calibration.
    func startFaceScan(tapeM: Double) {
        guard !tracker.hasLiDAR else { return }
        autofocusOn = false                  // nothing moves the lens while scanning
        if tracker.subject != .face { tracker.setSubject(.face) }
        stability.reset()
        selfieWidths = []
        selfiePrints = []
        var scan = FaceScan(tapeM: tapeM, message: "")
        scan.name = "Person \(people.count + 1)"
        tracker.onSelfieSample = { [weak self] in self?.selfieStep($0) }
        if tracker.startSelfie() {
            scan.phase = .selfie
            scan.message = "Hold the phone at arm's length, screen towards the person, and have them look at the screen."
            say("Selfie scan. Hold the phone at arm's length, and look at the screen.", queue: true)
        } else {
            tracker.onSelfieSample = nil
            scan.phase = .distance
            scan.message = String(format: "Stand at %.1f m on the tape and look at the phone.", tapeM)
            say("Face scan. Stand at \(Self.metres(tapeM)) from the camera, and look at the phone.", queue: true)
        }
        faceScan = scan
    }

    func stopFaceScan() {
        if faceScan?.phase == .selfie { tracker.stopSelfie() }
        tracker.onSelfieSample = nil
        faceScan = nil
    }

    /// Median and spread (half the 20-80 % range, relative) of selfie widths. Pure, unit-tested.
    static func selfieResult(_ widths: [Double]) -> (width: Double, spread: Double)? {
        guard widths.count >= 8 else { return nil }
        let w = widths.sorted()
        let med = w[w.count / 2]
        let lo = w[Int(Double(w.count - 1) * 0.2)], hi = w[Int(Double(w.count - 1) * 0.8)]
        return (med, (hi - lo) / 2 / med)
    }

    private func selfieStep(_ sample: DepthTracker.SelfieSample?) {
        guard var s = faceScan, s.phase == .selfie else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let x = sample, x.level, (0.22...0.8).contains(x.distanceM) {
            selfieWidths.append((now, x.widthM))
            if let p = x.print, selfiePrints.count < 6, let d = Self.archive(p) { selfiePrints.append(d) }
            selfieWidths.removeAll { now - $0.t > 6 }
            if s.holdStart == nil {
                if selfieWidths.filter({ now - $0.t < 1 }).count >= 5 {
                    s.holdStart = now
                    s.message = "Hold still…"
                    say("Hold still. Three. Two. One.", queue: false)
                } else {
                    s.message = "Face found. Keep looking at the screen."
                }
            } else if now - (s.holdStart ?? now) >= Self.holdSeconds {
                let widths = selfieWidths.filter { $0.t >= (s.holdStart ?? now) }.map { $0.w * 100 }
                if let r = Self.selfieResult(widths), r.spread < 0.04, Subject.face.widthRange.contains(r.width) {
                    tracker.stopSelfie()
                    tracker.onSelfieSample = nil
                    s.widthCm = r.width
                    s.phase = .name
                    s.message = String(format: "Face width %.1f cm. Type their name, then put the phone back on the camera.", r.width)
                    say("Got it. Now type their name.", queue: true)
                    flight.event(String(format: "selfie scan: face width %.1f cm (spread %.1f %%, %d readings)", r.width, r.spread * 100, widths.count), afOn: autofocusOn)
                } else {
                    s.holdStart = nil
                    selfieWidths = []
                    s.message = "That moved too much. Hold the phone steady and look straight at the screen."
                    say("Let's try again. Hold steady, and look at the screen.", queue: true)
                }
            }
        } else {
            s.holdStart = nil
            if let x = sample, x.distanceM < 0.22 {
                s.message = "A little further away."
                if voiceIsFree(now) { say("Hold the phone a little further away.", queue: false) }
            } else if let x = sample, x.distanceM > 0.8 {
                s.message = "A little closer."
                if voiceIsFree(now) { say("Bring the phone a little closer.", queue: false) }
            } else {
                s.message = "Look straight at the screen."
                if voiceIsFree(now) { say("Look straight at the screen.", queue: false) }
            }
        }
        if s != faceScan { faceScan = s }
    }

    /// Name step: save the person and film them from now on.
    func saveScannedPerson(name: String) {
        guard var s = faceScan, let w = s.widthCm else { return }
        let n = name.trimmingCharacters(in: .whitespaces).isEmpty ? s.name : name.trimmingCharacters(in: .whitespaces)
        let p = ScannedPerson(name: n, widthCm: w, prints: selfiePrints.isEmpty ? nil : selfiePrints)
        people.append(p)
        selectPerson(p.id)
        s.name = n; s.savedID = p.id; s.phase = .done
        s.message = String(format: "%@ saved (face width %.1f cm) and selected for filming.", n, w)
        faceScan = s
    }

    /// Optional: check the saved face at a distance with the rear camera (stand at `tapeM`, look at the phone).
    func startDistanceCheck(tapeM: Double) {
        guard var s = faceScan else { return }
        stability.reset()
        s.tapeM = tapeM; s.phase = .distance; s.holdStart = nil; s.checkWidthCm = nil
        s.message = String(format: "Stand at %.1f m on the tape and look at the phone.", tapeM)
        say("Stand at \(Self.metres(tapeM)) from the camera, and look at the phone.", queue: true)
        faceScan = s
    }

    /// Keep the distance measurement instead of the selfie one.
    func useDistanceCheck() {
        guard var s = faceScan, let id = s.savedID, let w = s.checkWidthCm,
              let i = people.firstIndex(where: { $0.id == id }) else { return }
        people[i].widthCm = w
        selectPerson(id)
        s.widthCm = w
        s.message = String(format: "%@ now uses %.1f cm, from the distance check.", people[i].name, w)
        faceScan = s
    }

    private func faceScanStep(_ m: FocusReading) {
        guard var s = faceScan, s.phase == .distance else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let reading = calibrationReading()
        if m.distance == nil {
            s.holdStart = nil
            s.message = "Looking for a face. Look at the phone."
            if voiceIsFree(now) { say("Look at the phone.", queue: false) }
        } else if !reading.isGood {
            s.holdStart = nil
            s.message = "Hold still and look at the phone…"
        } else if s.holdStart == nil {
            s.holdStart = now
            s.message = "Right there. Hold still…"
            say("Right there. Hold still. Three. Two. One.", queue: false)
        } else if now - (s.holdStart ?? now) >= Self.holdSeconds {
            let checking = s.savedID != nil
            let r = measureFaceWidth(tapeM: s.tapeM, apply: !checking)
            if r.ok, let w = r.widthCm {
                if checking, let saved = s.widthCm {
                    s.checkWidthCm = w
                    s.phase = .done
                    let diff = (w - saved) / saved
                    s.message = abs(diff) <= 0.04
                        ? String(format: "Check passed: %.1f cm at %.1f m, within %.0f %% of the selfie. All set.", w, s.tapeM, abs(diff) * 100)
                        : String(format: "At %.1f m this face measured %.1f cm, %.0f %% from the selfie (%.1f cm). For filming at a distance the distance value is the safer one.", s.tapeM, w, abs(diff) * 100, saved)
                    say(abs(diff) <= 0.04 ? "Check passed." : "Done. The two measurements differ. Have a look at the screen.", queue: true)
                } else {
                    s.widthCm = w
                    s.phase = .name
                    s.message = r.message + " Type their name."
                    say("Got it. Now type their name.", queue: true)
                }
            } else {
                s.holdStart = nil
                s.message = r.message
                if voiceIsFree(now) { say("Try again. Stand on the mark and look at the phone.", queue: false) }
            }
        }
        if s != faceScan { faceScan = s }
    }

    /// Film this person: use their scanned face width.
    func selectPerson(_ id: UUID?) {
        activePersonID = id
        UserDefaults.standard.set(id?.uuidString, forKey: "settings.activePerson")
        if let id, let p = people.first(where: { $0.id == id }) { applyFaceWidth(p.widthCm) }
    }
    func renamePerson(_ id: UUID, to name: String) {
        if let i = people.firstIndex(where: { $0.id == id }) { people[i].name = name }
    }
    func deletePerson(_ id: UUID) {
        people.removeAll { $0.id == id }
        if activePersonID == id { activePersonID = nil; UserDefaults.standard.removeObject(forKey: "settings.activePerson") }
    }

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
        // A mark that contradicts the marks already made can't be right (0 = near, 1 = far): say so now,
        // while the person is still standing there, instead of saving it.
        let checkAt = marksUseTape ? (confirmed ?? d) : d
        if let clash = markBasis.consistent.contradictions(distance: checkAt, focus: focus).first {
            flight.event(String(format: "mark refused: %.3f m -> %.4f contradicts %.3f m -> %.4f", d, focus, clash.distance, clash.focus), afOn: autofocusOn)
            return .rejected(Self.contradictionAdvice(newAt: confirmed ?? d, newFocus: focus, other: clash))
        }
        let lens = lensReportedMetres
        library.updateActive(subject: tracker.subject.rawValue) {
            $0.add(distance: d, focus: focus, confirmed: confirmed, quality: quality, lensReported: lens)
        }
        clearSync()      // the marks changed: estimate the slide again from scratch
        flight.event(String(format: "mark saved: %.3f m -> %.4f", d, focus), afOn: autofocusOn)
        persist()
        return .recorded(distance: d)
    }

    func removePoint(_ id: UUID) {
        library.updateActive(subject: tracker.subject.rawValue) { $0.remove(id: id) }
        clearSync()
        persist()
    }

    func resetCalibration() {
        library.updateActive(subject: tracker.subject.rawValue) { $0.removeAll() }
        clearSync()
        persist()
        autofocusOn = false
    }

    /// The focus distance the lens itself reports through the camera (metadata 12.12), in metres.
    /// nil when the camera or lens reports nothing; .infinity when it reports infinity.
    var lensReportedMetres: Double? {
        camera.reportedLensDistance.flatMap { BMDProtocol.metres(fromLensDistance: $0) }
    }

    // MARK: - Lens-specific calibration advice

    /// The known lens behind the active preset (from the reported lens name or the preset name).
    var activeLens: LensRecommendations.Lens {
        LensRecommendations.identify(lensType: activeProfile.lensType ?? camera.reportedLensType,
                                     presetName: activeProfile.name)
    }

    /// Recommended calibration distances for the active preset and a mode; nil = general defaults.
    func recommendation(for subject: Subject) -> LensRecommendation? {
        LensRecommendations.recommendation(for: activeLens, mode: subject.rawValue,
                                           shallow: activeProfile.shallow?.enabled == true)
    }

    /// Recommended distances the current mode has no mark at yet.
    var missingRecommendedMarks: [Double] {
        guard let rec = recommendation(for: tracker.subject) else { return [] }
        return LensRecommendations.missing(rec, in: focusMap)
    }

    // MARK: - End-stop guard and reconnect check

    /// How far past the marks autofocus may go: the subject can be a little nearer or farther than the
    /// marks, but commands never run on toward the lens's end stops (on the Sigma + Metabones, driving into
    /// a stop is the likely cause of the focus scale sliding, 30 Nov 2026).
    static let safeMargin = 0.10

    /// The focus values autofocus may command for this preset: the marks' focus range plus `safeMargin`,
    /// down to 0 only when the closest-focus anchor is on (it deliberately sends the lens to its near limit).
    /// Without usable marks, 0...1 (AF is not allowed then anyway).
    static func safeFocusRange(marks: FocusMap, anchorOn: Bool, margin: Double = safeMargin) -> ClosedRange<Double> {
        let f = marks.points.map(\.focus)
        guard marks.isUsable, let lo = f.min(), let hi = f.max() else { return 0...1 }
        let low = anchorOn ? 0 : max(lo - margin, 0)
        let high = min(hi + margin, 1)
        return low...max(high, low)
    }

    /// A gap this long means the camera was probably switched off, not a brief radio drop-out.
    static let restartGap: TimeInterval = 5

    /// Whether a (re)connection should pause AF and ask for a focus check. Pure, so it is unit-tested.
    /// `awayFor` nil = the first connection this run.
    static func reconnectNeedsCheck(awayFor: TimeInterval?, presetWantsCheck: Bool, hasMarks: Bool) -> Bool {
        guard presetWantsCheck, hasMarks else { return false }
        guard let away = awayFor else { return true }
        return away >= restartGap
    }

    private func cameraStateChanged(_ state: BMDCamera.State) {
        let now = ProcessInfo.processInfo.systemUptime
        flight.event("camera: \(state)", afOn: autofocusOn)
        if state == .connected {
            let away: TimeInterval? = hasConnectedThisRun ? (disconnectedAt.map { now - $0 } ?? 0) : nil
            connectionWasRestart = Self.reconnectNeedsCheck(awayFor: away, presetWantsCheck: true, hasMarks: true)
            connectedAt = now
            askedThisConnection = []
            if Self.reconnectNeedsCheck(awayFor: away,
                                        presetWantsCheck: activeProfile.checkOnConnect ?? true,
                                        hasMarks: focusCurve.isUsable) {
                askFocusCheck()
            }
            hasConnectedThisRun = true
            disconnectedAt = nil
        } else {
            connectedAt = nil
            if hasConnectedThisRun, disconnectedAt == nil { disconnectedAt = now }
        }
    }

    /// How long after connecting a preset switch still counts as part of starting up (the camera reports
    /// the focal length a moment after connecting, and the matching preset is selected then).
    static let presetSwitchWindow: TimeInterval = 20

    /// Whether switching to a preset shortly after connecting should ask for a focus check. Pure, unit-tested.
    static func presetSwitchNeedsCheck(sinceConnect: TimeInterval?, connectionWasRestart: Bool,
                                       presetWantsCheck: Bool, hasMarks: Bool, alreadyAsked: Bool) -> Bool {
        guard let since = sinceConnect, since <= presetSwitchWindow,
              connectionWasRestart, presetWantsCheck, hasMarks, !alreadyAsked else { return false }
        return true
    }

    private func askFocusCheck() {
        autofocusOn = false                  // never resume on a scale that may have slid
        askedThisConnection.insert(library.activeID)
        needsFocusCheck = true
        flight.event("focus check asked: " + activeProfile.name, afOn: false)
    }

    private func presetBecameActive() {
        let now = ProcessInfo.processInfo.systemUptime
        if Self.presetSwitchNeedsCheck(sinceConnect: connectedAt.map { now - $0 },
                                       connectionWasRestart: connectionWasRestart,
                                       presetWantsCheck: activeProfile.checkOnConnect ?? true,
                                       hasMarks: focusCurve.isUsable,
                                       alreadyAsked: askedThisConnection.contains(library.activeID)) {
            askFocusCheck()
        }
    }

    /// "Ask for a focus check when the camera connects" for the active preset (on unless turned off).
    var askFocusCheckOnConnect: Bool {
        get { activeProfile.checkOnConnect ?? true }
        set { library.setActiveCheckOnConnect(newValue); persist(); objectWillChange.send() }
    }

    /// Opens the quick focus check by hand (button on the main screen).
    func openFocusCheck() {
        autofocusOn = false
        needsFocusCheck = true
    }

    /// "Don't ask for this lens" on the focus-check prompt.
    func stopAskingFocusCheckForThisLens() {
        library.setActiveCheckOnConnect(false)
        persist()
        needsFocusCheck = false
    }

    // MARK: - Auto-sync from the lens's own report

    /// Takes one estimate of how far the focus scale has slid, when the lens has had time to settle after
    /// the last command (0.8 s; the step test showed moves finish in 0.1-0.3 s). At most one estimate every
    /// 0.5 s; the offset is the median of the last 7 once at least 3 agree within 0.03.
    private func sampleSync() {
        guard autoSync, camera.state == .connected else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastSendChangeAt >= 0.8, now - lastSyncSampleAt >= 0.5, lastSendChangeAt > 0,
              let report = lensReportedMetres,
              let e = LensSync.estimate(sentFocus: lastSent, lensReport: report, points: focusMap.points) else { return }
        lastSyncSampleAt = now
        syncSamples.append(e)
        if syncSamples.count > 7 { syncSamples.removeFirst() }
        syncEstimates = syncSamples.count
        if let offset = LensSync.combine(syncSamples), abs(offset - syncOffset) >= 0.003 { syncOffset = offset }
    }

    private func clearSync() {
        syncSamples.removeAll(); syncEstimates = 0; syncOffset = 0; lastSyncSampleAt = 0
    }

    /// True when the current mode has at least two marks saved with a lens report.
    var canAutoSync: Bool { focusMap.points.filter { $0.lensReported.map { $0 < 1000 } ?? false }.count >= 2 }

    // MARK: - Re-sync (lens or adapter lost its place)

    struct ResyncPlan: Equatable {
        let distance: Double     // steady phone reading (with offset), metres
        let expected: Double     // what the current marks say for that distance
        let focus: Double        // what the user found sharp
        var delta: Double { focus - expected }
    }

    enum ResyncCheck: Equatable {
        case ready(ResyncPlan)
        case rejected(String)
    }

    /// The largest slide Re-sync will apply. Anything bigger is more likely the wrong preset, the wrong
    /// distance, or a changed face-width setting, and needs a fresh calibration instead.
    static let maxResyncDelta = 0.25

    /// The preset as it was before the last Re-sync, for Undo. Cleared when another preset is selected.
    @Published private(set) var resyncUndo: FocusProfile?

    /// Checks whether "the subject is sharp at `focus` right now" can re-sync the marks. Needs a steady,
    /// confident reading inside the calibrated range of the current mode. Changes nothing.
    func resyncCheck(focus: Double) -> ResyncCheck {
        let map = focusCurve
        guard map.isUsable else { return .rejected("This mode needs at least two marks first.") }
        let reading = calibrationReading()
        guard reading.isGood, let d = reading.distance else { return .rejected(reading.advice) }
        if map.outsideFraction(forInverse: 1.0 / d) > 0.10 {
            return .rejected(String(format: "The subject reads %.2f m, outside your marks. Stand between your nearest and farthest mark.", d))
        }
        guard let expected = map.focus(forDistance: d) else { return .rejected("No subject found") }
        let plan = ResyncPlan(distance: d, expected: expected, focus: focus)
        if abs(plan.delta) > Self.maxResyncDelta {
            return .rejected(String(format: "That is a big change (%+.3f). Check the preset and the face-width setting, or redo the calibration.", plan.delta))
        }
        return .ready(plan)
    }

    /// Slides every mode's marks in the active preset by the plan's delta. Undo puts them back.
    func applyResync(_ plan: ResyncPlan) {
        resyncUndo = library.active
        flight.event(String(format: "re-sync at %.2f m: %+.4f", plan.distance, plan.delta), afOn: autofocusOn)
        library.shiftActiveFocus(by: plan.delta)
        clearSync()
        persist()
        engine.reset(); stability.reset()
    }

    func undoResync() {
        guard let saved = resyncUndo, saved.id == library.activeID else { resyncUndo = nil; return }
        library.restoreProfile(saved)
        resyncUndo = nil
        clearSync()
        persist()
        engine.reset(); stability.reset()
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
        if id != library.activeID {
            resyncUndo = nil; clearSync()
            flight.event("preset: " + (library.profiles.first { $0.id == id }?.name ?? "?"), afOn: autofocusOn)
        }
        let changed = id != library.activeID
        library.activeID = id
        persist()
        if changed { presetBecameActive() }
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

    func setActiveClosestFocus(_ metres: Double?) {
        library.setActiveClosestFocus(metres)
        persist()
    }

    func setActiveUseClosestAnchor(_ on: Bool) {
        library.setActiveUseClosestAnchor(on)
        persist()
    }

    /// The camera's zoom reading disagrees with the active preset's focal length (by more than 1 mm).
    /// A zoom lens focuses differently at each focal length, so marks from another zoom setting are wrong.
    var zoomMismatchNote: String? {
        guard let mm = camera.reportedZoomMM, let want = activeProfile.focalLengthMM, abs(mm - want) > 1 else { return nil }
        return "Lens is at \(mm) mm but preset “\(activeProfile.name)” is for \(want) mm. Switch preset."
    }

    func duplicateActiveProfile() {
        library.duplicateActive()
        persist()
    }

    // MARK: - Solo Body calibration (learned from Face)

    /// Possible when this lens preset already has a usable Face calibration.
    var canLearnBodyFromFace: Bool { activeProfile.map(for: "face").consistent.isUsable }

    /// True when this preset already has Body marks (solo setup then asks: replace them, or add to them).
    var hasBodyMarks: Bool { !activeProfile.map(for: "body").points.isEmpty }

    /// `replaceExisting` removes this preset's Body marks first. Only ever called after the user chose
    /// "Replace Body marks"; Face and the other modes are untouched.
    func startBodyLearning(replaceExisting: Bool = false) {
        guard canLearnBodyFromFace else { return }
        autofocusOn = false
        if tracker.subject != .body { tracker.setSubject(.body) }
        if replaceExisting {
            library.updateActive(subject: "body") { $0.removeAll() }
            persist()
        }
        learnBody.reset(); learnFace.reset()
        learnPauseUntil = 0
        guideFace = nil
        holdStart = nil
        lastDirectionAt = -100
        var state = BodyLearning()
        state.targets = Self.learningTargets(for: activeProfile.map(for: "face").consistent)
        state.message = "Mark 1 of 3: stand about \(Self.metres(state.targets[0])) from the camera, facing it."
        bodyLearning = state
        tracker.setLearnFromFace(true)
        lastSpeakingAt = ProcessInfo.processInfo.systemUptime
        say("Body calibration. Mark 1. Stand about \(Self.metres(state.targets[0])) from the camera, facing it.",
            queue: true)
    }

    func stopBodyLearning() {
        guard bodyLearning != nil else { return }
        bodyLearning = nil
        tracker.setLearnFromFace(false)
    }

    /// Three spots spread across where the Face calibration is valid (a little inside both ends), plus a
    /// fourth further back: 1.5x the furthest Face mark, at most 6 m.
    static func learningTargets(for faceMap: FocusMap) -> [Double] {
        guard let far = faceMap.points.first?.distance, let near = faceMap.points.last?.distance, far > near else {
            return [1.5, 2.2, 3.0, 4.5]
        }
        // Not closer than 1 m: nearer than that the shoulders leave the picture (field test: a 0.7 m target
        // kept asking to "step forward" when the person was already at 0.85 m).
        let nearTarget = min(max(near * 1.08, 1.0), far * 0.92 * 0.8)
        let xNear = 1.0 / nearTarget, xFar = 1.0 / (far * 0.92)
        let xMid = (xNear + xFar) / 2              // halfway in focus terms, so the spots are evenly useful
        return [1.0 / xNear, 1.0 / xMid, 1.0 / xFar, max(min(far * 1.5, 6.0), far * 0.92 * 1.3)]
    }

    static func metres(_ d: Double) -> String { String(format: "%.1f metres", d) }

    /// "half a metre", "30 centimetres": how far to move, said the way a person would say it.
    static func spoken(_ metres: Double) -> String {
        let cm = Int((abs(metres) * 10).rounded()) * 10
        if cm == 100 { return "1 metre" }
        if cm > 100 { return String(format: "%.1f metres", Double(cm) / 100) }
        if cm == 50 { return "half a metre" }
        return "\(max(cm, 10)) centimetres"
    }

    /// Marks 1-3: the body estimate and the same person's face estimate arrive together. The face estimate
    /// coaches the person to each spot out loud, and when both readings are steady there, the focus for that
    /// spot is read from the FACE calibration and saved as a BODY mark.
    /// Mark 4 (further back than any Face mark): the distance is the last mark's face distance scaled by how
    /// much the body has shrunk since, and the focus comes from the Face curve extended past its far end.
    /// Other marks are never touched; Stop at any time keeps the marks already saved.
    private func learnStep(_ m: FocusReading) {
        guard var state = bodyLearning, !state.done, tracker.subject == .body,
              state.learned.count < state.targets.count else { return }
        let now = m.time
        guard now >= learnPauseUntil else { return }
        let off = offsetCm / 100.0
        let index = state.learned.count
        let target = state.targets[index]
        let beyondFace = index == BodyLearning.target - 1
        let markLabel = "Mark \(index + 1) of \(BodyLearning.target)"

        guard let b = m.distance, b.isFinite else {
            state.onSpot = false
            state.message = "\(markLabel): stand facing the camera with your shoulders in view."
            holdStart = nil
            if voiceIsFree(now) { say("Stand facing the camera.", queue: false) }
            if state != bodyLearning { bodyLearning = state }
            return
        }
        let bodyM = max(0.15, b + off)

        // Where is the person, in the Face calibration's terms?
        let here: Double
        if beyondFace {
            guard let af = state.anchorFace, let ab = state.anchorBody, ab > 0 else { return }
            here = af * bodyM / ab                       // body shrinks in proportion to distance
            learnBody.add(time: now, inverse: 1.0 / bodyM, confidence: 0.8)
        } else {
            guard let f = m.pairedFaceDistance, f.isFinite else {
                state.onSpot = false
                state.message = "\(markLabel): face the camera so it can see your face and shoulders."
                holdStart = nil
                if voiceIsFree(now) { say("Turn to face the camera.", queue: false) }
                if state != bodyLearning { bodyLearning = state }
                return
            }
            here = max(0.15, f + off)
            learnBody.add(time: now, inverse: 1.0 / bodyM, confidence: 0.8)
            learnFace.add(time: now, inverse: 1.0 / here, confidence: 0.8)
        }
        let g = (guideFace ?? here) + 0.3 * (here - (guideFace ?? here))
        guideFace = g

        // Directions first: where to stand. Each direction says where you are now, then leaves you about
        // 3 s to move before the next one, so it never stacks instructions while you are still walking.
        let error = g - target                       // + = too far away
        let tolerance = max(0.12, (beyondFace ? 0.10 : 0.08) * target)
        // The voice NEVER cuts itself off: a new instruction is only spoken once the last sentence has
        // finished AND you have had about 2.5 s to act on it. The instruction comes first in the sentence
        // ("Step back about half a metre"), then where you are now.
        let free = voiceIsFree(now)
        if abs(error) > tolerance {
            let wasHolding = holdStart != nil
            holdStart = nil
            state.onSpot = false
            let move = error > 0 ? "step forward" : "step back"
            state.message = "\(markLabel): \(move) about \(Self.spoken(error)) (now about \(Self.metres(g)), aim for \(Self.metres(target)))."
            if free {
                say((wasHolding ? "You moved. " : "") + "\(move.capitalized) about \(Self.spoken(error)). You're at \(Self.metres(g)).",
                    queue: false)
                lastDirectionAt = now
            }
        } else {
            // On the spot: a spoken 3-2-1 countdown, which starts only once the voice is free, so it never
            // talks over a direction. The mark is saved only after the full hold, if the person stayed on the
            // spot and both readings are steady.
            state.onSpot = true
            if holdStart == nil {
                guard !speech.isSpeaking else {
                    state.message = "\(markLabel): right there. Hold still…"
                    if state != bodyLearning { bodyLearning = state }
                    return
                }
                holdStart = now
                say("Right there. Hold still. Three. Two. One.", queue: false)
            }
            let held = now - (holdStart ?? now)
            let rb = learnBody.assess(now: now)
            let rf = beyondFace ? rb : learnFace.assess(now: now)
            let faceMap = activeProfile.map(for: "face").consistent   // never build Body marks on a mark that contradicts the rest
            if held < Self.holdSeconds {
                let left = Int(ceil(Self.holdSeconds - held))
                state.message = "\(markLabel): right there. Hold still… \(left)"
            } else if !rb.isGood || !rf.isGood {
                state.message = "\(markLabel): right there. Hold still…"
            } else if let bd = rb.distance {
                // The steady body reading, and where that puts the person in Face terms.
                let fd: Double
                if beyondFace, let af = state.anchorFace, let ab = state.anchorBody {
                    fd = af * bd / ab
                } else {
                    fd = rf.distance ?? g
                }
                let focus = beyondFace
                    ? faceMap.focusExtendingFar(forInverseDistance: 1.0 / fd)
                    : faceMap.focus(forInverseDistance: 1.0 / fd)
                if abs(fd - target) <= tolerance * 1.3, let focus {
                    library.updateActive(subject: "body") {
                        $0.add(distance: bd, focus: focus,
                               quality: beyondFace ? 0.5 : min(rb.confidence, rf.confidence))
                    }
                    persist()
                    state.learned.append(bd)
                    state.anchorFace = fd
                    state.anchorBody = bd
                    state.onSpot = false
                    holdStart = nil
                    learnBody.reset(); learnFace.reset()
                    guideFace = nil
                    learnPauseUntil = now + 4.0            // let the "got it" sentence finish first
                    lastDirectionAt = now
                    if state.learned.count >= BodyLearning.target {
                        state.done = true
                        state.message = "Done. Body is calibrated for \(activeProfile.name). The far mark is estimated: check it with focus peaking."
                        say("Got it. Body calibration complete.", queue: true)
                        tracker.setLearnFromFace(false)
                    } else {
                        let next = state.targets[state.learned.count]
                        let nextBeyond = state.learned.count == BodyLearning.target - 1
                        state.message = "Got it. Mark \(state.learned.count + 1) of \(BodyLearning.target): stand about \(Self.metres(next)) away."
                            + (nextBeyond ? " This one is past your Face calibration. If you can't get that far, tap Stop: your marks are saved." : "")
                        say("Got it. Mark \(state.learned.count) saved. Mark \(state.learned.count + 1): "
                            + (nextBeyond ? "step back to about " : "stand about ") + "\(Self.metres(next)) from the camera.",
                            queue: true)
                    }
                } else {
                    state.message = "\(markLabel): right there. Hold still…"
                }
            } else {
                state.message = "\(markLabel): right there. Hold still…"
            }
        }
        if state != bodyLearning { bodyLearning = state }
    }

    /// Spoken prompts, because during solo setup you are across the room from the phone.
    /// Nothing ever stops a sentence part-way. `queue: true` (announcements such as "Got it, mark 2 saved")
    /// waits its turn behind whatever is being said. `queue: false` (directions) is dropped if the voice is
    /// busy; callers only send one when `voiceIsFree`, so the next direction comes after a quiet gap.
    private func say(_ text: String, queue: Bool) {
        if speech.isSpeaking && !queue { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.85     // a little slower: you are across the room
        utterance.postUtteranceDelay = 0.3
        speech.speak(utterance)
        lastSpeakingAt = ProcessInfo.processInfo.systemUptime
    }

    /// Every change to presets and marks goes through here, so nothing waits for a "Save" button.
    private func persist() {
        ProfileStore.save(library)
        lastSaved = Date()
        refreshBodyRatio()
    }

    /// Re-learns the person's body-to-face ratio from all presets and hands it to the tracker.
    private func refreshBodyRatio() {
        let r = BodyFromFace.ratio(from: library.profiles, offsetM: offsetCm / 100.0)
        if r != bodyRatio { bodyRatio = r }
        tracker.setBodyRatioHint(r?.ratio)
    }

    /// Face and Body widths are the filmed person's real size. Changing one re-expresses that mode's marks on
    /// EVERY preset so each lens focuses exactly as before for the same person. (Before: "fix size" while
    /// calibrating a new lens changed the shared width and quietly shifted every other lens's curve.)
    /// Object and animal widths describe whatever is in front of the camera today, so those marks stay.
    private func widthChanged(subject: Subject, from old: Double, to new: Double) {
        guard subject == .face || subject == .body, old > 0, new > 0, abs(new / old - 1) > 1e-6 else { return }
        library.scaleAllMarks(subject: subject.rawValue, by: new / old, offsetM: offsetCm / 100.0)
        persist()
        engine.reset(); stability.reset()
        flight.event(String(format: "%@ width %.1f -> %.1f cm: %@ marks re-expressed on every preset (same focus)",
                            subject.rawValue, old, new, subject.rawValue), afOn: autofocusOn)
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
