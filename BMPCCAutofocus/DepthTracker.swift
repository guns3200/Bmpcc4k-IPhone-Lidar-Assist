import ARKit
import Vision
import UIKit

/// Reads LiDAR depth from ARKit and follows a subject you tap on.
/// With no subject selected it measures the centre of the screen.
///
/// Everything is computed in the camera image's own (landscape sensor) orientation, so the
/// Vision tracker and the depth map line up without any rotation maths. Only the on-screen
/// overlay and the tap position are converted using ARFrame.displayTransform.
final class DepthTracker: NSObject, ObservableObject, ARSessionDelegate {
    enum Target { case center, tracked }

    @Published private(set) var status = "Starting…"
    @Published private(set) var target: Target = .center
    /// Rectangle to draw over the camera view, in view points.
    @Published private(set) var overlayRect: CGRect?
    @Published private(set) var hasDepth = false

    /// Called on the main thread ~30x per second. `nil` means no valid reading this frame.
    var onDistance: ((Double?, TimeInterval) -> Void)?

    // Set from the main thread by the AR view.
    var viewportSize: CGSize = .zero
    var orientation: UIInterfaceOrientation = .landscapeRight

    /// LiDAR is only reliable out to roughly 5 m.
    static let minRange: Float = 0.2
    static let maxRange: Float = 5.0

    private let queue = DispatchQueue(label: "depth.processing", qos: .userInitiated)
    private let sequenceHandler = VNSequenceRequestHandler()
    private weak var session: ARSession?

    // Touched only on `queue`.
    private var request: VNTrackObjectRequest?
    private var pendingSeed: CGPoint?   // normalised image coords, origin top-left
    private var frameCount = 0

    func attach(_ session: ARSession) {
        self.session = session
        session.delegateQueue = queue
        session.delegate = self
        guard ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) else {
            status = "This iPhone has no LiDAR scanner"
            return
        }
        let config = ARWorldTrackingConfiguration()
        config.frameSemantics = .sceneDepth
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
        status = "Tracking subject"
        queue.async { [weak self] in
            self?.pendingSeed = image
            self?.request = nil
        }
    }

    func clearTarget() {
        target = .center
        status = "Measuring screen centre"
        queue.async { [weak self] in
            self?.pendingSeed = nil
            self?.request = nil
        }
    }

    // MARK: - ARSessionDelegate (runs on `queue`)

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        frameCount += 1
        guard frameCount % 2 == 0 else { return }   // ~30 Hz is plenty for focus

        var box: CGRect? // normalised image coords, origin top-left
        var lostSubject = false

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
                    lostSubject = true
                }
            } catch {
                lostSubject = true
            }
            if lostSubject { request = nil }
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

        let distance = lostSubject ? nil : sampleDepth(in: region, frame: frame)
        let toView = frame.displayTransform(for: orientation, viewportSize: viewportSize)
        let size = viewportSize
        let overlay = drawBox.applying(toView).applying(CGAffineTransform(scaleX: size.width, y: size.height))
        let timestamp = frame.timestamp

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.overlayRect = overlay
            self.hasDepth = distance != nil
            if lostSubject {
                self.target = .center
                self.status = "Lost subject, tap to pick again"
            }
            self.onDistance?(distance.map(Double.init), timestamp)
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        DispatchQueue.main.async { self.status = "AR error: \(error.localizedDescription)" }
    }

    // MARK: - Depth sampling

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
}
