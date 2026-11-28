import ARKit
import Vision
import UIKit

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
        case .face: return 12...18
        case .body: return 30...55
        case .animal: return 15...80
        case .object: return 3...100
        }
    }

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
        case .body: return "Measured between the shoulders, so turning sideways makes the person read further away. Keep both shoulders in view."
        case .animal: return "Finds cats and dogs. Set the animal's width front-on, and calibrate with the animal you will film."
        case .object: return "Estimated from how big the object looks. Calibrate with the same object, and set its approximate width."
        }
    }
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
        }
    }

    /// Called on the main thread ~20-30x per second. `nil` means no valid reading.
    var onDistance: ((Double?, TimeInterval) -> Void)?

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
        Subject(rawValue: UserDefaults.standard.string(forKey: "settings.subject") ?? "") ?? .face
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
    private var lidar = false
    private var request: VNTrackObjectRequest?
    private var pendingSeed: CGPoint?      // normalised image coords, origin top-left
    private var lockedPoint: CGPoint?      // where the followed subject was last seen
    private var tracking = false
    private var misses = 0
    private var frameCount = 0

    func attach(_ session: ARSession) {
        self.session = session
        session.delegateQueue = queue
        session.delegate = self

        let config = ARWorldTrackingConfiguration()
        let hasDepthSensor = ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth)
        if hasDepthSensor { config.frameSemantics = .sceneDepth }
        hasLiDAR = hasDepthSensor
        let sensor = hasDepthSensor
        queue.async { [weak self] in self?.lidar = sensor }
        status = hasDepthSensor ? "Measuring with LiDAR" : "No LiDAR: measuring by size"
        session.run(config)
    }

    // MARK: - Choosing what to follow

    func setSubject(_ s: Subject) {
        guard s != subject else { return }
        subject = s
        UserDefaults.standard.set(s.rawValue, forKey: "settings.subject")
        assumedWidthCm = Self.storedWidth(for: s)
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
            self?.request = nil
        }
    }

    func clearTarget() {
        target = .center
        status = hasLiDAR ? "Measuring with LiDAR" : "Measuring \(subject.title.lowercased()) size"
        queue.async { [weak self] in self?.resetTracking() }
    }

    private func resetTracking() {
        pendingSeed = nil
        lockedPoint = nil
        tracking = false
        misses = 0
        request = nil
    }

    // MARK: - ARSessionDelegate (runs on `queue`)

    private struct Outcome {
        var distance: Float?
        var box: CGRect       // normalised image coords, origin top-left
        var lost = false
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameCount += 1
        // Object tracking is cheap. The detectors are heavier, so run them less often.
        guard frameCount % (subjectQ == .object ? 2 : 3) == 0 else { return }

        let reticle = CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08)
        let outcome = subjectQ == .object ? measureObject(frame, reticle: reticle)
                                          : measureDetected(frame, reticle: reticle)
        if outcome.lost { resetTracking() }

        let toView = frame.displayTransform(for: orientation, viewportSize: viewportSize)
        let size = viewportSize
        let overlay = outcome.box.applying(toView).applying(CGAffineTransform(scaleX: size.width, y: size.height))
        let timestamp = frame.timestamp
        let distance = outcome.distance
        let lost = outcome.lost

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.overlayRect = overlay
            self.hasDepth = distance != nil
            if lost {
                self.target = .center
                self.status = "Lost subject, tap to pick again"
            }
            self.onDistance?(distance.map(Double.init), timestamp)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.status = "AR error: \(error.localizedDescription)" }
    }

    // MARK: - Object (tap to track)

    private func measureObject(_ frame: ARFrame, reticle: CGRect) -> Outcome {
        var box: CGRect?
        var lost = false

        if let seed = pendingSeed {
            pendingSeed = nil
            let w: CGFloat = 0.10, h: CGFloat = 0.1333
            let vision = CGRect(x: seed.x - w / 2, y: (1 - seed.y) - h / 2, width: w, height: h)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            if !vision.isNull, vision.width > 0.02, vision.height > 0.02 {
                let req = VNTrackObjectRequest(detectedObjectObservation: VNDetectedObjectObservation(boundingBox: vision))
                req.trackingLevel = .fast
                request = req
            }
        }

        if let req = request {
            do {
                try sequenceHandler.perform([req], on: frame.capturedImage, orientation: .up)
                if let obs = req.results?.first as? VNDetectedObjectObservation, obs.confidence > 0.25 {
                    req.inputObservation = obs
                    let b = obs.boundingBox
                    box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
                } else {
                    lost = true
                }
            } catch {
                lost = true
            }
        }

        if lost { return Outcome(distance: nil, box: reticle, lost: true) }

        if let box {
            if lidar {
                return Outcome(distance: sampleDepth(in: centralRegion(of: box), frame: frame), box: box)
            }
            let res = frame.camera.imageResolution
            let sizePx = (box.width * res.width * box.height * res.height).squareRoot()
            return Outcome(distance: sizeDistance(sizePx: sizePx, frame: frame), box: box)
        }

        // Nothing tapped yet: LiDAR can still read the centre, other phones can't.
        if lidar {
            let region = CGRect(x: 0.485, y: 0.48, width: 0.03, height: 0.04)
            return Outcome(distance: sampleDepth(in: region, frame: frame), box: reticle)
        }
        return Outcome(distance: nil, box: reticle)
    }

    // MARK: - Face, body, animal (found automatically)

    private struct Candidate {
        var rawBox: CGRect     // normalised image coords, origin top-left, sensor orientation
        var sizePx: CGFloat    // the width used for the distance estimate
    }

    private func measureDetected(_ frame: ARFrame, reticle: CGRect) -> Outcome {
        let candidates = detect(subjectQ, frame: frame)
        let anchor = lockedPoint ?? CGPoint(x: 0.5, y: 0.5)
        func gap(_ r: CGRect) -> CGFloat { hypot(r.midX - anchor.x, r.midY - anchor.y) }
        let best = candidates.min { gap($0.rawBox) < gap($1.rawBox) }

        guard let best, !tracking || gap(best.rawBox) < 0.3 else {
            misses += 1
            // Ride out a brief dropout before giving up on a followed subject (~1 s).
            return Outcome(distance: nil, box: reticle, lost: tracking && misses > 12)
        }
        misses = 0
        if tracking { lockedPoint = CGPoint(x: best.rawBox.midX, y: best.rawBox.midY) }

        let distance = lidar
            ? sampleDepth(in: centralRegion(of: best.rawBox), frame: frame)
            : sizeDistance(sizePx: best.sizePx, frame: frame)
        return Outcome(distance: distance, box: best.rawBox)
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
            try? handler.perform([request])
            return (request.results ?? []).map {
                Candidate(rawBox: raw($0.boundingBox), sizePx: $0.boundingBox.width * upright.width)
            }

        case .animal:
            let request = VNRecognizeAnimalsRequest()
            try? handler.perform([request])
            return (request.results ?? []).map {
                Candidate(rawBox: raw($0.boundingBox), sizePx: $0.boundingBox.width * upright.width)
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
                out.append(Candidate(rawBox: raw(box), sizePx: shoulderPx))
            }
            return out

        case .object:
            return []
        }
    }

    // MARK: - Distance

    /// Pinhole model: distance = focal length (px) x real width / width in pixels.
    private func sizeDistance(sizePx: CGFloat, frame: ARFrame) -> Float? {
        guard sizePx > 4 else { return nil }
        let focalPx = Double(frame.camera.intrinsics[0][0])
        let metres = focalPx * widthM / Double(sizePx)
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
