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
            // The panels live in their own layer so the camera view keeps its full-screen coordinates.
            GeometryReader { geo in
                if geo.size.width > geo.size.height {
                    landscapePanels(geo.size)
                } else {
                    portraitPanels
                }
            }
            .animation(.easeInOut(duration: 0.25), value: panelsHidden)

            if panelsHidden {
                HiddenHUD(controller: controller, show: { panelsHidden = false })
                    .transition(.opacity)
            }
        }
        .onChange(of: showWizard) { if $0 { panelsHidden = false } }
        .sheet(isPresented: $showCamera) { CameraSheet(camera: controller.camera) }
        .sheet(isPresented: $controller.needsFocusCheck) {
            FocusCheckSheet(controller: controller, camera: controller.camera)
        }
        .sheet(isPresented: $showCalibration) {
            CalibrationSheet(controller: controller, camera: controller.camera, tracker: controller.tracker,
                             onGuide: { showCalibration = false; showWizard = true })
        }
    }

    // MARK: Layouts

    /// The bottom panel: the calibration wizard when it is open, otherwise the main controls.
    @ViewBuilder
    private func mainPanel(compact: Bool, embedded: Bool) -> some View {
        if controller.bodyLearning != nil {
            BodyLearningPanel(controller: controller)
        } else if controller.faceScan != nil {
            FaceScanPanel(controller: controller)
        } else if showWizard {
            CalibrationWizard(controller: controller,
                              camera: controller.camera,
                              tracker: controller.tracker,
                              embedded: embedded,
                              onClose: { showWizard = false })
        } else {
            BottomBar(controller: controller,
                      tracker: controller.tracker,
                      compact: compact,
                      showCamera: $showCamera,
                      showCalibration: $showCalibration,
                      showWizard: $showWizard)
        }
    }

    /// Phone held upright: status on top, controls along the bottom (as before).
    private var portraitPanels: some View {
        VStack {
            TopBar(controller: controller, camera: controller.camera, tracker: controller.tracker, compact: false)
                .modifier(PanelSwipe(hidden: $panelsHidden, edge: .top))
                .offset(y: panelsHidden ? -260 : 0)
                .opacity(panelsHidden ? 0 : 1)
                .allowsHitTesting(!panelsHidden)
            Spacer()
            mainPanel(compact: false, embedded: false)
                .modifier(PanelSwipe(hidden: $panelsHidden, edge: .top))
                .offset(y: panelsHidden ? 360 : 0)
                .opacity(panelsHidden ? 0 : 1)
                .allowsHitTesting(!panelsHidden)
        }
        .padding()
    }

    /// Phone on its side (how it sits on the rig): a slim status strip along the top and the controls
    /// in a narrow column on the right, so most of the picture stays clear.
    private func landscapePanels(_ size: CGSize) -> some View {
        let columnWidth = min(330, size.width * 0.40)
        return HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                TopBar(controller: controller, camera: controller.camera, tracker: controller.tracker, compact: true)
                    .modifier(PanelSwipe(hidden: $panelsHidden, edge: .top))
                    .offset(y: panelsHidden ? -200 : 0)
                    .opacity(panelsHidden ? 0 : 1)
                    .allowsHitTesting(!panelsHidden)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)

            VStack(spacing: 0) {
                Spacer(minLength: 0)
                SidePanel(maxHeight: size.height - 16) {
                    mainPanel(compact: true, embedded: true)
                }
                .frame(width: columnWidth)
                .modifier(PanelSwipe(hidden: $panelsHidden, edge: .trailing))
                .offset(x: panelsHidden ? columnWidth + 40 : 0)
                .opacity(panelsHidden ? 0 : 1)
                .allowsHitTesting(!panelsHidden)
            }
        }
        .padding(8)
    }
}

/// Hides the panels with a swipe: UP on the top or bottom panels, or to the RIGHT (towards the edge)
/// on the side column in landscape. It is a simultaneous gesture, so buttons, pickers and sliders
/// inside the panel keep working, and it is only attached to the panels, never to the camera view,
/// so tap-to-track is untouched. Horizontal swipes do not clash with the column's vertical scrolling.
struct PanelSwipe: ViewModifier {
    enum Side { case top, trailing }
    @Binding var hidden: Bool
    var edge: Side = .top

    func body(content: Content) -> some View {
        content
            .overlay(alignment: edge == .top ? .top : .leading) {
                Capsule().fill(Color.secondary.opacity(0.5))
                    .frame(width: edge == .top ? 36 : 4, height: edge == .top ? 4 : 36)
                    .padding(edge == .top ? .top : .leading, 4)
                    .allowsHitTesting(false)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 30)
                    .onEnded { g in
                        switch edge {
                        case .top:
                            if g.translation.height < -40, abs(g.translation.height) > abs(g.translation.width) * 1.5 { hidden = true }
                        case .trailing:
                            if g.translation.width > 50, abs(g.translation.width) > abs(g.translation.height) * 1.5 { hidden = true }
                        }
                    }
            )
    }
}

/// Solo Body calibration in progress: what to do next, and how far along it is. The same words are spoken.
/// Guided face scan, one window that moves itself on: selfie (front depth camera) -> name -> done, with an
/// optional check at a distance.
struct FaceScanPanel: View {
    @ObservedObject var controller: FocusController
    @State private var name = ""
    @State private var checkTape = 1.2

    private func step(_ title: String, _ on: Bool) -> some View {
        Text(title).font(.caption.weight(on ? .semibold : .regular))
            .foregroundStyle(on ? Color.primary : Color.secondary)
    }

    var body: some View {
        let s = controller.faceScan ?? FocusController.FaceScan(tapeM: 1.2, message: "")
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Face scan").font(.headline)
                Spacer()
                Button(s.done ? "Done" : "Cancel") { controller.stopFaceScan() }
            }
            HStack(spacing: 6) {
                step("1 Scan", s.phase == .selfie || (s.phase == .distance && s.savedID == nil))
                Text("›").foregroundStyle(.secondary)
                step("2 Name", s.phase == .name)
                Text("›").foregroundStyle(.secondary)
                step("3 Done", s.phase == .done || (s.phase == .distance && s.savedID != nil))
            }
            Text(s.message).font(.callout)
            switch s.phase {
            case .selfie:
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Arm's length, looking straight at the screen. It measures by itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .distance:
                Text(String(format: "Stand at %.1f m on the tape (from the camera's sensor mark), facing the phone.", s.tapeM))
                    .font(.caption).foregroundStyle(.secondary)
            case .name:
                TextField("Name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                    .onSubmit { controller.saveScannedPerson(name: name) }
                    .onAppear { name = s.name }
                Button {
                    controller.saveScannedPerson(name: name)
                } label: {
                    Label("Save", systemImage: "checkmark").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            case .done:
                Button {
                    controller.stopFaceScan()
                    controller.autofocusOn = true
                } label: {
                    Label("Turn on autofocus", systemImage: "scope").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.camera.state != .connected || !controller.focusCurve.isUsable)
                if let c = s.checkWidthCm, let w = s.widthCm, abs(c - w) / w > 0.04 {
                    Button("Use the distance value (\(String(format: "%.1f", c)) cm)") { controller.useDistanceCheck() }
                } else if s.checkWidthCm == nil, s.savedID != nil, DepthTracker.selfieSupported {
                    DisclosureGroup("Double-check at a distance (optional)") {
                        Stepper(String(format: "Stand at %.1f m on the tape", checkTape), value: $checkTape, in: 0.8...2.5, step: 0.1)
                        Button("Start check") { controller.startDistanceCheck(tapeM: checkTape) }
                    }
                    .font(.footnote)
                }
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

struct BodyLearningPanel: View {
    @ObservedObject var controller: FocusController

    var body: some View {
        let state = controller.bodyLearning ?? FocusController.BodyLearning()
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Solo Body calibration").font(.headline)
                Spacer()
                Button(state.done ? "Close" : "Stop") { controller.stopBodyLearning() }
            }
            ProgressView(value: Double(state.learned.count), total: Double(FocusController.BodyLearning.target))
            Text(state.message).font(.callout)
            if state.done {
                // Autofocus is switched off during setup so the lens is not moved while marks are taken.
                Button {
                    controller.stopBodyLearning()
                    controller.autofocusOn = true
                } label: {
                    Label("Turn on autofocus", systemImage: "scope").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(controller.camera.state != .connected || !controller.focusCurve.isUsable)
            }
            Text("Marks 1-3 take focus from your Face calibration. Mark 4 is further back and extends it, so check that one with focus peaking. Marks save automatically; Stop keeps what is saved.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }
}

/// Shallow Focus Mode for the active lens preset (primary target f/2.0). Saved with the preset.
/// One-tap Re-sync: when the lens or adapter has lost its place between sessions, the user makes the
/// subject sharp at one distance with the Lens focus slider, and every mark of this preset slides by the
/// same amount. Shows the change before applying it, and offers Undo.
/// Pops up when the camera connects (or comes back after a restart): AF is paused, the user makes the
/// subject sharp and taps Re-sync, or skips. Two taps instead of a trip into Calibrate.
struct FocusCheckSheet: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @State private var focus: Double = 0.5
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Adapted lenses can land focus in a slightly different place after the camera restarts. Put the subject 1-2 m away, drag until the eyes are sharp on the camera, then tap Re-sync. If it is already sharp, tap Skip.")
                        .font(.footnote)
                }
                Section("Lens focus: \(controller.activeProfile.name)") {
                    Slider(value: Binding(get: { focus }, set: { focus = $0; controller.manualFocus($0) }), in: 0...1)
                    HStack {
                        Button("−") { nudge(-0.005) }.buttonStyle(.bordered)
                        Spacer()
                        Text(String(format: "%.3f", focus)).monospacedDigit()
                        Spacer()
                        Button("+") { nudge(0.005) }.buttonStyle(.bordered)
                    }
                    LensReportView(camera: camera)
                }
                ResyncSection(controller: controller, focus: focus)
                Section {
                    Button("Done: turn autofocus on") {
                        controller.needsFocusCheck = false
                        controller.autofocusOn = true
                        dismiss()
                    }
                    .disabled(!controller.focusCurve.isUsable)
                    Button("Skip") { controller.needsFocusCheck = false; dismiss() }
                    Button("Don't ask for this lens") { controller.stopAskingFocusCheckForThisLens(); dismiss() }
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Quick focus check")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { focus = controller.commandedFocus }
        }
    }

    private func nudge(_ d: Double) {
        focus = min(max(focus + d, 0), 1)
        controller.manualFocus(focus)
    }
}

/// Live "what the lens says its focus distance is", from the camera's lens metadata. Shown next to the
/// focus controls so the user (and later the app) can see whether the lens is where the marks expect.
struct LensReportView: View {
    @ObservedObject var camera: BMDCamera

    static func text(metres m: Double) -> String {
        if m.isInfinite || m >= 1000 { return "infinity" }
        return m < 1 ? String(format: "%.0f cm", m * 100) : String(format: "%.2f m", m)
    }

    var body: some View {
        if let raw = camera.reportedLensDistance {
            let m = BMDProtocol.metres(fromLensDistance: raw)
            Label("Lens reports: " + (m.map { Self.text(metres: $0) } ?? raw), systemImage: "scope")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

struct ResyncSection: View {
    @ObservedObject var controller: FocusController
    let focus: Double
    @State private var pending: FocusController.ResyncPlan?
    @State private var message: String?

    var body: some View {
        Section {
            Toggle("Auto-sync from the lens (experimental)", isOn: $controller.autoSync)
            if controller.autoSync {
                Group {
                    if !controller.canAutoSync {
                        Text("Needs at least 2 marks saved with a lens report (marks made with this version show \"lens said\"). Lenses that report nothing are not affected.")
                    } else if controller.syncEstimates < LensSync.minEstimates {
                        Text("Waiting for the lens to settle (\(controller.syncEstimates) of \(LensSync.minEstimates) readings).")
                    } else {
                        Text(String(format: "Correcting by %+.3f from the lens's own report.", controller.syncOffset))
                    }
                }
                .font(.footnote).foregroundStyle(.secondary)
            }
            Toggle("Ask for a focus check when the camera connects", isOn: Binding(
                get: { controller.askFocusCheckOnConnect },
                set: { controller.askFocusCheckOnConnect = $0 }))
            Button("Re-sync: the subject is sharp now") {
                switch controller.resyncCheck(focus: focus) {
                case .ready(let plan): pending = plan; message = nil
                case .rejected(let why): message = why
                }
            }
            .disabled(!controller.focusCurve.isUsable)
            if let note = message { Text(note).font(.footnote).foregroundStyle(.orange) }
            if controller.resyncUndo != nil {
                Button("Undo re-sync", role: .destructive) { controller.undoResync(); message = "Marks put back." }
            }
        } header: {
            Text("Re-sync focus")
        } footer: {
            Text("If focus was right last session but is off now (the lens or adapter lost its place), stand at one distance between your marks, drag Lens focus until you are sharp on the camera, hold still, and tap Re-sync. All marks of this preset move by the same amount; distances stay the same.")
        }
        .confirmationDialog("Re-sync this preset?", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible, presenting: pending) { plan in
            Button(String(format: "Move all marks by %+.3f", plan.delta)) {
                controller.applyResync(plan)
                message = String(format: "Re-synced at %.2f m: marks moved by %+.3f.", plan.distance, plan.delta)
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: { plan in
            Text(String(format: "At %.2f m your marks say focus %.3f; you found it sharp at %.3f. Every mark of %@ (all modes) moves by %+.3f.",
                        plan.distance, plan.expected, plan.focus, controller.activeProfile.name, plan.delta))
        }
    }
}

struct ShallowFocusSection: View {
    @ObservedObject var controller: FocusController
    @State private var showAdvanced = false

    private var settings: ShallowFocusSettings { controller.activeProfile.shallow ?? ShallowFocusSettings() }
    private func update(_ change: (inout ShallowFocusSettings) -> Void) {
        var s = settings
        change(&s)
        controller.setShallow(s)
    }

    var body: some View {
        Section {
            Toggle("Shallow focus mode", isOn: Binding(get: { settings.enabled }, set: { on in update { $0.enabled = on } }))
            if settings.enabled {
                VStack(alignment: .leading) {
                    Text(String(format: "Response: settles in %.2f s", settings.settle))
                    Slider(value: Binding(get: { settings.settle }, set: { v in update { $0.settle = v } }),
                           in: ShallowFocusSettings.settleRange, step: 0.05)
                    Text("Lower follows movement sooner but makes more small corrections on a still subject. Standard mode: 0.50 s.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading) {
                    Text(String(format: "Prediction: %.0f ms ahead", settings.predictionMs))
                    Slider(value: Binding(get: { settings.predictionMs }, set: { v in update { $0.predictionMs = v } }),
                           in: ShallowFocusSettings.predictionRange, step: 10)
                    Text("Only while tracking is confident; clamped to the lens's closest focus. Needs Anticipate movement on.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                    Toggle("Fade prediction as the subject slows",
                           isOn: Binding(get: { settings.fadePredictionWhenSlowing }, set: { on in update { $0.fadePredictionWhenSlowing = on } }))
                    Button("Restore shallow focus defaults") { update { $0 = ShallowFocusSettings(enabled: true) } }
                }
            }
        } header: {
            Text("Shallow focus: \(controller.activeProfile.name)")
        } footer: {
            Text("For fast lenses at shallow depth of field: designed for the Sigma 18-35 f/1.8 on the Metabones Speed Booster at f/2.0 (f/1.8 wide open as a stress test). The Panasonic 7-14 f/4 has deep focus: leave this off and use standard mode. The app does not change the aperture. Each lens preset keeps its own setting. In simulation it kept a walking subject in focus noticeably more often than standard mode, at the cost of more small lens corrections when still; not yet verified on the camera.")
        }
    }
}

/// Where the focus delay comes from, measured live. Only software-visible delays: the adapter and lens motor
/// are measured with the lens step test.
struct DiagnosticsSection: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @State private var open = false

    private func ms(_ v: Double?) -> String { v.map { String(format: "%.0f ms", $0) } ?? "—" }
    private func m(_ v: Double?) -> String { v.map { String(format: "%.2f m", $0) } ?? "—" }

    var body: some View {
        Section {
            DisclosureGroup("Diagnostics", isExpanded: $open) {
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    let d = controller.diagnostics()
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent("Mode", value: (d.shallow ? "Shallow focus" : "Standard") + " · " + d.state)
                        LabeledContent("Tracking confidence", value: String(format: "%.0f %%", d.confidence * 100))
                        LabeledContent("Measured distance", value: m(d.distance))
                        LabeledContent("Predicted distance", value: m(d.predicted))
                        LabeledContent("Subject speed", value: d.speed.map { String(format: "%+.2f m/s", $0) } ?? "—")
                        Divider()
                        LabeledContent("Readings per second", value: d.readingsPerSecond.map { String(format: "%.1f", $0) } ?? "—")
                        LabeledContent("Frame to detection", value: ms(d.detectMs))
                        LabeledContent("Detection to engine", value: ms(d.handoffMs))
                        LabeledContent("Engine to command", value: ms(d.processMs))
                        LabeledContent("Bluetooth write to camera ack", value: ms(d.bluetoothMs))
                        LabeledContent("Time between commands", value: ms(d.commandIntervalMs))
                        LabeledContent("Last recovery after losing the subject", value: ms(d.lastRecoveryMs))
                    }
                    .font(.footnote)
                }
                Text("Not measurable by the app: the adapter passing the command to the lens, and the lens motor moving. Use the step test for those.")
                    .font(.caption).foregroundStyle(.secondary)
                Button(controller.stepTestRunning ? "Step test running…" : "Run lens step test") { controller.runLensStepTest() }
                    .disabled(camera.state != .connected || controller.stepTestRunning)
                Rectangle()
                    .fill(controller.stepFlash ? Color.white : Color.secondary.opacity(0.2))
                    .frame(height: 44)
                    .overlay(Text(controller.stepFlash ? "COMMAND SENT" : "flashes when each command is sent").font(.caption).foregroundStyle(.black))
                Text("How to read it: record the phone screen and the BMPCC at the same time (clap once in view of both). The test moves focus 6 times, 2 s apart, flashing this box at each command. In the footage, count frames from each flash to the picture changing on the camera: that is Bluetooth + adapter + lens motor. Autofocus turns off during the test.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Record button for the flight log, plus a Mark button while recording (tap at the clap, or at the start
/// of each move, so the log lines up with the footage).
struct FlightButtons: View {
    let controller: FocusController
    @ObservedObject var flight: FlightRecorder
    var iconsOnly = false
    var onlyWhileRecording = false
    @State private var marks = 0

    var body: some View {
        if flight.isRecording {
            Button { controller.stopFlightLog() } label: { label("Stop log", "stop.circle.fill") }
                .buttonStyle(.bordered).tint(.red)
            Button { marks += 1; controller.markFlight("mark \(marks)") } label: { label("Mark", "flag.fill") }
                .buttonStyle(.bordered)
        } else if !onlyWhileRecording {
            Button { marks = 0; controller.startFlightLog() } label: { label("Log", "record.circle") }
                .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func label(_ title: String, _ icon: String) -> some View {
        if iconsOnly {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: icon).lineLimit(1)
        }
    }
}

/// Calibrate → Flight log: start/stop, and the saved logs to share (AirDrop, Files, or upload to Claude).
struct FlightLogSection: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var flight: FlightRecorder
    @State private var logs: [URL] = FlightRecorder.savedLogs()

    var body: some View {
        Section {
            Toggle("Record automatically while AF is on", isOn: $controller.autoFlightLog)
            if flight.isRecording {
                Label("Recording: \(flight.rowCount) lines", systemImage: "record.circle.fill").foregroundStyle(.red)
                Button("Stop recording", role: .destructive) { controller.stopFlightLog(); refresh() }
            } else {
                Button("Start recording") { controller.startFlightLog(); refresh() }
            }
            ForEach(logs.prefix(8), id: \.self) { url in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url.deletingPathExtension().lastPathComponent).font(.footnote).monospacedDigit()
                        Text(Self.size(of: url)).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    ShareLink(item: url) { Image(systemName: "square.and.arrow.up") }
                }
                .swipeActions {
                    if !(flight.isRecording && url == flight.lastFile) {
                        Button("Delete", role: .destructive) { FlightRecorder.delete(url); refresh() }
                    }
                }
            }
        } header: {
            Text("Flight log")
        } footer: {
            Text("Records every reading, what the engine made of it and every focus command, with exact timing. With the switch on, a log starts by itself when AF goes on and ends a minute after AF goes off, so there is nothing to remember: after filming, share the newest file with the camera clip. Keeps the last \(FlightRecorder.keepFiles) logs.")
        }
        .onAppear { flight.flushNow(); refresh() }
        .onChange(of: flight.isRecording) { _ in refresh() }
    }

    private func refresh() { logs = FlightRecorder.savedLogs() }

    private static func size(of url: URL) -> String {
        let bytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

/// Reports a view's height up to SidePanel. (Outside SidePanel because generic types cannot hold static stored properties.)
private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A scrolling column that is only as tall as its content, up to `maxHeight`. (A plain ScrollView
/// would stretch to full height and swallow taps meant for the camera view.)
struct SidePanel<Content: View>: View {
    let maxHeight: CGFloat
    @ViewBuilder var content: Content
    @State private var contentHeight: CGFloat = 220

    var body: some View {
        ScrollView(showsIndicators: false) {
            content.background(
                GeometryReader { Color.clear.preference(key: PanelHeightKey.self, value: $0.size.height) }
            )
        }
        .frame(height: min(max(contentHeight, 60), maxHeight))
        .onPreferenceChange(PanelHeightKey.self) { contentHeight = $0 }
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
                FlightButtons(controller: controller, flight: controller.flight, iconsOnly: true, onlyWhileRecording: true)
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
    var compact = false

    /// Status, errors and warnings on one line (landscape), most important last so it is not cut off.
    private var notesLine: String {
        [tracker.status, tracker.recognised.map { "looks like \($0)" }, camera.lastError, controller.zoomMismatchNote, controller.warning, controller.rangeNote]
            .compactMap { $0 }.joined(separator: " · ")
    }
    private var hasProblem: Bool {
        camera.lastError != nil || controller.warning != nil || controller.rangeNote != nil
            || controller.zoomMismatchNote != nil
    }

    var body: some View {
        if compact { compactBody } else { fullBody }
    }

    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 2) {
            // The numbers never wrap; the camera and lens names give way (truncate) first.
            HStack(spacing: 10) {
                Label(cameraText, systemImage: camera.state == .connected ? "link" : "link.badge.plus")
                    .lineLimit(1).layoutPriority(-2)
                LensPresetMenu(controller: controller, reportedMM: camera.reportedZoomMM, style: .topBar)
                    .layoutPriority(-1)
                Text(String(format: "focus %.3f", controller.commandedFocus)).monospacedDigit().fixedSize()
                Spacer(minLength: 4)
                Text(controller.estimateText).monospacedDigit().font(.headline).fixedSize()
                if controller.distance != nil {
                    Text("\(tracker.hasLiDAR ? "measured" : "est.") \(EstimateFormat.reliability(controller.confidence)) · \(controller.trend.label)\(controller.shallowActive ? " · shallow" : "")")
                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
            }
            .font(.footnote)
            Text(notesLine).font(.caption2).lineLimit(2)
                .foregroundStyle(hasProblem ? Color.orange : Color.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var fullBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(cameraText, systemImage: camera.state == .connected ? "link" : "link.badge.plus")
                Spacer()
                VStack(alignment: .trailing, spacing: 0) {
                    Text(controller.estimateText).monospacedDigit().font(.title3.bold())
                    if controller.distance != nil {
                        Text("\(tracker.hasLiDAR ? "measured" : "estimate"), \(EstimateFormat.reliability(controller.confidence)) · \(controller.trend.label)\(controller.shallowActive ? " · shallow focus" : "")")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
            HStack {
                LensPresetMenu(controller: controller, reportedMM: camera.reportedZoomMM, style: .topBar)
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
            if let zoom = controller.zoomMismatchNote {
                Text(zoom).font(.footnote).foregroundStyle(.orange)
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
    var compact = false
    @Binding var showCamera: Bool
    @Binding var showCalibration: Bool
    @Binding var showWizard: Bool

    var body: some View {
        VStack(spacing: 10) {
            Picker("Track", selection: Binding(get: { tracker.subject },
                                               set: { tracker.setSubject($0) })) {
                ForEach(Subject.offered) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            if let note = controller.ignoredMarkNote {
                Text(note)
                    .font(.caption).foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
            }
            // Not needed when Body already works from the Face marks (it is still in the guided calibration).
            if !controller.focusMap.isUsable, controller.derivedBodyCurve == nil, tracker.subject == .body,
               controller.canLearnBodyFromFace {
                Button { controller.startBodyLearning() } label: {
                    Label("Solo setup: learn Body from your Face calibration", systemImage: "figure.walk")
                        .font(.footnote)
                }
                .buttonStyle(.borderedProminent)
            }
            if !controller.focusCurve.isUsable {
                Button { showWizard = true } label: {
                    Text("Add at least 2 \(tracker.subject.title.lowercased()) calibration points to enable autofocus. Tap for guided calibration.")
                        .font(.footnote).foregroundStyle(.orange)
                        .multilineTextAlignment(.center)
                }
            }
            // Narrow side column (landscape): the AF switch gets its own row so nothing is squeezed.
            if compact {
                // Narrow side column (landscape): words if they fit on one line, icons if not; never
                // wrapped mid-word. AF gets its own row.
                VStack(spacing: 8) {
                    ViewThatFits(in: .horizontal) {
                        buttonRow(iconsOnly: false)
                        buttonRow(iconsOnly: true)
                    }
                    afSwitch.frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    buttonRow(iconsOnly: false)
                    Spacer()
                    afSwitch
                }
            }
            Text(tracker.hint)
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder
    private func buttonRow(iconsOnly: Bool) -> some View {
        HStack(spacing: compact ? 6 : 10) {
            Button { showCamera = true } label: { buttonLabel("Camera", "camera", iconsOnly) }
                .buttonStyle(.bordered)
            Button { showCalibration = true } label: { buttonLabel("Calibrate", "slider.horizontal.3", iconsOnly) }
                .buttonStyle(.bordered)
            if controller.camera.state == .connected, controller.focusCurve.isUsable {
                // One tap to the quick focus check (Re-sync), without going into Calibrate.
                Button { controller.openFocusCheck() } label: { buttonLabel("Sync", "arrow.triangle.2.circlepath", iconsOnly) }
                    .buttonStyle(.bordered)
            }
            if tracker.target == .tracked {
                Button { tracker.clearTarget() } label: { buttonLabel("Centre", "scope", iconsOnly) }
                    .buttonStyle(.bordered)
            }
            FlightButtons(controller: controller, flight: controller.flight, iconsOnly: iconsOnly)
        }
        .controlSize(compact ? .small : .regular)
        .fixedSize()
    }

    @ViewBuilder
    private func buttonLabel(_ title: String, _ icon: String, _ iconsOnly: Bool) -> some View {
        if iconsOnly {
            Label(title, systemImage: icon).labelStyle(.iconOnly)
        } else {
            Label(title, systemImage: icon).lineLimit(1)
        }
    }

    private var afSwitch: some View {
        Toggle(isOn: $controller.autofocusOn) { Text("AF").font(.headline) }
            .toggleStyle(.button)
            .tint(.green)
            .disabled(!controller.focusCurve.isUsable || controller.camera.state != .connected)
    }
}

// MARK: - Camera connection

struct CameraSheet: View {
    @ObservedObject var camera: BMDCamera
    @Environment(\.dismiss) private var dismiss

    private var lensDistanceText: String {
        guard let raw = camera.reportedLensDistance else { return "not reported" }
        guard let m = BMDProtocol.metres(fromLensDistance: raw) else { return raw }
        return m.isInfinite ? "\(raw) (infinity)" : "\(raw) (\(String(format: "%.2f", m)) m)"
    }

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
                    // Diagnostic: does this camera + lens report its own focus distance? If it does, a
                    // future version could program a lens automatically (no tape measure).
                    Section("What the camera reports about the lens") {
                        LabeledContent("Lens", value: camera.reportedLensType ?? "not reported")
                        LabeledContent("Focal length", value: camera.reportedZoomMM.map { "\($0) mm" } ?? "not reported")
                        LabeledContent("Focus position", value: camera.reportedFocus.map { String(format: "%.3f", $0) } ?? "not reported")
                        LabeledContent("Focus distance", value: lensDistanceText)
                        Text("Turn the focus ring or drag the focus slider and watch Focus distance. If it changes with focus, tell the developer: it means this lens could be calibrated automatically.")
                            .font(.footnote).foregroundStyle(.secondary)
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
    @State private var backupMessage: String?
    @State private var measureTape = 1.2
    @State private var showRestoreConfirm = false

    private var savedText: String {
        guard let t = controller.lastSaved else { return "Presets and marks save automatically after every change." }
        return "Saved automatically at " + t.formatted(date: .omitted, time: .shortened) + "."
    }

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

                Section {
                    LensPresetMenu(controller: controller, reportedMM: camera.reportedZoomMM, style: .row)
                    if let mm = camera.reportedZoomMM {
                        Text("Camera reports \(mm) mm").font(.footnote).foregroundStyle(.secondary)
                    }
                    Toggle("Switch preset by camera's zoom reading", isOn: $controller.autoSwitchByZoom)
                    if let zoom = controller.zoomMismatchNote {
                        Text(zoom).font(.footnote).foregroundStyle(.orange)
                    }
                } header: {
                    Text("Lens preset")
                } footer: {
                    Text(savedText)
                }

                Section {
                    Toggle("Use the lens's closest focus as a fixed near point",
                           isOn: Binding(get: { controller.activeProfile.anchorEnabled },
                                         set: { controller.setActiveUseClosestAnchor($0) }))
                    Stepper(value: Binding(get: { controller.activeProfile.effectiveClosestFocus ?? 0.3 },
                                           set: { controller.setActiveClosestFocus(($0 * 100).rounded() / 100) }),
                            in: 0.1...2.0, step: 0.01) {
                        HStack {
                            Text("Closest focus")
                            Spacer()
                            Text(controller.activeProfile.effectiveClosestFocus.map { String(format: "%.0f cm", $0 * 100) } ?? "not set")
                                .monospacedDigit().bold()
                        }
                    }
                    Button("Test: move the lens to its closest focus") { controller.manualFocus(0) }
                        .disabled(camera.state != .connected)
                } header: {
                    Text("Lens closest focus")
                } footer: {
                    Text("Nearer than your nearest mark, focus heads for this point instead of guessing. To check it: put something with detail this far from the sensor mark (⦵) on the camera, tap Test, and look at focus peaking. Panasonic 7-14mm: 25 cm. Leave this off for lenses on an adapter (Sigma + Metabones): sending them to the end of their range can make them lose their place. With it off, autofocus stays within your marks plus a small margin.")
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
                    LensReportView(camera: camera)
                    Button {
                        controller.markSharp(focus: focus)
                    } label: {
                        if let d = controller.distance {
                            Text("Mark sharp at about \(String(format: "%.2f", d)) m (estimate)")
                        } else {
                            Text(controller.tracker.hasLiDAR ? "No LiDAR reading yet" : "No subject found yet")
                        }
                    }
                    .disabled(controller.distance == nil)
                }

                ResyncSection(controller: controller, focus: focus)

                Section("Calibration points: \(tracker.subject.title)") {
                    if !controller.missingRecommendedMarks.isEmpty {
                        Label("Recommended for this lens, not marked yet: "
                              + controller.missingRecommendedMarks.map { String(format: "%.2f m", $0) }.joined(separator: ", ")
                              + ". Add them from the last screen of the guided calibration.",
                              systemImage: "plus.circle")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    ForEach(controller.focusMap.points) { p in
                        HStack {
                            Text(String(format: "%.2f m", p.distance))
                            if let c = p.confirmed { Text(String(format: "(tape %g m)", c)).font(.footnote).foregroundStyle(.secondary) }
                            if controller.ignoredMarks.contains(where: { $0.id == p.id }) {
                                Text("ignored").font(.caption).bold().foregroundStyle(.orange)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 0) {
                                Text(String(format: "focus %.3f", p.focus)).foregroundStyle(.secondary)
                                if let l = p.lensReported {
                                    Text("lens said " + LensReportView.text(metres: l)).font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .swipeActions { Button("Delete", role: .destructive) { controller.removePoint(p.id) } }
                    }
                    if controller.focusMap.points.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                    if let note = controller.derivedBodyNote {
                        Label(note, systemImage: "arrow.triangle.branch")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    if let note = controller.ignoredMarkNote {
                        Label(note, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    ForEach(controller.focusMap.problems(), id: \.self) { problem in
                        Label(problem, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange)
                    }
                    if !controller.focusMap.points.isEmpty {
                        Button("Reset all", role: .destructive) { controller.resetCalibration() }
                    }
                }

                if !tracker.hasLiDAR {
                    Section {
                        Picker("Filming", selection: Binding(get: { tracker.person }, set: { tracker.person = $0; controller.selectPerson(nil) })) {
                            ForEach(PersonSize.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    } header: {
                        Text("Who you're filming")
                    } footer: {
                        Text("A child's face and shoulders are smaller, so with Adult they read too far away and focus lands behind them. Switch to Child when filming a child. Your marks stay the same. For an exact fit, scan each person's face under People you film.")
                    }
                    Section {
                        if !controller.people.isEmpty {
                            ForEach(controller.people) { p in
                                HStack {
                                    Image(systemName: controller.activePersonID == p.id ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(controller.activePersonID == p.id ? Color.accentColor : Color.secondary)
                                        .onTapGesture { controller.selectPerson(p.id) }
                                    TextField("Name", text: Binding(get: { p.name }, set: { controller.renamePerson(p.id, to: $0) }))
                                    Text(String(format: "%.1f cm · %d face prints", p.widthCm, p.prints?.count ?? 0))
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                            .onDelete { idx in idx.map { controller.people[$0].id }.forEach(controller.deletePerson) }
                        }
                        if !DepthTracker.selfieSupported {
                            Stepper(String(format: "Scan at %.1f m on the tape", measureTape), value: $measureTape, in: 0.8...2.5, step: 0.1)
                        }
                        Button {
                            controller.startFaceScan(tapeM: measureTape)
                            dismiss()
                        } label: {
                            Label("Scan a face", systemImage: "faceid")
                        }
                    } header: {
                        Text("People you film")
                    } footer: {
                        Text(DepthTracker.selfieSupported
                             ? "Scan each person once, adult or child: one tap, a 3-second selfie with the front camera, then their name. The voice guides you. Tap a name to film that person."
                             : "Scan each person once, adult or child: one tap, then the voice guides them (stand on the tape mark, look at the phone, hold still). Tap a name to film that person.")
                    }
                    Section {
                        Toggle("Marks follow the tape measure", isOn: Binding(get: { controller.marksFollowTape },
                                                                              set: { controller.marksFollowTape = $0 }))
                    } footer: {
                        Text(controller.marksUseTape
                             ? "On: your marks sit at the distances you taped, so it doesn't matter whose face (or a face on a screen) you calibrated with. Only the measured face width of the person you film matters."
                             : controller.marksFollowTape
                               ? "Some marks have no tape distance, so marks use the phone's readings when they were saved. Mark again with the wizard to use the tape."
                               : "Off: marks use the phone's readings when they were saved, so calibrate on the person you film.")
                    }
                    Section("Size-based distance (no LiDAR)") {
                        VStack(alignment: .leading) {
                            Text(String(format: "%@: %.1f cm", tracker.subject.widthLabel, tracker.assumedWidthCm))
                            Slider(value: Binding(get: { tracker.assumedWidthCm },
                                                  set: { tracker.assumedWidthCm = $0 }),
                                   in: tracker.subject.widthRange, step: tracker.subject.widthStep)
                        }
                        Text(tracker.subject.sizeAdvice)
                            .font(.footnote).foregroundStyle(.secondary)
                        Text(tracker.subject == .face || tracker.subject == .body
                             ? "This is the size of the person you film, shared by every lens. Changing it updates the \(tracker.subject.title) marks on every lens preset so each lens focuses exactly as before; only the distances shown change."
                             : "Set this before you mark sharp. If you change it later, Reset all and mark again, because the distances shift.")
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
                        Text("How far the phone's lens sits in front of the camera's sensor mark (⦵), along the shooting direction. On the hot shoe right above the sensor this is about 0-3 cm; height and sideways offset do not count. Changing it moves your saved marks with it, so your calibration stays valid.")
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

                ShallowFocusSection(controller: controller)
                DiagnosticsSection(controller: controller, camera: camera)
                FlightLogSection(controller: controller, flight: controller.flight)
            }
            .navigationTitle("Calibrate")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { focus = camera.reportedFocus ?? controller.commandedFocus }
        }
    }
}
