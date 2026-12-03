import ARKit
import Vision
import UIKit
import simd

/// What the app follows. Face, body and animal are found automatically; object is tap-to-track.
enum Subject: String, CaseIterable, Identifiable {
    case face, body, animal, object

    var id: String { rawValue }

    var title: String {
        switch self {
        case .face: return "Face"
        case .body: return "Body"
        case .animal: return "Animal"
        case .object: return "Object"
        }
    }

    /// Typical real width used to turn on-screen size into distance (phones without LiDAR).
    var defaultWidthCm: Double {
        switch self {
        case .face: return 15
        case .body: return 40      // shoulder to shoulder
        case .animal: return 35    // roughly a mid-sized dog or cat, front on
        case .object: return 20
        }
    }

    var widthRange: ClosedRange<Double> {
        switch self {
        case .face: return 10...19
        case .body: return 30...55
        case .animal: return 15...80
        case .object: return 3...100
        }
    }

    /// The modes the app offers. Animal is left out (user decision): its code and any saved Animal marks
    /// are kept, so it can come back, but it is no longer shown or selectable.
    static var offered: [Subject] { [.face, .body, .object] }

    var widthStep: Double { self == .object || self == .animal ? 1 : 0.5 }

    var widthLabel: String {
        switch self {
        case .face: return "Face width"
        case .body: return "Shoulder width"
        case .animal: return "Animal width"
        case .object: return "Object size"
        }
    }

    var sizeAdvice: String {
        switch self {
        case .face: return "Calibrate with the person you will film. A different face will read nearer or further."
        case .body: return "Measured from the shoulders, checked against torso and head size so a sideways turn holds the distance. Keep the shoulders in view; hips in view help."
        case .animal: return "Finds cats and dogs. Set the animal's width front-on, and calibrate with the animal you will film."
        case .object: return "Estimated from how big the object looks. Calibrate with the same object, and set its approximate width."
        }
    }
}

/// One reading handed to the focus pipeline. All distances are ESTIMATES unless `hasLiDAR`.
/// Who is being filmed. Distance comes from how big a face or body looks, so a child (smaller face and
/// shoulders) reads too far away with adult sizes, and focus lands behind them (field, 30 Nov 2026).
/// Child scales are starting points from typical proportions (about 6-10 years old), not measurements of a
/// particular child; the Face width setting and "Match size" still fine-tune them.
enum PersonSize: String, CaseIterable {
    case adult, child

    var title: String { self == .adult ? "Adult" : "Child" }

    /// Child size / adult size for the subject's measuring width. 1 for objects (and animals).
    func scale(for subject: Subject) -> Double {
        guard self == .child else { return 1 }
        switch subject {
        case .face: return 0.85      // face width about 12 cm vs 14-15 cm
        case .body: return 0.75      // shoulders about 28-30 cm vs 38-40 cm
        default: return 1
        }
    }
}

struct FocusReading {
    var distance: Double?            // metres as the phone sees it (before the mount offset); nil = nothing usable
    var confidence: Double           // 0...1, how much to trust it
    var time: TimeInterval           // ARFrame timestamp, seconds
    var viaBody = false              // face mode only: the face was lost and the body carried the estimate
    var egoForwardSpeed: Double = 0  // phone's own speed along its viewing axis, m/s (ARKit), + = forward
    var lost = false                 // the followed subject was given up on
    /// Solo Body calibration only: the face estimate (metres, before offset) of the SAME person, measured
    /// in the same frame as the body. nil otherwise.
    var pairedFaceDistance: Double? = nil
    /// Diagnostics: system uptime when detection finished (same clock as `time`, the frame timestamp).
    var detectedAt: TimeInterval = 0
    /// Diagnostics: the raw measurements behind this reading (flight log only, never used for focus).
    var diag = TrackerDiag()
}

/// Raw measurements behind one reading, written to the flight log so a field test can tell a real move from a
/// misread (a hand over the mouth shrinks the face box but not the shoulders). Never used to drive focus.
struct TrackerDiag: Equatable {
    var faceWidthPx: Double? = nil    // width of the followed face box, pixels of the upright image
    var yaw: Double? = nil            // head turn reported by Vision, radians (absolute value)
    var pitch: Double? = nil          // head tilt up/down reported by Vision, radians (signed as Vision gives it)
    var who: String? = nil            // recognition (watch only): the known person the followed face looks most like
    var whoDist: Double? = nil        //   its feature-print distance (smaller = more alike)
    var whoNext: Double? = nil        //   the next known person's distance, when there is one
    var faces = 0                     // faces found in this frame
    var bodyM: Double? = nil          // shoulders' reading of the same person this frame, metres (no mount offset)
    var check: String? = nil          // "veto" when the shoulders overrode a turned face that read too far
}

/// Measures the distance to your subject and follows it.
///
/// - With LiDAR (iPhone Pro): depth comes from the LiDAR depth map.
/// - Without LiDAR (for example iPhone 14): distance is estimated from the subject's size in the
///   picture, the camera's focal length and an assumed real width.
///
/// Either way the subject is found by Vision (face, body, animal) or by tapping it (object).
/// Everything is computed in the camera image's own (landscape sensor) orientation. Only the
/// on-screen overlay and the tap position are converted using ARFrame.displayTransform.
final class DepthTracker: NSObject, ObservableObject, ARSessionDelegate {
    enum Target { case center, tracked }

    @Published private(set) var hasLiDAR = false
    @Published private(set) var subject: Subject = DepthTracker.storedSubject()
    @Published private(set) var status = "Starting…"
    @Published private(set) var target: Target = .center
    /// Rectangle to draw over the camera view, in view points.
    @Published private(set) var overlayRect: CGRect?
    @Published private(set) var hasDepth = false

    /// Real width (cm) assumed for the current subject when there is no LiDAR. Stored per subject.
    @Published var assumedWidthCm: Double = DepthTracker.storedWidth(for: DepthTracker.storedSubject()) {
        didSet {
            UserDefaults.standard.set(assumedWidthCm, forKey: DepthTracker.widthKey(subject))
            let metres = assumedWidthCm / 100.0
            queue.async { [weak self] in self?.widthM = metres }
            // A real change of THIS mode's width (not just switching mode, which loads another mode's width).
            if !switchingSubject, oldValue > 0, assumedWidthCm != oldValue {
                onWidthChanged?(subject, oldValue, assumedWidthCm)
            }
        }
    }
    /// Main thread: (mode, old width cm, new width cm) when the user changes the current mode's width.
    var onWidthChanged: ((Subject, Double, Double) -> Void)?
    private var switchingSubject = false

    /// Adult or child (see PersonSize). Stored; applies to Face and Body distances, not to saved marks.
    @Published var person: PersonSize = PersonSize(rawValue: UserDefaults.standard.string(forKey: "settings.personSize") ?? "") ?? .adult {
        didSet {
            UserDefaults.standard.set(person.rawValue, forKey: "settings.personSize")
            let p = person
            queue.async { [weak self] in self?.personQ = p }
        }
    }

    /// Called on the main thread ~20-30x per second. `nil` means no valid reading.
    var onDistance: ((Double?, TimeInterval) -> Void)?
    /// The same reading with confidence. This is what the focus pipeline uses.
    var onMeasurement: ((FocusReading) -> Void)?

    // Set from the main thread by the AR view.
    var viewportSize: CGSize = .zero
    var orientation: UIInterfaceOrientation = .landscapeRight

    /// LiDAR is only reliable at roughly 0.2 to 5 m.
    static let minRange: Float = 0.2
    static let maxRange: Float = 5.0

    var hint: String {
        if subject == .object { return "Tap the object to track it" }
        return "Tap a \(subject.title.lowercased()) to follow it, or keep it near the centre"
    }

    // MARK: - Settings storage

    private static func storedSubject() -> Subject {
        Subject(rawValue: UserDefaults.standard.string(forKey: "settings.subject") ?? "")
            .flatMap { Subject.offered.contains($0) ? $0 : nil } ?? .face
    }

    private static func widthKey(_ s: Subject) -> String { "settings.width.\(s.rawValue)" }

    private static func storedWidth(for s: Subject) -> Double {
        var value = UserDefaults.standard.object(forKey: widthKey(s)) as? Double ?? s.defaultWidthCm
        // The first version of the app stored only a face width.
        if s == .face, UserDefaults.standard.object(forKey: widthKey(s)) == nil,
           let old = UserDefaults.standard.object(forKey: "settings.faceWidthCm") as? Double { value = old }
        return min(max(value, s.widthRange.lowerBound), s.widthRange.upperBound)
    }

    // MARK: - State shared with the processing queue (touched only on `queue`)

    private let queue = DispatchQueue(label: "depth.processing", qos: .userInitiated)
    private let sequenceHandler = VNSequenceRequestHandler()
    private weak var session: ARSession?

    private var subjectQ: Subject = DepthTracker.storedSubject()
    private var widthM: Double = DepthTracker.storedWidth(for: DepthTracker.storedSubject()) / 100.0
    private var personQ: PersonSize = PersonSize(rawValue: UserDefaults.standard.string(forKey: "settings.personSize") ?? "") ?? .adult
    private var lidar = false
    private var request: VNTrackObjectRequest?
    private var pendingSeed: CGPoint?      // normalised image coords, origin top-left
    private var lockedPoint: CGPoint?      // where the followed subject was last seen
    private var tracking = false
    private var misses = 0
    private var frameCount = 0
    private var streak = 0                  // consecutive good detections, for the confidence ramp-up

    // Phone's own motion (ARKit world tracking), used only if the user enables it.
    private var prevCamPos: SIMD3<Float>?
    private var prevCamTime: TimeInterval = 0
    private var egoSpeed = 0.0

    // Face -> body continuity (face mode). The ratio is faceDistance / bodyDistance, learned while both are visible.
    private var bridgeRatio: Double?
    /// The same ratio learned from a Body calibration on ANY lens (FocusController / BodyFromFace). Used when
    /// nothing has been learned live yet, so the body is never "approximate" once Body was calibrated anywhere.
    private var bridgeHint: Double?
    private var lastFaceCenter: CGPoint?
    /// The box of what is being followed in Face mode (the face, or the body standing in for it) and when it
    /// was last seen: the "no teleporting" zone for choosing the next face (see `pickFace`).
    private var followBox: CGRect?
    private var followSeen: TimeInterval = -100
    /// A clearly more central face and since when it has been that way (switch after `challengeTime`).
    private var challenger: (point: CGPoint, since: TimeInterval)?
    private var lastFaceTime: TimeInterval = -100
    private var faceCycles = 0
    private var lastSeen: TimeInterval?     // last time the subject (face OR body) was really seen
    private var lastFaceDistance: Double?   // last good face estimate, metres (before the mount offset)
    /// Set at the moment the body takes over: (distance it took over at, body estimate then). After that
    /// the body only contributes how much its size CHANGES, so the hand-off itself never jumps.
    private var carryRef: (distance: Double, body: Double, torso: Double?)?
    private var lastCarryTime: TimeInterval = -100   // last time the body successfully stood in
    /// Partly turned face: (distance when the turn began, face width then, turn correction then). Afterwards
    /// only the CHANGE in face width moves the estimate, so the start of a turn never jumps.
    private var turnedRef: (distance: Double, size: Double, corr: Double)?
    private var lastTurnedTime: TimeInterval = -100
    /// During a partial turn: the shoulders' raw distance and the face estimate at the same moment, the
    /// reference for the shoulder check (see `shoulderVeto`). nil until a body has been seen in this turn.
    private var turnBodyRef: (body: Double, face: Double)?
    /// Recent shoulder readings of the followed person (raw metres) and when they were taken, newest last.
    /// Test 03 (1 Dec): consecutive shoulder readings of a still child scattered about 15 % while the face held
    /// within 4 %, so single readings are too noisy to judge a face by; the check uses the median of three.
    private var bodyHistory: [(raw: Double, time: TimeInterval)] = []
    private var lastBody: (raw: Double, time: TimeInterval)? { bodyHistory.last }
    private func rememberBody(_ raw: Double, at time: TimeInterval) {
        bodyHistory.append((raw, time))
        if bodyHistory.count > 6 { bodyHistory.removeFirst() }
        diag.bodyM = raw
    }
    /// Flight log only: what this frame measured.
    private var diag = TrackerDiag()
    private var learnFromFaceQ = false                // solo Body calibration: also measure the face
    /// This person's torso length divided by shoulder width when facing the camera (learned; adults ~1.25).
    private var torsoPerShoulder = 1.25
    /// Neck-to-head distance divided by shoulder width when facing the camera (learned; ~0.5).
    private var headPerShoulder = 0.5
    /// Body mode: the last distance accepted, for the "people don't teleport" check.
    private var lastBodyAccepted: (d: Double, t: TimeInterval)?
    private static let lostAfter: TimeInterval = 4.0
    /// A head turned away for less than this keeps the last good distance; longer, the turned face is used.
    static let turnedFaceHold: TimeInterval = 2.0
    /// Just above the engine's 0.30 cut-off: used, but with little prediction and heavy smoothing.
    static let turnedFaceConfidence = 0.33
    /// A head turned less than this (about 50 degrees) is still followed as a FACE, not handed to the body.
    /// Field, 1 Dec: with the hand-off starting at 25 degrees, Face mode spent most of its time on the body.
    static let partTurnLimit = 0.9

    // Which face to follow when none was tapped. Field, 1 Dec: the child moved fast and blurred, the face on
    // a laptop screen was the only face for a moment, the box jumped to it and then kept it for 7 s because
    // "nearest to the last face" always pointed at the laptop. People don't teleport.
    /// Just after losing the followed face, only a face within this much of its box may take over...
    static let teleportRadius: CGFloat = 0.18
    /// ...for this long. Meanwhile the body hand-off or a hold covers the gap.
    static let teleportGrace: TimeInterval = 0.7
    /// After that, a face is picked up again only if it is this near the centre (not out at the frame edge).
    static let reacquireRadius: CGFloat = 0.40
    /// A face this much nearer the centre than the followed one, and at least 80 % as big, held for
    /// `challengeTime`, becomes the followed face ("keep it near the centre").
    static let challengeMargin: CGFloat = 0.12
    static let challengeTime: TimeInterval = 1.0

    // Shoulders as a second opinion on a partly turned face (Test 02, 1 Dec). A hand over the mouth or a
    // turning head shrinks the face box, so the face reads too FAR. Checked against the child's size in the
    // camera image: 33.5 s read 1.4 m at about 0.95 m, 50.5 s read 2.2 m at about 1.5 m, both while
    // "Following face (turned)". Shoulders are not covered by a hand and do not turn with the head.
    /// The face may read this much further than the shoulders say before the shoulders take over.
    /// Test 02 misreads were 22-47 %; Test 03 shoulder noise about 15 % per reading (less as a median of three).
    static let shoulderVetoBand = 0.15
    /// Shoulder readings older than this are not used.
    static let bodyFreshFor: TimeInterval = 0.5
    /// A new shoulder reading is taken at most this often during a partial turn (every third detection at
    /// 20 per second). Test 03 measured the cost: 88 ms instead of 66 ms for a frame that also reads the body.
    static let bodyEvery: TimeInterval = 0.14

    /// Pure, so it is unit-tested. Compares CHANGES since the reference moment, not absolute distances, so a
    /// posture or ratio offset that was already there cancels out. `faceAtRef`/`bodyAtRef`: face estimate and
    /// shoulders' raw distance at the same moment; `bodyNow`: shoulders now. Returns the distance the shoulders
    /// say (the face estimate scaled by the shoulders' change) when the face reads more than the band further;
    /// nil keeps the face. A face reading NEARER is always kept: that is not how a face misreads.
    static func shoulderVeto(face: Double, faceAtRef: Double, bodyAtRef: Double, bodyNow: Double) -> Double? {
        guard face.isFinite, faceAtRef > 0, bodyAtRef > 0, bodyNow > 0 else { return nil }
        let shouldersSay = faceAtRef * bodyNow / bodyAtRef
        return face > shouldersSay * (1 + shoulderVetoBand) ? shouldersSay : nil
    }

    /// Which detected face to follow in centre mode (nothing tapped). Pure, so it is unit-tested.
    /// - `follow`: box of what is followed now (nil = nothing yet); `sinceSeen`: seconds since it was seen.
    /// - Returns the face to follow now (nil = none acceptable) and a more central `challenger`, if any.
    static func pickFace(_ boxes: [CGRect], follow: CGRect?, sinceSeen: TimeInterval,
                         centre: CGPoint) -> (index: Int?, challenger: Int?) {
        guard !boxes.isEmpty else { return (nil, nil) }
        func mid(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }
        func toCentre(_ r: CGRect) -> CGFloat { hypot(r.midX - centre.x, r.midY - centre.y) }
        func score(_ r: CGRect) -> CGFloat { toCentre(r) - 0.5 * r.width }     // central and big = low
        let all = Array(boxes.indices)
        guard let follow else {
            return (all.min { score(boxes[$0]) < score(boxes[$1]) }, nil)        // first pick: any face
        }
        let zone = follow.insetBy(dx: -teleportRadius, dy: -teleportRadius)
        let f = mid(follow)
        let near = all.filter { zone.contains(mid(boxes[$0])) }
            .min { hypot(boxes[$0].midX - f.x, boxes[$0].midY - f.y) < hypot(boxes[$1].midX - f.x, boxes[$1].midY - f.y) }
        if let i = near {
            let inc = boxes[i]
            let ch = all.filter { $0 != i && toCentre(boxes[$0]) < toCentre(inc) - challengeMargin
                                  && boxes[$0].width >= 0.8 * inc.width }
                .min { score(boxes[$0]) < score(boxes[$1]) }
            return (i, ch)
        }
        guard sinceSeen >= teleportGrace else { return (nil, nil) }
        return (all.filter { toCentre(boxes[$0]) <= reacquireRadius }.min { score(boxes[$0]) < score(boxes[$1]) }, nil)
    }
    /// Trust for a partly turned face that continues from a straight-on one (lower than a straight face).
    static let partTurnConfidence = 0.5

    /// Partly turned face, followed relatively: the distance at the start of the turn scaled by how much
    /// the face width changed, corrected for any change in the turn itself. Pure, so it is unit-tested.
    static func partlyTurnedDistance(refDistance: Double, refSize: Double, refCorr: Double,
                                     size: Double, corr: Double) -> Double {
        refDistance * (refSize / max(size, 1e-6)) * (corr / max(refCorr, 1e-6))
    }

    /// A head turned by `yaw` looks narrower, so it reads too far. Scale the distance back by the square root
    /// of cos(yaw) (the face box keeps some width from the side of the head), never by more than 20 %.
    /// A field-check heuristic, not a measured curve. Pure, so it is unit-tested.
    static func turnedFaceCorrection(yaw: Double) -> Double {
        max(0.8, min(1.0, cos(min(abs(yaw), 1.2)).squareRoot()))
    }

    // Looking down or up (field, 2 Dec: a girl looking down at her hands read too far, focus landed behind her).
    // Vision reports small tilts on a level face too, so tilt counts only beyond `pitchDeadband`.
    static let pitchDeadband = 0.15
    /// How far the head is turned away from the phone in any direction (sideways, down, up), radians. The same
    /// limits as for a sideways turn apply: under 0.45 the face is measured as is, up to `partTurnLimit` it is
    /// followed relatively from the last straight-on distance with the shoulders as a check, beyond that the body.
    static func headTurn(yaw: Double, pitch: Double) -> Double {
        hypot(abs(yaw), max(0, abs(pitch) - pitchDeadband))
    }
    /// Size correction for a head turned in any direction: the sideways rule, plus a milder one for tilt (a face
    /// tilted down or up keeps most of its width, but the detector's box shrinks a little). A field-check
    /// heuristic, not a measured curve: the flight log now records pitch so it can be measured. Pure, unit-tested.
    static func headTurnCorrection(yaw: Double, pitch: Double) -> Double {
        let tilt = min(max(0, abs(pitch) - pitchDeadband), 1.2)
        return max(0.75, turnedFaceCorrection(yaw: yaw) * max(0.9, pow(cos(tilt), 0.25)))
    }
    /// Which way the head is turned, for the status line.
    static func turnWord(yaw: Double, pitch: Double) -> String {
        let tilt = max(0, abs(pitch) - pitchDeadband)
        return tilt > abs(yaw) ? "tilted" : "turned"
    }

    // Object box drift guard.
    private var lastObjectBox: CGRect?
    private var objectRejects = 0

    func attach(_ session: ARSession) {
        self.session = session
        session.delegateQueue = queue
        session.delegate = self

        let hasDepthSensor = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        hasLiDAR = hasDepthSensor
        let sensor = hasDepthSensor
        queue.async { [weak self] in self?.lidar = sensor }
        status = hasDepthSensor ? "Measuring with LiDAR" : "No LiDAR: measuring by size"
        session.run(worldConfig())
    }

    private func worldConfig() -> ARWorldTrackingConfiguration {
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { config.frameSemantics = .sceneDepth }
        return config
    }

    // MARK: - Selfie scan (front depth camera)

    /// One selfie-scan measurement: the face's real width as the face detector sees it, from the front depth
    /// camera's true distance to the eyes. Field, 2 Dec: face sizes differ by about 15 % between people, which
    /// put focus behind children; the depth camera measures distance directly, no tape needed.
    struct SelfieSample {
        var widthM: Double         // detector box width at the face, metres
        var distanceM: Double      // depth camera to the eyes
        var level: Bool            // looking straight at the phone (small turn and tilt)
        var time: TimeInterval
        var print: VNFeaturePrintObservation? = nil   // for recognising this person later (every few samples)
    }
    static var selfieSupported: Bool { ARFaceTrackingConfiguration.isSupported }
    var onSelfieSample: ((SelfieSample?) -> Void)?
    private var selfieQ = false
    private var selfieFrames = 0

    /// Face width from the detector's box at a known distance: the inverse of the distance-from-size rule, so the
    /// width comes out exactly as the tracking will use it. Pure, unit-tested.
    static func widthFromSelfie(boxWidthPx: Double, focalPx: Double, distanceM: Double) -> Double? {
        guard boxWidthPx > 20, focalPx > 100, (0.15...1.2).contains(distanceM) else { return nil }
        return distanceM * boxWidthPx / focalPx
    }

    // MARK: - Recognising known people (stage 1: watch only, never steers focus)

    /// A face's "feature print": Vision's description of how the picture looks, compared by distance. Not a
    /// face-identity model, so how well it tells family members apart is unproven: stage 1 only shows and logs
    /// who the followed face looks like, so field logs can show whether it is reliable before it steers anything.
    static func facePrint(_ buffer: CVPixelBuffer, orientation: CGImagePropertyOrientation, box: CGRect) -> VNFeaturePrintObservation? {
        let grow = box.insetBy(dx: -box.width * 0.15, dy: -box.height * 0.15)
        let roi = grow.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard roi.width > 0.02, roi.height > 0.02 else { return nil }
        let req = VNGenerateImageFeaturePrintRequest()
        req.regionOfInterest = roi
        req.imageCropAndScaleOption = .scaleFill
        try? VNImageRequestHandler(cvPixelBuffer: buffer, orientation: orientation, options: [:]).perform([req])
        return req.results?.first as? VNFeaturePrintObservation
    }

    struct KnownFace { var id: UUID; var name: String; var prints: [VNFeaturePrintObservation] }
    /// The closest known person to a print, and the next closest's distance. Pure apart from Vision's distance.
    static func closest(_ print: VNFeaturePrintObservation, among people: [KnownFace]) -> (person: KnownFace, dist: Double, next: Double?)? {
        var scored: [(KnownFace, Double)] = []
        for p in people {
            let ds = p.prints.compactMap { other -> Double? in
                var d: Float = 0
                return (try? print.computeDistance(&d, to: other)) != nil ? Double(d) : nil
            }
            if let m = ds.min() { scored.append((p, m)) }
        }
        scored.sort { $0.1 < $1.1 }
        guard let first = scored.first else { return nil }
        return (first.0, first.1, scored.count > 1 ? scored[1].1 : nil)
    }

    private var knownQ: [KnownFace] = []
    private var lastRecognise: TimeInterval = 0
    /// Every print taken of the followed face, with how many faces were in view (the controller learns from these).
    var onFacePrint: ((VNFeaturePrintObservation, Int) -> Void)?
    @Published private(set) var recognised: String?

    func setKnownFaces(_ people: [KnownFace]) { queue.async { [weak self] in self?.knownQ = people } }

    private func recognise(_ face: Candidate, frame: ARFrame, faces: Int) {
        guard face.visionBox.width > 0, face.usable, frame.timestamp - lastRecognise >= 1.0 else { return }
        lastRecognise = frame.timestamp
        guard let print = Self.facePrint(frame.capturedImage, orientation: face.orient, box: face.visionBox) else { return }
        var label: String?
        if let m = Self.closest(print, among: knownQ) {
            diag.who = m.person.name; diag.whoDist = m.dist; diag.whoNext = m.next
            label = m.person.name
        }
        DispatchQueue.main.async { [weak self] in
            self?.recognised = label
            self?.onFacePrint?(print, faces)
        }
    }

    func startSelfie() -> Bool {
        guard Self.selfieSupported, let session else { return false }
        queue.async { [weak self] in self?.selfieQ = true; self?.selfieFrames = 0 }
        session.run(ARFaceTrackingConfiguration(), options: [.resetTracking, .removeExistingAnchors])
        return true
    }

    func stopSelfie() {
        guard let session else { return }
        queue.async { [weak self] in
            self?.selfieQ = false
            self?.resetTracking()
        }
        session.run(worldConfig(), options: [.resetTracking, .removeExistingAnchors])
    }

    private func measureSelfie(_ frame: ARFrame) {
        selfieFrames += 1
        guard selfieFrames % 3 == 0 else { return }
        var sample: SelfieSample?
        if let face = frame.anchors.compactMap({ $0 as? ARFaceAnchor }).first(where: { $0.isTracked }) {
            // Distance to the eyes (eyeball centres sit about 1.2 cm behind the face's surface).
            let toWorld = face.transform
            let l = toWorld * face.leftEyeTransform.columns.3, r = toWorld * face.rightEyeTransform.columns.3
            let eyes = SIMD3<Float>((l.x + r.x) / 2, (l.y + r.y) / 2, (l.z + r.z) / 2)
            let cam = frame.camera.transform.columns.3
            let d = Double(simd_length(eyes - SIMD3<Float>(cam.x, cam.y, cam.z))) - 0.012
            // The same face detector as the tracking, on the front image; its rotation doesn't matter for the
            // box width, so try the four and keep the clearest face.
            let res = frame.camera.imageResolution
            var best: (conf: Float, widthPx: Double, yaw: Double, pitch: Double, orient: CGImagePropertyOrientation, box: CGRect)?
            for o in [CGImagePropertyOrientation.leftMirrored, .rightMirrored, .upMirrored, .downMirrored] {
                let req = VNDetectFaceRectanglesRequest()
                req.revision = VNDetectFaceRectanglesRequestRevision3
                try? VNImageRequestHandler(cvPixelBuffer: frame.capturedImage, orientation: o, options: [:]).perform([req])
                guard let f = (req.results ?? []).max(by: { $0.boundingBox.width < $1.boundingBox.width }) else { continue }
                let sideways = o == .leftMirrored || o == .rightMirrored
                let w = Double(f.boundingBox.width) * Double(sideways ? res.height : res.width)
                if best == nil || f.confidence > best!.conf {
                    best = (f.confidence, w, abs(f.yaw?.doubleValue ?? 0), abs(f.pitch?.doubleValue ?? 0), o, f.boundingBox)
                }
            }
            let focal = Double(frame.camera.intrinsics[0][0])
            if let b = best, let w = Self.widthFromSelfie(boxWidthPx: b.widthPx, focalPx: focal, distanceM: d) {
                sample = SelfieSample(widthM: w, distanceM: d, level: b.yaw < 0.25 && b.pitch < 0.3,
                                      time: frame.timestamp)
                if selfieFrames % 12 == 0 {
                    sample?.print = Self.facePrint(frame.capturedImage, orientation: b.orient, box: b.box)
                }
            }
        }
        let out = sample
        DispatchQueue.main.async { [weak self] in self?.onSelfieSample?(out) }
    }

    // MARK: - Choosing what to follow

    func setSubject(_ s: Subject) {
        guard s != subject else { return }
        subject = s
        UserDefaults.standard.set(s.rawValue, forKey: "settings.subject")
        switchingSubject = true
        assumedWidthCm = Self.storedWidth(for: s)
        switchingSubject = false
        target = .center
        status = hasLiDAR ? "Measuring with LiDAR" : "Measuring \(s.title.lowercased()) size"
        let width = assumedWidthCm / 100.0
        queue.async { [weak self] in
            self?.subjectQ = s
            self?.widthM = width
            self?.resetTracking()
        }
    }

    /// Main thread. `point` is in the AR view's coordinate space.
    func selectTarget(atViewPoint point: CGPoint) {
        guard let frame = session?.currentFrame, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let toView = frame.displayTransform(for: orientation, viewportSize: viewportSize)
        let normalizedView = CGPoint(x: point.x / viewportSize.width, y: point.y / viewportSize.height)
        let image = normalizedView.applying(toView.inverted())
        target = .tracked
        status = "Following \(subject.title.lowercased())"
        queue.async { [weak self] in
            self?.pendingSeed = image
            self?.lockedPoint = image
            self?.tracking = true
            self?.misses = 0
            self?.lastSeen = nil
            self?.request = nil
        }
    }

    /// The person's body-to-face ratio from a Body calibration on any lens (nil = none). Any thread.
    func setBodyRatioHint(_ ratio: Double?) {
        let r = ratio.flatMap { $0.isFinite && $0 > 0.4 && $0 < 2.5 ? $0 : nil }
        queue.async { [weak self] in self?.bridgeHint = r }
    }

    /// Solo Body calibration: in Body mode, also measure the same person's face in each frame.
    func setLearnFromFace(_ on: Bool) {
        queue.async { [weak self] in self?.learnFromFaceQ = on }
    }

    func clearTarget() {
        target = .center
        status = hasLiDAR ? "Measuring with LiDAR" : "Measuring \(subject.title.lowercased()) size"
        queue.async { [weak self] in self?.resetTracking() }
    }

    /// `keepBridge`: when a followed subject is only LOST (not changed or cleared by the user), the
    /// learned face/body ratio and the last face position are kept, so the body can still help when the
    /// person walks back into view.
    private func resetTracking(keepBridge: Bool = false) {
        pendingSeed = nil
        lockedPoint = nil
        tracking = false
        misses = 0
        request = nil
        streak = 0
        lastSeen = nil
        carryRef = nil
        turnedRef = nil
        turnBodyRef = nil
        bodyHistory.removeAll()
        lastBodyAccepted = nil
        if !keepBridge {
            bridgeRatio = nil
            lastFaceCenter = nil
            followBox = nil
        }
        challenger = nil
        lastObjectBox = nil
        objectRejects = 0
    }

    // MARK: - ARSessionDelegate (runs on `queue`)

    private struct Outcome {
        var distance: Float?
        var box: CGRect       // normalised image coords, origin top-left
        var lost = false
        var confidence = 0.0
        var viaBody = false
        var state: String?    // what the status line should say right now (nil = leave it alone)
        var pairedFace: Float?  // solo Body calibration: the same person's face estimate
    }

    /// The phone's own forward speed from ARKit's camera pose. Cheap, runs every frame.
    private func updateEgo(_ frame: ARFrame) {
        let m = frame.camera.transform
        let pos = SIMD3<Float>(m.columns.3.x, m.columns.3.y, m.columns.3.z)
        let forward = -SIMD3<Float>(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        defer { prevCamPos = pos; prevCamTime = frame.timestamp }
        guard case .normal = frame.camera.trackingState, let prev = prevCamPos else { egoSpeed = 0; return }
        let dt = frame.timestamp - prevCamTime
        guard dt > 0.001, dt < 0.2 else { return }
        let s = Double(simd_dot(pos - prev, forward)) / dt
        egoSpeed += 0.2 * (min(max(s, -3), 3) - egoSpeed)
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        if selfieQ { measureSelfie(frame); return }
        updateEgo(frame)
        frameCount += 1
        // Object tracking is cheap. The detectors are heavier, so run them less often.
        // When the phone is hot, do half as much work.
        let hot = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        guard frameCount % ((subjectQ == .object ? 2 : 3) * (hot ? 2 : 1)) == 0 else { return }

        let reticle = CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08)
        diag = TrackerDiag()
        let outcome = subjectQ == .object ? measureObject(frame, reticle: reticle)
                                          : measureDetected(frame, reticle: reticle)
        if outcome.lost { resetTracking(keepBridge: true) }

        let toView = frame.displayTransform(for: orientation, viewportSize: viewportSize)
        let size = viewportSize
        let overlay = outcome.box.applying(toView).applying(CGAffineTransform(scaleX: size.width, y: size.height))
        let timestamp = frame.timestamp
        let distance = outcome.distance
        let lost = outcome.lost
        let state = outcome.state
        let reading = FocusReading(distance: distance.map(Double.init),
                                  confidence: distance == nil ? 0 : min(max(outcome.confidence, 0), 1),
                                  time: timestamp, viaBody: outcome.viaBody,
                                  egoForwardSpeed: egoSpeed, lost: lost,
                                  pairedFaceDistance: outcome.pairedFace.map(Double.init),
                                  detectedAt: ProcessInfo.processInfo.systemUptime,
                                  diag: diag)

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.overlayRect = overlay
            self.hasDepth = distance != nil
            if lost {
                self.target = .center
                self.status = "Lost subject, tap to pick again"
            } else if let state, self.status != state {
                self.status = state       // always says what is really happening, never a stale "Following"
            }
            self.onDistance?(reading.distance, timestamp)
            self.onMeasurement?(reading)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.status = "AR error: \(error.localizedDescription)" }
    }

    // MARK: - Confidence helpers

    /// A bigger subject in the picture means a smaller relative pixel error in the size-based distance.
    private func sizeFactor(_ sizePx: CGFloat) -> Double { min(max(Double(sizePx) / 80.0, 0.3), 1.0) }

    /// New detections start a little unsure and gain trust as they hold steady.
    private func rampUp() -> Double { min(1.0, 0.55 + 0.15 * Double(streak)) }

    // MARK: - Object (tap to track)

    private func measureObject(_ frame: ARFrame, reticle: CGRect) -> Outcome {
        var box: CGRect?
        var lost = false
        var trackerConfidence = 1.0

        if let seed = pendingSeed {
            pendingSeed = nil
            let w: CGFloat = 0.10, h: CGFloat = 0.1333
            let vision = CGRect(x: seed.x - w / 2, y: (1 - seed.y) - h / 2, width: w, height: h)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !vision.isNull, vision.width > 0.02, vision.height > 0.02 {
                let req = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: vision))
                req.trackingLevel = .fast
                request = req
                lastObjectBox = nil
                objectRejects = 0
                streak = 0
            }
        }

        if let req = request {
            do {
                try sequenceHandler.perform([req], on: frame.capturedImage, orientation: .up)
                if let obs = req.results?.first as? VNDetectedObjectObservation, obs.confidence > 0.25 {
                    let b = obs.boundingBox
                    let candidate = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
                    // Let the box adapt to the object growing, shrinking or moving, but not to a sudden
                    // jump (which usually means it slid onto something else). A rejected frame keeps the
                    // last good box as the tracker's input, so it can recover instead of drifting.
                    if let last = lastObjectBox, !plausibleObjectChange(from: last, to: candidate) {
                        objectRejects += 1
                        streak = 0
                        if objectRejects > 8 { lost = true } else { box = last; trackerConfidence = 0 }
                    } else {
                        objectRejects = 0
                        req.inputObservation = obs
                        lastObjectBox = candidate
                        box = candidate
                        streak += 1
                        trackerConfidence = Double(obs.confidence)
                    }
                } else {
                    lost = true
                }
            } catch {
                lost = true
            }
        }

        if lost { return Outcome(distance: nil, box: reticle, lost: true) }

        if let box {
            if trackerConfidence == 0 { return Outcome(distance: nil, box: box) }   // hold focus this frame
            if lidar {
                return Outcome(distance: sampleDepth(in: centralRegion(of: box), frame: frame), box: box,
                               confidence: 0.9 * rampUp())
            }
            let res = frame.camera.imageResolution
            let sizePx = (box.width * res.width * box.height * res.height).squareRoot()
            return Outcome(distance: sizeDistance(sizePx: sizePx, frame: frame), box: box,
                           confidence: trackerConfidence * sizeFactor(sizePx) * rampUp())
        }

        // Nothing tapped yet: LiDAR can still read the centre, other phones can't.
        if lidar {
            let region = CGRect(x: 0.485, y: 0.48, width: 0.03, height: 0.04)
            return Outcome(distance: sampleDepth(in: region, frame: frame), box: reticle, confidence: 0.7)
        }
        return Outcome(distance: nil, box: reticle)
    }

    /// Between two detection cycles (about 70 ms) a real object cannot change size by more than
    /// about 1.7x or move more than about 12 % of the picture.
    private func plausibleObjectChange(from a: CGRect, to b: CGRect) -> Bool {
        let areaA = max(a.width * a.height, 1e-6), areaB = b.width * b.height
        let ratio = Double(areaB / areaA)
        guard ratio > 0.58, ratio < 1.7 else { return false }
        return hypot(b.midX - a.midX, b.midY - a.midY) < 0.12
    }

    // MARK: - Face, body, animal (found automatically)

    private struct Candidate {
        var rawBox: CGRect     // normalised image coords, origin top-left, sensor orientation
        var sizePx: CGFloat    // the width used for the distance estimate
        var usable = true      // false when the size would mislead (for example a turned head)
        var confidence = 0.8   // detector confidence combined with size and pose, 0...1
        var torsoPx: CGFloat?  // body only: shoulders-to-hips length, if the hips are visible
        var yaw = 0.0          // face only: head turn, radians (absolute)
        var pitch = 0.0        // face only: head tilt up/down, radians (as Vision gives it)
        var turn = 0.0         // face only: combined turn in any direction (`headTurn`)
        var visionBox: CGRect = .zero                        // face only: Vision's box (upright image, origin bottom-left)
        var orient: CGImagePropertyOrientation = .up         // face only: the orientation it was found in
    }

    private func measureDetected(_ frame: ARFrame, reticle: CGRect) -> Outcome {
        let candidates = detect(subjectQ, frame: frame)
        let anchor = lockedPoint ?? lastFaceCenter ?? CGPoint(x: 0.5, y: 0.5)
        func gap(_ r: CGRect) -> CGFloat { hypot(r.midX - anchor.x, r.midY - anchor.y) }
        var best = candidates.min { gap($0.rawBox) < gap($1.rawBox) }
        if subjectQ == .face, !tracking {
            best = chooseFace(candidates, frame: frame, reticle: reticle)
        }
        if subjectQ == .face {
            diag.faces = candidates.count
            if let b = best { diag.faceWidthPx = Double(b.sizePx); diag.yaw = b.yaw; diag.pitch = b.pitch }
            if let b = best { recognise(b, frame: frame, faces: candidates.count) }
        }
        let title = subjectQ.title.lowercased()

        /// Gives up on a followed subject after `lostAfter` SECONDS without seeing it (face or body).
        /// (This used to be 12 detections, which is only about 0.6 s: far too quick for a child who turns around.)
        func missed(_ box: CGRect, _ message: String) -> Outcome {
            if lastSeen == nil { lastSeen = frame.timestamp }
            let gone = frame.timestamp - (lastSeen ?? frame.timestamp)
            return Outcome(distance: nil, box: box, lost: tracking && gone > Self.lostAfter, state: message)
        }

        guard let best, !tracking || gap(best.rawBox) < 0.3 else {
            streak = 0
            // Face mode: no face found, so let the body carry the estimate (continuity).
            if subjectQ == .face, let carried = bodyCarry(frame, anchor: anchor, reticle: reticle) {
                lastSeen = frame.timestamp
                return carried
            }
            return missed(reticle, tracking ? "Looking for \(title)…" : "Searching for \(title)…")
        }
        misses = 0
        streak += 1
        if tracking { lockedPoint = CGPoint(x: best.rawBox.midX, y: best.rawBox.midY) }

        // Keep following the subject, but do not trust a misleading size (a head turned away looks
        // narrower). That is exactly where the body takes over.
        guard best.usable else {
            // A turned head is still the person's head: it is the best guide to which body is theirs.
            let head = CGPoint(x: best.rawBox.midX, y: best.rawBox.midY)
            if subjectQ == .face { lastFaceCenter = head; followBox = best.rawBox; followSeen = frame.timestamp }
            // Partly turned (up to about 50 degrees): keep following the FACE, relatively, so the estimate
            // carries on from the last straight-on distance without a jump. The body is for a head turned away.
            if subjectQ == .face, !lidar, best.turn < Self.partTurnLimit,
               let out = partlyTurned(best, frame: frame) {
                lastSeen = frame.timestamp
                return out
            }
            // The head is in view, so the body next to it is certainly this person: the body may take over even
            // when the last straight-on face was long ago (field, 30 Nov: a new person at the counter, looking
            // down and to the side, held a stale focus for 14 s because the last face was a different person).
            if subjectQ == .face, let carried = bodyCarry(frame, anchor: head, reticle: reticle, headVisible: true) {
                lastSeen = frame.timestamp
                return carried
            }
            // No body either. A briefly turned head keeps the last good distance (better than a guess). Turned
            // for longer, estimate from the turned face itself, corrected for looking narrower, at low trust.
            if subjectQ == .face, !lidar, frame.timestamp - lastFaceTime > Self.turnedFaceHold,
               let raw = sizeDistance(sizePx: best.sizePx, frame: frame) {
                lastSeen = frame.timestamp
                let d = Double(raw) * Self.headTurnCorrection(yaw: best.yaw, pitch: best.pitch)
                return Outcome(distance: Float(d), box: best.rawBox, confidence: Self.turnedFaceConfidence,
                               state: "Face turned: estimating from the side")
            }
            return missed(best.rawBox, "Face turned: holding focus")
        }

        lastSeen = frame.timestamp
        if subjectQ == .face {
            lastFaceCenter = CGPoint(x: best.rawBox.midX, y: best.rawBox.midY)
            followBox = best.rawBox
            followSeen = frame.timestamp
            lastFaceTime = frame.timestamp
            carryRef = nil                      // the face is back: the body hand-off is over
            turnedRef = nil
        }
        let distance = lidar
            ? sampleDepth(in: centralRegion(of: best.rawBox), frame: frame)
            : sizeDistance(sizePx: best.sizePx, frame: frame)
        if subjectQ == .face, let d = distance { lastFaceDistance = Double(d) }

        if subjectQ == .face, let d = distance { learnBridge(faceDistance: Double(d), frame: frame, anchor: anchor) }
        if subjectQ == .body, !lidar, let d = distance, !plausibleBody(Double(d), at: frame.timestamp) {
            return Outcome(distance: nil, box: best.rawBox, state: "Body turned: holding focus")
        }
        var out = Outcome(distance: distance, box: best.rawBox, confidence: best.confidence * rampUp(),
                          state: "Following \(title)")
        if subjectQ == .body, learnFromFaceQ { out.pairedFace = pairedFace(frame, body: best.rawBox) }
        return out
    }

    /// Solo Body calibration: the face that belongs to this body (its centre inside the body's box, grown a
    /// little), measured with the FACE width so it matches the Face calibration. Turned heads are skipped.
    private func pairedFace(_ frame: ARFrame, body: CGRect) -> Float? {
        guard !lidar else { return nil }
        let grown = body.insetBy(dx: -0.35 * body.width, dy: -0.35 * body.height)
        let faces = detect(.face, frame: frame).filter {
            $0.usable && grown.contains(CGPoint(x: $0.rawBox.midX, y: $0.rawBox.midY))
        }
        guard let face = faces.max(by: { $0.sizePx < $1.sizePx }) else { return nil }
        return sizeDistance(sizePx: face.sizePx, frame: frame, widthM: Self.storedWidth(for: .face) / 100.0, kind: .face)
    }

    // MARK: - Face to body continuity

    /// Every few face detections, also measure the body next to the face and remember how the two
    /// distance estimates relate (a ratio). That ratio is what lets the body stand in for the face
    /// later while keeping the user's face calibration valid.
    private func learnBridge(faceDistance: Double, frame: ARFrame, anchor: CGPoint) {
        guard !lidar else { return }
        // Until the ratio is known, try often (every 2nd detection). Afterwards just keep it fresh.
        faceCycles += 1
        guard faceCycles % (bridgeRatio == nil ? 2 : 6) == 0 else { return }
        guard let body = nearestBody(frame, anchor: anchor), let bodyD = bodyDistance(body, frame: frame) else { return }
        rememberBody(Double(bodyD), at: frame.timestamp)
        let ratio = faceDistance / Double(bodyD)
        guard ratio > 0.4, ratio < 2.5 else { return }
        bridgeRatio = bridgeRatio.map { 0.8 * $0 + 0.2 * ratio } ?? ratio
    }

    /// Face is missing or turned away: keep the distance going from the nearest body.
    ///
    /// Field test (child on a sofa): shoulder width is a poor ABSOLUTE measure for anyone who is not
    /// standing upright. Lying on one side or curled up, the shoulders overlap and the body read 2-3x too
    /// far. So the body is used RELATIVELY: at the hand-off it takes over at the last face distance, and
    /// afterwards only the change in its size moves the estimate. It is also kept within 1.6x of the last
    /// face distance, because a change of posture can change shoulder width a lot without the person
    /// moving. When there is no recent face to anchor to, the learned ratio (or 1.0, "approximate") is used.
    private func bodyCarry(_ frame: ARFrame, anchor: CGPoint, reticle: CGRect, headVisible: Bool = false) -> Outcome? {
        // Allowed within 10 s of the last good face, OR for as long as the body has been followed without
        // a break (clip 2: someone looking down at a phone for more than 10 s is still the same person).
        let recentFace = frame.timestamp - lastFaceTime < 10.0
        let unbroken = carryRef != nil && frame.timestamp - lastCarryTime < 1.5
        guard !lidar, recentFace || unbroken || headVisible,
              let body = nearestBody(frame, anchor: anchor), let bodyF = bodyDistance(body, frame: frame) else { return nil }
        // Allowed only because the head is in view: anything remembered belongs to an earlier moment (or
        // person), so start the hand-off afresh.
        if !recentFace && !unbroken { carryRef = nil }
        let bodyD = Double(bodyF)
        rememberBody(bodyD, at: frame.timestamp)
        var approximate = false
        var estimate: Double
        let torsoNow = body.torsoPx.map(Double.init)
        if var ref = carryRef {
            // Clip 3: turning sideways narrows the shoulders and read about 25 % too far. Torso length
            // (shoulders to hips) does not change when someone turns, so it is used whenever both the
            // reference and the current frame have it; shoulder width otherwise.
            if let t0 = ref.torso, let t = torsoNow, t > 0 {
                estimate = ref.distance * t0 / t
            } else {
                estimate = ref.distance * bodyD / max(ref.body, 0.05)    // relative change only
            }
            if ref.torso == nil, let t = torsoNow {
                ref.torso = t * estimate / ref.distance                 // start using torso without a jump
                carryRef = ref
            }
        } else {
            if let face = lastFaceDistance, frame.timestamp - lastFaceTime < 1.5 {
                estimate = face                                         // seamless hand-off
            } else if let ratio = bridgeRatio ?? bridgeHint {
                estimate = bodyD * ratio
            } else {
                estimate = bodyD
                approximate = true
            }
            carryRef = (estimate, bodyD, torsoNow)
        }
        if let face = lastFaceDistance, recentFace {     // a stale face (maybe someone else) is no guide
            estimate = min(max(estimate, face / 1.6), face * 1.6)
        }
        // Less trusted than a face, and a little less the longer the face stays away, but never below the
        // engine's 0.30 cut-off. (Clip 2: the old fade dropped body readings under the cut-off after about
        // 5 s, so the engine ignored a body it could plainly see and reported "Subject lost".)
        let fade = max(0.6, 1.0 - (frame.timestamp - lastFaceTime) / 20.0)
        let trust = approximate ? 0.45 : 0.7
        let confidence = max(approximate ? 0.32 : 0.36, min(body.confidence, 1.0) * trust * fade)
        lastCarryTime = frame.timestamp
        lastFaceCenter = CGPoint(x: body.rawBox.midX, y: body.rawBox.midY)   // follow the person as they move
        followBox = body.rawBox
        followSeen = frame.timestamp
        return Outcome(distance: Float(estimate), box: body.rawBox,
                       confidence: confidence, viaBody: true,
                       state: approximate ? "Face lost: following body (approximate)" : "Face lost: following body")
    }

    /// Centre mode, Face: applies `pickFace`, times a challenger, and forgets the previous person's
    /// distances when the face followed changes to someone else.
    private func chooseFace(_ faces: [Candidate], frame: ARFrame, reticle: CGRect) -> Candidate? {
        let now = frame.timestamp
        let pick = Self.pickFace(faces.map(\.rawBox), follow: followBox, sinceSeen: now - followSeen,
                                 centre: CGPoint(x: reticle.midX, y: reticle.midY))
        var index = pick.index
        if let c = pick.challenger {
            let p = CGPoint(x: faces[c].rawBox.midX, y: faces[c].rawBox.midY)
            if let ch = challenger, hypot(ch.point.x - p.x, ch.point.y - p.y) < 0.12 {
                challenger = (p, ch.since)
                if now - ch.since >= Self.challengeTime { index = c; challenger = nil }
            } else {
                challenger = (p, now)
            }
        } else {
            challenger = nil
        }
        guard let i = index else { return nil }
        let chosen = faces[i]
        // A face outside the followed zone is someone else: nothing remembered about the last person applies.
        if let zone = followBox?.insetBy(dx: -Self.teleportRadius, dy: -Self.teleportRadius),
           !zone.contains(CGPoint(x: chosen.rawBox.midX, y: chosen.rawBox.midY)) {
            newPerson()
        }
        return chosen
    }

    private func newPerson() {
        carryRef = nil
        turnedRef = nil
        turnBodyRef = nil
        bodyHistory.removeAll()
        bridgeRatio = nil
        lastFaceDistance = nil
        lastFaceTime = -100
        challenger = nil
    }

    /// A partly turned face (yaw between the straight-on limit and `partTurnLimit`). Continues from the last
    /// straight-on distance when there is one (seamless), otherwise from the turned face's own corrected size.
    private func partlyTurned(_ face: Candidate, frame: ARFrame) -> Outcome? {
        let now = frame.timestamp
        let size = Double(face.sizePx)
        guard size > 1 else { return nil }
        let corr = Self.headTurnCorrection(yaw: face.yaw, pitch: face.pitch)
        if now - lastTurnedTime > 1.5 { turnedRef = nil; turnBodyRef = nil }   // a new turn: start again
        var estimate: Double
        var trust = Self.partTurnConfidence
        if let ref = turnedRef {
            estimate = Self.partlyTurnedDistance(refDistance: ref.distance, refSize: ref.size, refCorr: ref.corr,
                                                 size: size, corr: corr)
        } else if let last = lastFaceDistance, now - lastFaceTime < 1.5 {
            estimate = last                                  // the turn just started: no jump
            turnedRef = (last, size, corr)
        } else if let raw = sizeDistance(sizePx: face.sizePx, frame: frame) {
            estimate = Double(raw) * corr                    // no straight-on face to continue from
            turnedRef = (estimate, size, corr)
            trust = Self.turnedFaceConfidence
        } else {
            return nil
        }
        // Second opinion from the shoulders. The face reference is NOT moved when they take over: once the hand
        // comes away the face box grows back and the face-relative estimate is right again by itself.
        let word = Self.turnWord(yaw: face.yaw, pitch: face.pitch)
        var state = "Following face (\(word))"
        if let shoulders = shoulderReading(frame, head: CGPoint(x: face.rawBox.midX, y: face.rawBox.midY)) {
            if let ref = turnBodyRef {
                if let veto = Self.shoulderVeto(face: estimate, faceAtRef: ref.face, bodyAtRef: ref.body, bodyNow: shoulders) {
                    estimate = veto
                    state = "Following face (\(word), checked by shoulders)"
                    diag.check = "veto"
                }
            } else {
                turnBodyRef = (shoulders, estimate)       // first shoulders of this turn: the reference
            }
        }
        if let last = lastFaceDistance, now - lastFaceTime < 10 {
            estimate = min(max(estimate, last / 1.6), last * 1.6)
        }
        lastTurnedTime = now
        return Outcome(distance: Float(estimate), box: face.rawBox, confidence: trust, state: state)
    }

    /// The shoulders' raw distance for the person whose head is at `head`: the median of the last three
    /// readings no older than `bodyFreshFor` (at least two needed). A new reading is taken at most every
    /// `bodyEvery`, and only while a head is partly turned (or by the existing face-body learning).
    private func shoulderReading(_ frame: ARFrame, head: CGPoint) -> Double? {
        guard !lidar else { return nil }
        let now = frame.timestamp
        let due = lastBody.map { now - $0.time >= Self.bodyEvery } ?? true
        if due, let body = nearestBody(frame, anchor: head), let d = bodyDistance(body, frame: frame) {
            rememberBody(Double(d), at: now)
        }
        let recent = bodyHistory.filter { now - $0.time <= Self.bodyFreshFor }.map { $0.raw }
        guard recent.count >= 2 else { return nil }
        return BodyFromFace.median(Array(recent.suffix(3)))
    }

    /// The body that belongs to the face (or head) at `anchor`.
    ///
    /// Bug fixed after field clip 1: this used to require the body to be BELOW the face. But these boxes
    /// are in the camera sensor's own orientation, not the screen's, so "below" depended on which way
    /// the phone was turned, and held one way round every body was rejected and the fallback never
    /// started. Now it is orientation-free: the head position must lie inside the body's box, or close to
    /// it (the box is grown by 35 % each side, because with the back turned the head points are often
    /// missing and the box stops at the shoulders). With several people, the closest one wins.
    private func nearestBody(_ frame: ARFrame, anchor: CGPoint) -> Candidate? {
        let bodies = detect(.body, frame: frame)
        func touches(_ r: CGRect) -> Bool {
            r.insetBy(dx: -0.35 * r.width, dy: -0.35 * r.height).contains(anchor)
        }
        func centreGap(_ r: CGRect) -> CGFloat { hypot(r.midX - anchor.x, r.midY - anchor.y) }
        return bodies.filter { touches($0.rawBox) }.min { centreGap($0.rawBox) < centreGap($1.rawBox) }
    }

    private func bodyDistance(_ body: Candidate, frame: ARFrame) -> Float? {
        sizeDistance(sizePx: body.sizePx, frame: frame, widthM: Self.storedWidth(for: .body) / 100.0, kind: .body)
    }

    /// Turning only ever makes a body part look SMALLER, never bigger. So when shoulder width shrinks
    /// but torso length or head height does not, the person turned rather than moved away. The size used
    /// is the biggest of the three (each converted to "shoulder units" with this person's own proportion),
    /// so a sideways turn holds the distance while stepping back (everything shrinks) still moves it.
    /// The head cue is noisier, so it only takes over when it clearly says "turned" (20 % more). Facing
    /// the camera the result equals plain shoulder width, so existing Body marks stay valid.
    private func turnProofSize(shoulder: CGFloat, torso: CGFloat?, head: CGFloat?) -> CGFloat {
        var size = shoulder
        if let torso {
            let ratio = Double(torso / max(shoulder, 1))
            // Learn only from frames that look square-on; a sideways frame has a much larger ratio.
            if ratio < torsoPerShoulder * 1.1 {
                torsoPerShoulder = min(max(torsoPerShoulder + 0.03 * (ratio - torsoPerShoulder), 0.9), 1.8)
            }
            size = max(size, torso / CGFloat(torsoPerShoulder))
        }
        if let head {
            let ratio = Double(head / max(shoulder, 1))
            if ratio < headPerShoulder * 1.1 {
                headPerShoulder = min(max(headPerShoulder + 0.03 * (ratio - headPerShoulder), 0.25), 0.9)
            }
            let fromHead = head / CGFloat(headPerShoulder)
            if fromHead > shoulder * 1.2 { size = max(size, fromHead) }
        }
        return size
    }

    /// People don't teleport. In Body mode a reading that implies moving faster than about 2.5 m/s (plus a
    /// 15 % allowance for noise) from the last accepted distance is treated as a misleading pose (turned,
    /// half out of frame) and focus holds instead. After 4 s of disagreement the new value is believed,
    /// in case the person really did move while the pose looked odd.
    private func plausibleBody(_ d: Double, at t: TimeInterval) -> Bool {
        guard let last = lastBodyAccepted, t - last.t < 4.0 else {
            lastBodyAccepted = (d, t)
            return true
        }
        let allowed = 0.15 * last.d + 2.5 * min(t - last.t, 1.0)
        if abs(d - last.d) <= allowed {
            lastBodyAccepted = (d, t)
            return true
        }
        return false
    }

    private func detect(_ kind: Subject, frame: ARFrame) -> [Candidate] {
        let orientation = self.orientation

        // Tell Vision which way is up so it finds upright subjects.
        let imageOrientation: CGImagePropertyOrientation
        switch orientation {
        case .portrait: imageOrientation = .right
        case .portraitUpsideDown: imageOrientation = .left
        case .landscapeLeft: imageOrientation = .down
        default: imageOrientation = .up
        }
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.capturedImage,
                                            orientation: imageOrientation, options: [:])

        // Vision's boxes are in the upright image. Map them back to the raw sensor image.
        let resolution = frame.camera.imageResolution
        let upright = orientation.isPortrait ? CGSize(width: resolution.height, height: resolution.width) : resolution
        let toRaw = frame.displayTransform(for: orientation, viewportSize: upright).inverted()

        func raw(_ b: CGRect) -> CGRect {   // b: Vision box, origin bottom-left
            CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height).applying(toRaw)
        }

        switch kind {
        case .face:
            let request = VNDetectFaceRectanglesRequest()
            request.revision = VNDetectFaceRectanglesRequestRevision3    // reports pitch (looking down/up) too
            try? handler.perform([request])
            return (request.results ?? []).map { face -> Candidate in
                var c = Candidate(rawBox: raw(face.boundingBox), sizePx: face.boundingBox.width * upright.width)
                // A head turned more than about 25 degrees looks narrower, which reads as further away.
                // Looking down or up does the same, so both count (`headTurn`).
                let yaw = abs(face.yaw?.doubleValue ?? 0)
                let pitch = face.pitch?.doubleValue ?? 0
                let turn = DepthTracker.headTurn(yaw: yaw, pitch: pitch)
                c.yaw = yaw
                c.pitch = pitch
                c.turn = turn
                c.visionBox = face.boundingBox
                c.orient = imageOrientation
                c.usable = turn < 0.45
                c.confidence = Double(face.confidence) * sizeFactor(c.sizePx) * (1.0 - 0.6 * min(1.0, turn / 0.45))
                return c
            }

        case .animal:
            let request = VNRecognizeAnimalsRequest()
            try? handler.perform([request])
            return (request.results ?? []).map { animal -> Candidate in
                var c = Candidate(rawBox: raw(animal.boundingBox), sizePx: animal.boundingBox.width * upright.width)
                c.confidence = Double(animal.confidence) * sizeFactor(c.sizePx)
                return c
            }

        case .body:
            let request = VNDetectHumanBodyPoseRequest()
            try? handler.perform([request])
            var out: [Candidate] = []
            for observation in request.results ?? [] {
                guard let points = try? observation.recognizedPoints(.all),
                      let left = points[.leftShoulder], let right = points[.rightShoulder],
                      left.confidence > 0.3, right.confidence > 0.3 else { continue }
                let shoulderPx = hypot((left.location.x - right.location.x) * upright.width,
                                       (left.location.y - right.location.y) * upright.height)
                guard shoulderPx > 8 else { continue }

                let visible = points.values.filter { $0.confidence > 0.2 }.map { $0.location }
                let xs = visible.map { $0.x }, ys = visible.map { $0.y }
                guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { continue }
                let box = CGRect(x: x0, y: y0, width: max(x1 - x0, 0.02), height: max(y1 - y0, 0.02))
                var c = Candidate(rawBox: raw(box), sizePx: shoulderPx)
                c.confidence = Double(min(left.confidence, right.confidence)) * sizeFactor(shoulderPx)
                // Torso length does not shrink when the person turns sideways (shoulder width does).
                if let lh = points[.leftHip], let rh = points[.rightHip], lh.confidence > 0.3, rh.confidence > 0.3 {
                    let sx = (left.location.x + right.location.x) / 2, sy = (left.location.y + right.location.y) / 2
                    let hx = (lh.location.x + rh.location.x) / 2, hy = (lh.location.y + rh.location.y) / 2
                    let torso = hypot((sx - hx) * upright.width, (sy - hy) * upright.height)
                    if torso > 8 { c.torsoPx = torso }
                }
                // Neck to the highest visible head point (nose, eyes or ears). Like torso length, this does
                // not shrink when the person turns sideways, and unlike the hips it is still in the picture
                // close up (field test: sideways at 1.1 m with the hips out of frame read 6-10 m).
                let neck = CGPoint(x: (left.location.x + right.location.x) / 2, y: (left.location.y + right.location.y) / 2)
                let headPoints: [VNHumanBodyPoseObservation.JointName] = [.nose, .leftEye, .rightEye, .leftEar, .rightEar]
                let headPx = headPoints.compactMap { points[$0] }.filter { $0.confidence > 0.3 }
                    .map { hypot(($0.location.x - neck.x) * upright.width, ($0.location.y - neck.y) * upright.height) }
                    .max()
                c.sizePx = turnProofSize(shoulder: shoulderPx, torso: c.torsoPx, head: headPx.flatMap { $0 > 6 ? $0 : nil })
                out.append(c)
            }
            return out

        case .object:
            return []
        }
    }

    // MARK: - Distance

    /// Pinhole model: distance = focal length (px) x real width / width in pixels.
    /// `kind`: which subject the width belongs to (default: the current mode), for the adult/child scale.
    private func sizeDistance(sizePx: CGFloat, frame: ARFrame, widthM override: Double? = nil,
                              kind: Subject? = nil) -> Float? {
        guard sizePx > 4 else { return nil }
        let focalPx = Double(frame.camera.intrinsics[0][0])   // the camera's own intrinsics, in pixels
        let width = (override ?? widthM) * personQ.scale(for: kind ?? subjectQ)
        let metres = focalPx * width / Double(sizePx)
        return (metres >= 0.15 && metres <= 50) ? Float(metres) : nil
    }

    private func centralRegion(of box: CGRect) -> CGRect {
        box.insetBy(dx: box.width * 0.25, dy: box.height * 0.25)
    }

    /// Percentile of the valid LiDAR depth samples in `region` (normalised, top-left origin).
    /// Using the 40th percentile favours the subject over background inside the box.
    private func sampleDepth(in region: CGRect, frame: ARFrame) -> Float? {
        guard let sceneDepth = frame.sceneDepth else { return nil }
        let depthMap = sceneDepth.depthMap
        let confidenceMap = sceneDepth.confidenceMap

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        if let confidenceMap { CVPixelBufferLockBaseAddress(confidenceMap, .readOnly) }
        defer { if let confidenceMap { CVPixelBufferUnlockBaseAddress(confidenceMap, .readOnly) } }

        let width = CVPixelBufferGetWidth(depthMap)
        let height = CVPixelBufferGetHeight(depthMap)
        guard let depthBase = CVPixelBufferGetBaseAddress(depthMap) else { return nil }
        let depthStride = CVPixelBufferGetBytesPerRow(depthMap) / MemoryLayout<Float32>.stride
        let depths = depthBase.assumingMemoryBound(to: Float32.self)

        var confidences: UnsafeMutablePointer<UInt8>?
        var confidenceStride = 0
        if let confidenceMap, let base = CVPixelBufferGetBaseAddress(confidenceMap) {
            confidences = base.assumingMemoryBound(to: UInt8.self)
            confidenceStride = CVPixelBufferGetBytesPerRow(confidenceMap)
        }

        var x0 = max(0, Int((region.minX * CGFloat(width)).rounded(.down)))
        var x1 = min(width - 1, Int((region.maxX * CGFloat(width)).rounded(.up)))
        var y0 = max(0, Int((region.minY * CGFloat(height)).rounded(.down)))
        var y1 = min(height - 1, Int((region.maxY * CGFloat(height)).rounded(.up)))
        if x1 - x0 < 2 { x0 = max(0, x0 - 1); x1 = min(width - 1, x1 + 1) }
        if y1 - y0 < 2 { y0 = max(0, y0 - 1); y1 = min(height - 1, y1 + 1) }
        guard x1 >= x0, y1 >= y0 else { return nil }

        var values: [Float] = []
        values.reserveCapacity((x1 - x0 + 1) * (y1 - y0 + 1))
        for y in y0...y1 {
            for x in x0...x1 {
                let d = depths[y * depthStride + x]
                guard d.isFinite, d >= Self.minRange, d <= Self.maxRange else { continue }
                if let confidences, confidences[y * confidenceStride + x] < UInt8(ARConfidenceLevel.medium.rawValue) { continue }
                values.append(d)
            }
        }
        guard values.count >= 4 else { return nil }
        values.sort()
        return values[Int(Float(values.count - 1) * 0.4)]
    }
}
