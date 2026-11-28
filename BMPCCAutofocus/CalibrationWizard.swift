import SwiftUI

/// Step-by-step calibration. It sits over the bottom of the camera view, so you can still see the
/// tracking box (and tap an object to lock onto it) while you work through the steps.
struct CalibrationWizard: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @ObservedObject var tracker: DepthTracker
    var onClose: () -> Void

    private enum Step: Equatable { case check, lensTest, mark(Int), done }

    /// Near to far. Skip any you don't have room for.
    private static let targets: [Double] = [0.6, 1.0, 2.0, 3.5]

    @State private var step: Step = .check
    @State private var focus: Double = 0.5
    @State private var lensMoved: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Step \(stepNumber) of \(stepCount)")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Exit") { onClose() }.font(.callout)
            }
            Text(title).font(.headline)
            ProgressView(value: Double(stepNumber), total: Double(stepCount))

            ScrollView {
                content
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 340)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .onAppear {
            controller.autofocusOn = false
            focus = camera.reportedFocus ?? controller.commandedFocus
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .check: checkStep
        case .lensTest: lensTestStep
        case .mark(let i): markStep(i)
        case .done: doneStep
        }
    }

    private var checkStep: some View {
        let active = controller.activeProfile
        let marks = controller.focusMap.points.count
        return VStack(alignment: .leading, spacing: 10) {
            checkRow(camera.state == .connected,
                     camera.state == .connected ? "Camera connected: \(camera.connectedName ?? "camera")"
                                                : "Camera not connected. Exit and tap Camera first.")

            Text("What are you following?").font(.subheadline.bold())
            Picker("Track", selection: Binding(get: { tracker.subject },
                                               set: { tracker.setSubject($0) })) {
                ForEach(Subject.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("Marks are saved for this mode only, so each mode needs its own calibration.")
                .font(.footnote).foregroundStyle(.secondary)

            checkRow(true, "Lens setup: \(active.name)" + (active.focalLengthMM.map { " (\($0) mm)" } ?? ""))
            if let mm = zoomMismatch {
                Text("The camera says the lens is at \(mm) mm, but this setup is for \(active.focalLengthMM ?? 0) mm.")
                    .font(.footnote).foregroundStyle(.orange)
                if let match = controller.library.nearest(toMM: mm) {
                    Button("Switch to \(match.name)") { controller.selectProfile(match.id) }
                } else {
                    Button("Create a setup for \(mm) mm") {
                        controller.addProfile(name: "\(mm) mm", focalLengthMM: mm)
                    }
                }
            }

            if !tracker.hasLiDAR {
                Text("\(tracker.subject.widthLabel): \(tracker.assumedWidthCm, specifier: "%.1f") cm (change it in Calibrate, before marking)")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            if marks > 0 {
                Text("This setup already has \(marks) \(tracker.subject.title.lowercased()) marks.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Start fresh (clear them)", role: .destructive) { controller.resetCalibration() }
                    .font(.footnote)
            }

            Button("Next") { go(.lensTest) }
                .buttonStyle(.borderedProminent)
                .disabled(camera.state != .connected)
        }
    }

    private var lensTestStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Drag the slider slowly from one end to the other and watch the camera's monitor.")
                .font(.subheadline)
            focusControls
            Text("Did the picture go in and out of focus?").font(.subheadline.bold())
            HStack {
                Button("Yes, it moved") { go(.mark(0)) }.buttonStyle(.borderedProminent)
                Button("No") { lensMoved = false }.buttonStyle(.bordered)
                Spacer()
            }
            if lensMoved == false {
                Text("Then this lens can't be focused over Bluetooth, and no setting here will change that. Check the camera is connected and the lens is an electronic one. Some lens and adapter combinations don't accept focus commands, and then you'd need a focus motor instead.")
                    .font(.footnote).foregroundStyle(.orange)
            }
            HStack {
                Button("Back") { go(.check) }
                Spacer()
            }
            .font(.callout)
        }
    }

    private func markStep(_ i: Int) -> some View {
        let target = Self.targets[i]
        let verdict = readingVerdict(target: target)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Put \(noun) \(distanceText(target)) from the front of the lens. Use a tape measure.")
                .font(.subheadline)

            HStack {
                Text("Phone reads:")
                Text(controller.distance.map { String(format: "%.2f m", $0) } ?? "no reading")
                    .bold().monospacedDigit()
                Spacer()
                Label(verdict.text, systemImage: verdict.icon)
                    .font(.footnote).foregroundStyle(verdict.color)
            }

            if canFixSize(target: target) {
                Button("Reading is off? Match size to \(distanceText(target))") { fixSize(target: target) }
                    .font(.footnote)
            }

            Text("Drag until the subject is as sharp as you can get it on the camera's monitor. Use the small buttons for fine adjustment.")
                .font(.footnote).foregroundStyle(.secondary)
            focusControls

            Button { mark(i) } label: {
                Text("Mark sharp").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(controller.distance == nil)

            HStack {
                Button("Back") { go(i == 0 ? .lensTest : .mark(i - 1)) }
                Spacer()
                Button("Skip this distance") { advance(from: i) }
            }
            .font(.callout)
        }
    }

    private var doneStep: some View {
        let points = controller.focusMap.points
        return VStack(alignment: .leading, spacing: 10) {
            Text("\(points.count) marks saved for \(controller.activeProfile.name), \(tracker.subject.title) tracking.")
                .font(.subheadline)
            ForEach(points) { p in
                HStack {
                    Text(String(format: "%.2f m", p.distance))
                    Spacer()
                    Text(String(format: "focus %.3f", p.focus)).foregroundStyle(.secondary)
                }
                .font(.footnote)
            }
            if points.count < 2 {
                Text("You need at least 2 marks. Go back and add more.")
                    .font(.footnote).foregroundStyle(.orange)
            } else {
                Text("Test it: turn on autofocus, then walk towards and away from the camera.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack {
                Button("Add or redo marks") { go(.mark(0)) }
                Spacer()
                Button("Turn on autofocus") {
                    controller.autofocusOn = true
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .disabled(points.count < 2)
            }
        }
    }

    // MARK: - Pieces

    private var focusControls: some View {
        VStack(spacing: 6) {
            Slider(value: Binding(get: { focus }, set: { setFocus($0) }), in: 0...1)
            HStack {
                Button("−−") { setFocus(focus - 0.02) }
                Button("−") { setFocus(focus - 0.002) }
                Spacer()
                Text(String(format: "%.3f", focus)).monospacedDigit()
                Spacer()
                Button("+") { setFocus(focus + 0.002) }
                Button("++") { setFocus(focus + 0.02) }
            }
            .buttonStyle(.bordered)
        }
    }

    private func checkRow(_ ok: Bool, _ text: String) -> some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(ok ? Color.green : Color.orange)
    }

    // MARK: - Logic

    private var stepCount: Int { 3 + Self.targets.count }

    private var stepNumber: Int {
        switch step {
        case .check: return 1
        case .lensTest: return 2
        case .mark(let i): return 3 + i
        case .done: return stepCount
        }
    }

    private var title: String {
        switch step {
        case .check: return "Check your setup"
        case .lensTest: return "Test the lens"
        case .mark(let i): return "Mark sharp at \(distanceText(Self.targets[i]))"
        case .done: return "All done"
        }
    }

    private var noun: String {
        switch tracker.subject {
        case .face: return "the person (face towards the camera)"
        case .body: return "the person (both shoulders in view)"
        case .animal: return "the animal (facing the camera)"
        case .object: return "the object (tap it above so the box locks on)"
        }
    }

    private var zoomMismatch: Int? {
        guard let mm = camera.reportedZoomMM, let f = controller.activeProfile.focalLengthMM,
              abs(f - mm) > 2 else { return nil }
        return mm
    }

    private func distanceText(_ d: Double) -> String { String(format: "%g m", d) }

    private func go(_ s: Step) { step = s }

    private func advance(from i: Int) {
        step = i + 1 < Self.targets.count ? .mark(i + 1) : .done
    }

    private func mark(_ i: Int) {
        controller.markSharp(focus: focus)
        advance(from: i)
    }

    private func setFocus(_ v: Double) {
        focus = min(max(v, 0), 1)
        controller.manualFocus(focus)
    }

    private func readingVerdict(target: Double) -> (text: String, icon: String, color: Color) {
        guard let d = controller.distance else {
            return ("No subject found", "exclamationmark.triangle.fill", .orange)
        }
        let error = abs(d - target) / target
        if error <= 0.15 { return ("Matches", "checkmark.circle.fill", .green) }
        return ("Off by \(Int((error * 100).rounded()))%", "exclamationmark.triangle.fill", .orange)
    }

    /// Without LiDAR the distance comes from an assumed real size. Before the first mark you can
    /// correct that size so the reading matches the tape measure.
    private func canFixSize(target: Double) -> Bool {
        guard !tracker.hasLiDAR, controller.focusMap.points.isEmpty, let d = controller.distance else { return false }
        return abs(d - target) / target > 0.06
    }

    private func fixSize(target: Double) {
        guard let d = controller.distance, d > 0 else { return }
        let range = tracker.subject.widthRange
        tracker.assumedWidthCm = min(max(tracker.assumedWidthCm * target / d, range.lowerBound), range.upperBound)
    }
}
