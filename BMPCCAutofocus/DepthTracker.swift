import ARKit
import Vision
import UIKit

/// Measures the distance to your subject and follows it.
///
/// - `.lidar` (iPhone Pro models): reads LiDAR depth and follows a tapped subject with Vision.
/// - `.face` (phones without LiDAR, such as the iPhone 14): finds faces with Vision and estimates
///   distance from the face's apparent size and the camera's focal length. It only works on faces
///   and is less precise, so calibrate with the person you will actually film.
///
/// Everything is computed in the camera image's own (landscape sensor) orientation. Only the
/// on-screen overlay and the tap position are converted using ARFrame.displayTransform.
final class DepthTracker: NSObject, ObservableObject, ARSessionDelegate {
    enum Mode { case lidar, face }
    enum Target { case center, tracked }

    @Published private(set) var mode: Mode = .lidar
    @Published private(set) var status = "Starting…"
    @Published private(set) var target: Target = .center
    /// Rectangle to draw over the camera view, in view points.
    @Published private(set) var overlayRect: CGRect?
    @Published private(set) var hasDepth = false

    /// Face mode only: the width of a face box in centimetres that the distance estimate assumes.
    @Published var faceWidthCm: Double = DepthTracker.storedFaceWidthCm() {
        didSet {
            UserDefaults.standard.set(faceWidthCm, forKey: "settings.faceWidthCm")
            let metres = faceWidthCm / 100.0
            queue.async { [weak self] in self?.faceWidthM = metres }
        }
    }

    /// Called on the main thread ~30x per second. `nil` means no valid reading this frame.
    var onDistance: ((Double?, TimeInterval) -> Void)?

    // Set from the main thread by the AR view.
    var viewportSize: CGSize = .zero
    var orientation: UIInterfaceOrientation = .landscapeRight

    /// LiDAR is only reliable at roughly 0.2 to 5 m.
    static let minRange: Float = 0.2
    static let maxRange: Float = 5.0

    private static func storedFaceWidthCm() -> Double {
        UserDefaults.standard.object(forKey: "settings.faceWidthCm") as? Double ?? 15.0
    }

    private let queue = DispatchQueue(label: "depth.processing", qos: .userInitiated)
    private let sequenceHandler = VNSequenceRequestHandler()
    private weak var session: ARSession?

    // Touched only on `queue`.
    private var request: VNTrackObjectRequest?
    private var pendingSeed: CGPoint?      // normalised image coords, origin top-left
    private var lockedPoint: CGPoint?      // face mode: where the followed face was last seen
    private var tracking = false
    private var faceMisses = 0
    private var faceWidthM: Double = DepthTracker.storedFaceWidthCm() / 100.0
    private var frameCount = 0

    func attach(_ session: ARSession) {
        self.session = session
        session.delegateQueue = queue
        session.delegate = self

        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics = .sceneDepth
            mode = .lidar
            status = "Measuring screen centre (LiDAR)"
        } else {
            mode = .face
            status = "No LiDAR: measuring faces by size"
        }
        session.run(config)
    }

    // MARK: - Choosing the subject

    /// Main thread. `point` is in the AR view's coordinate space.
    func selectTarget(atViewPoint point: CGPoint) {
        guard let frame = session?.currentFrame, viewportSize.width > 0, viewportSize.height > 0 else { return }
        let toView = frame.displayTransform(for: orientation, viewportSize: viewportSize)
        let normalizedView = CGPoint(x: point.x / viewportSize.width, y: point.y / viewportSize.height)
        let image = normalizedView.applying(toView.inverted())
        target = .tracked
        status = mode == .face ? "Following face" : "Tracking subject"
        queue.async { [weak self] in
            self?.pendingSeed = image
            self?.lockedPoint = image
            self?.tracking = true
            self?.faceMisses = 0
            self?.request = nil
        }
    }

    func clearTarget() {
        target = .center
        status = mode == .face ? "Following the face nearest the centre" : "Measuring screen centre (LiDAR)"
        queue.async { [weak self] in self?.resetTracking() }
    }

    private func resetTracking() {
        pendingSeed = nil
        lockedPoint = nil
        tracking = false
        faceMisses = 0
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
        guard frameCount % 2 == 0 else { return }   // ~30 Hz is plenty for focus

        let outcome = mode == .lidar ? measureLidar(frame) : measureFace(frame)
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

    // MARK: - LiDAR measurement

    private func measureLidar(_ frame: ARFrame) -> Outcome {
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

        let region: CGRect
        let drawBox: CGRect
        if let box {
            drawBox = box
            region = box.insetBy(dx: box.width * 0.25, dy: box.height * 0.25)   // central half
        } else {
            drawBox = CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08)
            region = CGRect(x: 0.485, y: 0.48, width: 0.03, height: 0.04)
        }
        let distance = lost ? nil : sampleDepth(in: region, frame: frame)
        return Outcome(distance: distance, box: drawBox, lost: lost)
    }

    /// Percentile of the valid depth samples in `region` (normalised, top-left origin).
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

    // MARK: - Face-size measurement (no LiDAR)

    private func measureFace(_ frame: ARFrame) -> Outcome {
        let orientation = self.orientation
        let reticle = CGRect(x: 0.47, y: 0.46, width: 0.06, height: 0.08)

        // Tell Vision which way is up so it finds upright faces.
        let imageOrientation: CGImagePropertyOrientation
        switch orientation {
        case .portrait: imageOrientation = .right
        case .portraitUpsideDown: imageOrientation = .left
        case .landscapeLeft: imageOrientation = .down
        default: imageOrientation = .up
        }

        let faceRequest = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.capturedImage, orientation: imageOrientation, options: [:])
        try? handler.perform([faceRequest])
        let faces = faceRequest.results ?? []

        // Vision's boxes are in the upright image. Map them back to the raw sensor image.
        let resolution = frame.camera.imageResolution
        let upright = orientation.isPortrait ? CGSize(width: resolution.height, height: resolution.width) : resolution
        let toRaw = frame.displayTransform(for: orientation, viewportSize: upright).inverted()

        let candidates: [(raw: CGRect, widthPx: CGFloat)] = faces.map { face in
            let b = face.boundingBox   // origin bottom-left
            let uprightTopLeft = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            return (uprightTopLeft.applying(toRaw), b.width * upright.width)
        }

        let anchor = lockedPoint ?? CGPoint(x: 0.5, y: 0.5)
        func gap(_ r: CGRect) -> CGFloat { hypot(r.midX - anchor.x, r.midY - anchor.y) }
        let best = candidates.min { gap($0.raw) < gap($1.raw) }

        guard let best, !tracking || gap(best.raw) < 0.3 else {
            faceMisses += 1
            // Ride out a brief dropout before giving up on a followed face (~1 s).
            return Outcome(distance: nil, box: reticle, lost: tracking && faceMisses > 15)
        }
        faceMisses = 0
        if tracking { lockedPoint = CGPoint(x: best.raw.midX, y: best.raw.midY) }

        // Pinhole model: distance = focal length (px) * real width / width in pixels.
        let focalPx = Double(frame.camera.intrinsics[0][0])
        let metres = focalPx * faceWidthM / Double(best.widthPx)
        let distance: Float? = (metres >= 0.25 && metres <= 20) ? Float(metres) : nil
        return Outcome(distance: distance, box: best.raw, lost: false)
    }
}
