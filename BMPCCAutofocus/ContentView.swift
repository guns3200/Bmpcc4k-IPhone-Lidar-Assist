import SwiftUI
import RealityKit
import ARKit

// MARK: - AR camera view

final class TrackingARView: ARView {
    var onLayout: ((CGSize, UIInterfaceOrientation) -> Void)?

    override func layoutSubviews() {
        super.layoutSubviews()
        let orientation = window?.windowScene?.interfaceOrientation ?? .landscapeRight
        onLayout?(bounds.size, orientation)
    }
}

struct ARContainer: UIViewRepresentable {
    let tracker: DepthTracker

    func makeUIView(context: Context) -> TrackingARView {
        let view = TrackingARView(frame: .zero)
        view.automaticallyConfigureSession = false
        view.onLayout = { size, orientation in
            tracker.viewportSize = size
            tracker.orientation = orientation
        }
        view.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator,
                                                         action: #selector(Coordinator.tapped(_:))))
        tracker.attach(view.session)
        return view
    }

    func updateUIView(_ uiView: TrackingARView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(tracker: tracker) }

    final class Coordinator: NSObject {
        let tracker: DepthTracker
        init(tracker: DepthTracker) { self.tracker = tracker }

        @objc func tapped(_ gesture: UITapGestureRecognizer) {
            tracker.selectTarget(atViewPoint: gesture.location(in: gesture.view))
        }
    }
}

// MARK: - Main screen

struct ContentView: View {
    @ObservedObject var controller: FocusController
    @State private var showCamera = false
    @State private var showCalibration = false

    var body: some View {
        ZStack {
            ARContainer(tracker: controller.tracker)
                .ignoresSafeArea()
            ReticleOverlay(tracker: controller.tracker, active: controller.autofocusOn)
                .allowsHitTesting(false)
            VStack {
                TopBar(controller: controller, camera: controller.camera, tracker: controller.tracker)
                Spacer()
                BottomBar(controller: controller,
                          showCamera: $showCamera,
                          showCalibration: $showCalibration)
            }
            .padding()
        }
        .sheet(isPresented: $showCamera) { CameraSheet(camera: controller.camera) }
        .sheet(isPresented: $showCalibration) {
            CalibrationSheet(controller: controller, camera: controller.camera)
        }
    }
}

struct ReticleOverlay: View {
    @ObservedObject var tracker: DepthTracker
    let active: Bool

    var body: some View {
        GeometryReader { _ in
            if let r = tracker.overlayRect {
                RoundedRectangle(cornerRadius: 6)
                    .stroke(color, lineWidth: 2.5)
                    .frame(width: max(r.width, 24), height: max(r.height, 24))
                    .position(x: r.midX, y: r.midY)
            }
        }
        .ignoresSafeArea()
    }

    private var color: Color {
        if !tracker.hasDepth { return .orange }
        return active ? .green : .white
    }
}

struct TopBar: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @ObservedObject var tracker: DepthTracker

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(cameraText, systemImage: camera.state == .connected ? "link" : "link.badge.plus")
                Spacer()
                if let d = controller.distance {
                    Text(String(format: "%.2f m", d)).monospacedDigit().font(.title3.bold())
                } else {
                    Text("— m").font(.title3.bold())
                }
            }
            HStack {
                Text(controller.activeProfile.name)
                if let mm = camera.reportedZoomMM { Text("\(mm) mm") }
                Spacer()
                Text(String(format: "focus %.3f", controller.commandedFocus)).monospacedDigit()
            }
            Text(tracker.status).font(.footnote).foregroundStyle(.secondary)
            .font(.footnote)
            .foregroundStyle(.secondary)
            if let error = camera.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var cameraText: String {
        switch camera.state {
        case .connected: return camera.connectedName ?? "Connected"
        case .connecting: return "Connecting…"
        case .scanning: return "Scanning…"
        case .bluetoothOff: return "Bluetooth off"
        case .idle: return "No camera"
        }
    }
}

struct BottomBar: View {
    @ObservedObject var controller: FocusController
    @Binding var showCamera: Bool
    @Binding var showCalibration: Bool

    var body: some View {
        VStack(spacing: 10) {
            if !controller.focusMap.isUsable {
                Text("Add at least 2 calibration points to enable autofocus")
                    .font(.footnote).foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
                    .buttonStyle(.bordered)
                Button { showCalibration = true } label: { Label("Calibrate", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.bordered)
                if controller.tracker.target == .tracked {
                    Button { controller.tracker.clearTarget() } label: { Label("Centre", systemImage: "scope") }
                        .buttonStyle(.bordered)
                }
                Spacer()
                Toggle(isOn: $controller.autofocusOn) { Text("AF").font(.headline) }
                    .toggleStyle(.button)
                    .tint(.green)
                    .disabled(!controller.focusMap.isUsable || controller.camera.state != .connected)
            }
            Text(controller.tracker.mode == .face
                 ? "No LiDAR: tap a face to follow it"
                 : "Tap the picture to lock onto a subject")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Camera connection

struct CameraSheet: View {
    @ObservedObject var camera: BMDCamera
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("On the camera: Setup → Bluetooth → turn on, then Pair. When iOS asks, enter the 6-digit PIN shown on the camera.")
                        .font(.footnote)
                }
                if camera.state == .connected {
                    Section("Connected") {
                        Text(camera.connectedName ?? "Blackmagic camera")
                        LabeledContent("Focus write", value: camera.lastWriteStatus)
                        LabeledContent("Write mode", value: camera.selectedWriteMode)
                        LabeledContent("Commands sent", value: "\(camera.writeCount)")
                        LabeledContent("State packets", value: "\(camera.notificationCount)")
                        LabeledContent("Focus updates", value: "\(camera.focusUpdateCount)")
                        LabeledContent("Camera focus", value: camera.reportedFocus.map { String(format: "%.3f", $0) } ?? "Not reported")
                        LabeledContent("Reported zoom", value: camera.reportedZoomMM.map { "\($0) mm" } ?? "Not reported")
                        LabeledContent("Last notification", value: camera.lastNotificationAt.map { DateFormatter.localizedString(from: $0, dateStyle: .none, timeStyle: .medium) } ?? "None")
                        Text("Firmware version is not exposed by this Bluetooth service. The app uses the characteristic capabilities reported by the camera and does not guess firmware-specific command formats.")
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Disconnect", role: .destructive) { camera.disconnect() }
                    }
                    Section("Connection log") {
                        if camera.diagnosticLines.isEmpty {
                            Text("No diagnostic events yet").foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(camera.diagnosticLines.enumerated()), id: \.offset) { _, line in
                                Text(line).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                            }
                        }
                    }
                }
                Section("Cameras found") {
                    ForEach(camera.cameras) { c in
                        Button { camera.connect(c.id); dismiss() } label: {
                            HStack { Text(c.name); Spacer(); Text("\(c.rssi) dBm").foregroundStyle(.secondary) }
                        }
                    }
                    if camera.cameras.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Camera")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button("Scan") { camera.startScan() } }
            }
            .onAppear { if camera.state != .connected { camera.startScan() } }
            .onDisappear { camera.stopScan() }
        }
    }
}

// MARK: - Calibration & settings

struct CalibrationSheet: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @Environment(\.dismiss) private var dismiss
    @State private var focus: Double = 0.5
    @State private var showNewSetup = false
    @State private var newName = ""
    @State private var newMM = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Lens setup") {
                    Picker("Active", selection: Binding(get: { controller.library.activeID },
                                                        set: { controller.selectProfile($0) })) {
                        ForEach(controller.library.profiles) { p in
                            Text(p.focalLengthMM.map { "\(p.name) (\($0) mm)" } ?? p.name).tag(p.id)
                        }
                    }
                    if let mm = camera.reportedZoomMM {
                        Text("Camera reports \(mm) mm").font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("Switch by camera's zoom reading", isOn: $controller.autoSwitchByZoom)
                    Button("New setup…") {
                        newName = ""
                        newMM = camera.reportedZoomMM.map(String.init) ?? ""
                        showNewSetup = true
                    }
                    if controller.library.profiles.count > 1 {
                        Button("Delete this setup", role: .destructive) { controller.deleteActiveProfile() }
                    }
                }

                Section {
                    Text("Put a subject at a known distance, drag the slider until it is sharp on the camera's monitor, then tap Mark sharp. Repeat from near to far (for example 0.6, 1, 2, 3.5 and 5 m).")
                        .font(.footnote)
                }

                Section("Lens focus") {
                    Slider(value: Binding(get: { focus },
                                          set: { focus = $0; controller.manualFocus($0) }), in: 0...1)
                    HStack {
                        Text(String(format: "%.3f", focus)).monospacedDigit()
                        Spacer()
                        if let reported = camera.reportedFocus {
                            Button("Use camera's value (\(String(format: "%.3f", reported)))") { focus = reported }
                                .font(.footnote)
                        }
                    }
                    Button {
                        controller.markSharp(focus: focus)
                    } label: {
                        if let d = controller.distance {
                            Text("Mark sharp at \(String(format: "%.2f", d)) m")
                        } else {
                            Text("No LiDAR reading yet")
                        }
                    }
                    .disabled(controller.distance == nil)
                }

                Section("Calibration points") {
                    ForEach(controller.focusMap.points) { p in
                        HStack {
                            Text(String(format: "%.2f m", p.distance))
                            Spacer()
                            Text(String(format: "focus %.3f", p.focus)).foregroundStyle(.secondary)
                        }
                        .swipeActions { Button("Delete", role: .destructive) { controller.removePoint(p.id) } }
                    }
                    if controller.focusMap.points.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                    if !controller.focusMap.points.isEmpty {
                        Button("Reset all", role: .destructive) { controller.resetCalibration() }
                    }
                }

                if controller.tracker.mode == .face {
                    Section("Face distance (no LiDAR)") {
                        VStack(alignment: .leading) {
                            Text(String(format: "Assumed face width: %.1f cm", controller.tracker.faceWidthCm))
                            Slider(value: Binding(get: { controller.tracker.faceWidthCm },
                                                  set: { controller.tracker.faceWidthCm = $0 }),
                                   in: 12...18, step: 0.5)
                        }
                        Text("Distance is estimated from face size, so calibrate with the person you will film. A different face will read nearer or further.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Behaviour") {
                    VStack(alignment: .leading) {
                        Text(String(format: "Smoothing: %.2f s", controller.smoothing))
                        Slider(value: $controller.smoothing, in: 0.05...1.0)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Max focus speed: %.2f /s", controller.maxSpeed))
                        Slider(value: $controller.maxSpeed, in: 0.1...3.0)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Phone-to-sensor offset: %.0f cm", controller.offsetCm))
                        Slider(value: $controller.offsetCm, in: -30...30, step: 1)
                    }
                }
            }
            .alert("New lens setup", isPresented: $showNewSetup) {
                TextField("Name, e.g. Sigma 18-35 at 24 mm", text: $newName)
                TextField("Focal length in mm (zoom lenses)", text: $newMM).keyboardType(.numberPad)
                Button("Add") { controller.addProfile(name: newName, focalLengthMM: Int(newMM)) }
                Button("Cancel", role: .cancel) {}
            }
            .navigationTitle("Calibrate")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { focus = camera.reportedFocus ?? controller.commandedFocus }
        }
    }
}
