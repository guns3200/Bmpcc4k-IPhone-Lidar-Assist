import SwiftUI
import RealityKit
import ARKit
import UIKit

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
    @State private var showWizard = false
    /// Swipe up on a panel to tuck the panels away, tap the "Controls" pill (or swipe up on it) to
    /// bring them back. The panels stay in the view tree (just invisible and not tappable), so a
    /// calibration in progress keeps its place.
    @State private var panelsHidden = false

    var body: some View {
        ZStack {
            ARContainer(tracker: controller.tracker)
                .ignoresSafeArea()
            ReticleOverlay(tracker: controller.tracker, active: controller.autofocusOn)
                .allowsHitTesting(false)
            VStack {
                TopBar(controller: controller, camera: controller.camera, tracker: controller.tracker)
                    .modifier(PanelSwipe(hidden: $panelsHidden))
                    .offset(y: panelsHidden ? -260 : 0)
                    .opacity(panelsHidden ? 0 : 1)
                    .allowsHitTesting(!panelsHidden)
                Spacer()
                Group {
                    if showWizard {
                        CalibrationWizard(controller: controller,
                                          camera: controller.camera,
                                          tracker: controller.tracker,
                                          onClose: { showWizard = false })
                    } else {
                        BottomBar(controller: controller,
                                  tracker: controller.tracker,
                                  showCamera: $showCamera,
                                  showCalibration: $showCalibration,
                                  showWizard: $showWizard)
                            .modifier(PanelSwipe(hidden: $panelsHidden))
                    }
                }
                .offset(y: panelsHidden ? 360 : 0)
                .opacity(panelsHidden ? 0 : 1)
                .allowsHitTesting(!panelsHidden)
            }
            .padding()
            .animation(.easeInOut(duration: 0.25), value: panelsHidden)

            if panelsHidden {
                HiddenHUD(controller: controller, show: { panelsHidden = false })
                    .transition(.opacity)
            }
        }
        .onChange(of: showWizard) { if $0 { panelsHidden = false } }
        .sheet(isPresented: $showCamera) { CameraSheet(camera: controller.camera) }
        .sheet(isPresented: $showCalibration) {
            CalibrationSheet(controller: controller, camera: controller.camera, tracker: controller.tracker,
                             onGuide: { showCalibration = false; showWizard = true })
        }
    }
}

/// Swipe up (a mostly vertical drag of at least 40 points) hides the panels. It is a simultaneous
/// gesture, so buttons, pickers and sliders inside the panel keep working, and it is only attached
/// to the panels, never to the camera view, so tap-to-track is untouched.
struct PanelSwipe: ViewModifier {
    @Binding var hidden: Bool

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                Capsule().fill(Color.secondary.opacity(0.5)).frame(width: 36, height: 4).padding(.top, 4)
                    .allowsHitTesting(false)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { g in
                        if g.translation.height < -40, abs(g.translation.height) > abs(g.translation.width) * 1.5 {
                            hidden = true
                        }
                    }
            )
    }
}

/// What stays on screen while the panels are hidden: a small status line and an obvious way back.
struct HiddenHUD: View {
    @ObservedObject var controller: FocusController
    var show: () -> Void

    var body: some View {
        VStack {
            HStack(spacing: 6) {
                Text(controller.estimateText).monospacedDigit().bold()
                Text(controller.autofocusOn ? "AF on" : "AF off")
                    .foregroundStyle(controller.autofocusOn ? Color.green : Color.secondary)
                if controller.warning != nil || controller.camera.lastError != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
            .font(.footnote)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.ultraThinMaterial, in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer()
            Button(action: show) {
                Label("Controls", systemImage: "chevron.up.circle.fill")
                    .font(.headline)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 20).onEnded { if $0.translation.height < -30 { show() } }
            )
        }
        .padding()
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
                VStack(alignment: .trailing, spacing: 0) {
                    Text(controller.estimateText).monospacedDigit().font(.title3.bold())
                    if controller.distance != nil {
                        Text("\(tracker.hasLiDAR ? "measured" : "estimate"), \(EstimateFormat.reliability(controller.confidence)) · \(controller.trend.label)")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                Text(controller.activeProfile.name)
                if controller.autoSwitchByZoom, let mm = camera.reportedZoomMM { Text("\(mm) mm") }
                Spacer()
                Text(String(format: "focus %.3f", controller.commandedFocus)).monospacedDigit()
            }
            Text(tracker.status).font(.footnote).foregroundStyle(.secondary)
            .font(.footnote)
            .foregroundStyle(.secondary)
            if let error = camera.lastError {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
            if let warning = controller.warning {
                Text(warning).font(.footnote).foregroundStyle(.orange)
            }
            if let note = controller.rangeNote {
                Text(note).font(.footnote).foregroundStyle(.orange)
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
    @ObservedObject var tracker: DepthTracker
    @Binding var showCamera: Bool
    @Binding var showCalibration: Bool
    @Binding var showWizard: Bool

    var body: some View {
        VStack(spacing: 10) {
            Picker("Track", selection: Binding(get: { tracker.subject },
                                               set: { tracker.setSubject($0) })) {
                ForEach(Subject.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if !controller.focusMap.isUsable {
                Button { showWizard = true } label: {
                    Text("Add at least 2 \(tracker.subject.title.lowercased()) calibration points to enable autofocus. Tap for guided calibration.")
                        .font(.footnote).foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            HStack(spacing: 10) {
                Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
                    .buttonStyle(.bordered)
                Button { showCalibration = true } label: { Label("Calibrate", systemImage: "slider.horizontal.3") }
                    .buttonStyle(.bordered)
                if tracker.target == .tracked {
                    Button { tracker.clearTarget() } label: { Label("Centre", systemImage: "scope") }
                        .buttonStyle(.bordered)
                }
                Spacer()
                Toggle(isOn: $controller.autofocusOn) { Text("AF").font(.headline) }
                    .toggleStyle(.button)
                    .tint(.green)
                    .disabled(!controller.focusMap.isUsable || controller.camera.state != .connected)
            }
            Text(tracker.hint)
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
                        Button("Disconnect", role: .destructive) { camera.disconnect() }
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
    @ObservedObject var tracker: DepthTracker
    var onGuide: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var focus: Double = 0.5
    @State private var showNewSetup = false
    @State private var newName = ""
    @State private var newMM = ""
    @State private var backupMessage: String?
    @State private var showRestoreConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { onGuide() } label: {
                        Label("Start guided calibration", systemImage: "list.number")
                    }
                } footer: {
                    Text("Walks you through it one step at a time.")
                }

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
                    Button("Add Panasonic 7-14mm setups") { controller.addPanasonic7to14Presets() }
                    if controller.library.profiles.count > 1 {
                        Button("Delete this setup", role: .destructive) { controller.deleteActiveProfile() }
                    }
                }

                Section {
                    Text("Calibrating: \(controller.activeProfile.name), \(tracker.subject.title) tracking")
                        .font(.headline)
                    Text("These marks are only used for \(tracker.subject.title) tracking. Each mode keeps its own set.")
                        .font(.footnote)
                    Text("Put a subject at a known distance, drag the slider until it is sharp on the camera's monitor, then tap Mark sharp. Repeat from near to far. The guided calibration suggests distances for each mode and lets you change them.")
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
                            Text("Mark sharp at about \(String(format: "%.2f", d)) m (estimate)")
                        } else {
                            Text("No LiDAR reading yet")
                        }
                    }
                    .disabled(controller.distance == nil)
                }

                Section("Calibration points: \(tracker.subject.title)") {
                    ForEach(controller.focusMap.points) { p in
                        HStack {
                            Text(String(format: "%.2f m", p.distance))
                            if let c = p.confirmed { Text(String(format: "(tape %g m)", c)).font(.footnote).foregroundStyle(.secondary) }
                            Spacer()
                            Text(String(format: "focus %.3f", p.focus)).foregroundStyle(.secondary)
                        }
                        .swipeActions { Button("Delete", role: .destructive) { controller.removePoint(p.id) } }
                    }
                    if controller.focusMap.points.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                    ForEach(controller.focusMap.problems(), id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if !controller.focusMap.points.isEmpty {
                        Button("Reset all", role: .destructive) { controller.resetCalibration() }
                    }
                }

                if !tracker.hasLiDAR {
                    Section("Size-based distance (no LiDAR)") {
                        VStack(alignment: .leading) {
                            Text(String(format: "%@: %.1f cm", tracker.subject.widthLabel, tracker.assumedWidthCm))
                            Slider(value: Binding(get: { tracker.assumedWidthCm },
                                                  set: { tracker.assumedWidthCm = $0 }),
                                   in: tracker.subject.widthRange, step: tracker.subject.widthStep)
                        }
                        Text(tracker.subject.sizeAdvice)
                            .font(.footnote).foregroundStyle(.secondary)
                        Text("Set this before you mark sharp. If you change it later, Reset all and mark again, because the distances shift.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Backup") {
                    Button("Copy my marks to the clipboard") {
                        UIPasteboard.general.string = controller.backupJSON()
                        backupMessage = "Copied. Paste it into Notes or an email to keep it safe."
                    }
                    Button("Restore marks from the clipboard") { showRestoreConfirm = true }
                        .alert("Replace all marks?", isPresented: $showRestoreConfirm) {
                            Button("Replace", role: .destructive) {
                                let ok = controller.restore(fromJSON: UIPasteboard.general.string ?? "")
                                backupMessage = ok ? "Restored." : "The clipboard doesn't hold a valid backup."
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("This replaces every lens setup and mark in the app with the backup on your clipboard.")
                        }
                    if let backupMessage {
                        Text(backupMessage).font(.footnote).foregroundStyle(.secondary)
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
                        Text(String(format: "Ignore small changes: %.3f", controller.deadZone))
                        Slider(value: $controller.deadZone, in: 0...0.02)
                        Text("Raise this if the focus keeps nudging back and forth on a still subject.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    VStack(alignment: .leading) {
                        Text(String(format: "Phone-to-sensor offset: %.0f cm", controller.offsetCm))
                        Slider(value: $controller.offsetCm, in: -30...30, step: 1)
                        Text("Distance along the lens axis between the phone and the sensor plane. Mounting the phone above the camera changes what the phone sees at close range, not this number.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section("Focus engine") {
                    Toggle("Anticipate movement", isOn: $controller.predictiveFocus)
                    Text("Aims about 0.1 s ahead of a moving subject, only when tracking is confident, and corrects on every reading. Turn off if focus ever leads the subject.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Use the new engine", isOn: $controller.useNewEngine)
                    Text("Off goes back to the previous filter.")
                        .font(.footnote).foregroundStyle(.secondary)
                    Toggle("Use phone motion (experimental)", isOn: $controller.useCameraMotion)
                    Text("Feeds the phone's own forward movement into the prediction. Untested on a real rig; leave off on a tripod.")
                        .font(.footnote).foregroundStyle(.secondary)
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
