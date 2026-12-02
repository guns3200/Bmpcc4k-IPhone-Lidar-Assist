import SwiftUI

/// Step-by-step calibration. It sits over the bottom of the camera view, so you can still see the
/// tracking box (and tap an object to lock onto it) while you work through the steps.
struct CalibrationWizard: View {
    @ObservedObject var controller: FocusController
    @ObservedObject var camera: BMDCamera
    @ObservedObject var tracker: DepthTracker
    /// true when a parent (the landscape side column) already scrolls, so the wizard must not scroll inside it.
    var embedded = false
    var onClose: () -> Void

    /// `extra`: one more mark at any distance the user picks (for example to cover 2.3-2.6 m), stability-gated
    /// like the planned ones. It does not change the plan, and existing marks stay unless one is at the same
    /// distance (a retry).
    private enum Step: Equatable { case check, lensTest, mark(Int), extra, done }

    /// Near, middle and far for the CURRENT tracking mode. Each mode has its own plan, stored
    /// separately (CalibrationPlanStore), so editing one never changes another.
    @State private var plan: CalibrationPlan = .defaults(for: .face)
    /// Every distance the guided calibration walks through, near to far: the three editable ones plus, for a
    /// known lens, its extra recommended distances (e.g. Sigma 18-35 Face: 0.7, 0.9, 1.2, 1.5, 2.5 m), so the
    /// whole recommended set is done in one pass. An extra within 5 % of an editable distance is not repeated.
    private var targets: [Double] {
        let extras = controller.recommendation(for: tracker.subject)?.extras ?? []
        var all = plan.distances
        for e in extras where !all.contains(where: { abs($0 - e) / e < 0.05 }) { all.append(e) }
        return all.sorted()
    }

    @State private var step: Step = .check
    @State private var focus: Double = 0.5
    @State private var lensMoved: Bool?
    @State private var markMessage: String?
    @State private var askReplaceBody = false
    @State private var extraDistance: Double = 2.6
    @State private var justMarked: Int?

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

            if embedded {
                content.frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView {
                    content
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 340)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .onAppear {
            controller.autofocusOn = false
            focus = camera.reportedFocus ?? controller.commandedFocus
            plan = loadPlan(tracker.subject)
        }
        .onChange(of: tracker.subject) { newSubject in
            plan = loadPlan(newSubject)    // each mode has its own distances
            markMessage = nil
        }
    }

    /// This lens's own edited plan, else its recommended distances, else the general defaults.
    private func loadPlan(_ subject: Subject) -> CalibrationPlan {
        CalibrationPlanStore.load(subject, preset: controller.activeProfile.id,
                                  recommended: controller.recommendation(for: subject)?.main)
    }

    /// The first-screen note for a lens with extra recommended distances. Built step by step: one long `+`
    /// chain inside the view was too slow for the compiler to type-check (build error, 30 Nov 2026).
    private func lensPlanText(_ rec: LensRecommendation) -> String {
        let extras: String = rec.extras.map { distanceText($0) }.joined(separator: " and ")
        let order: String = targets.map { distanceText($0) }.joined(separator: ", ")
        var text = "This lens also gets marks at \(extras). "
        text += "You'll do all \(targets.count) in order: \(order). "
        text += "Already-marked ones can be skipped. \(rec.note)"
        return text
    }

    /// What "Use recommended" goes back to for this lens and mode.
    private var recommendedPlan: CalibrationPlan {
        controller.recommendation(for: tracker.subject)?.main ?? .defaults(for: tracker.subject)
    }

    private func edit(_ index: Int, to value: Double) {
        plan.set(index, to: value)
        CalibrationPlanStore.save(plan, for: tracker.subject, preset: controller.activeProfile.id)
    }

    private func distanceEditor(_ index: Int) -> some View {
        // Under 1 m (product work) the stepper moves 2 cm at a time and shows centimetres, plus feet.
        let k = min(max(index, 0), 2)
        let d = plan.distances[k]
        return Stepper(value: Binding(get: { plan.distances[k] }, set: { edit(k, to: $0) }),
                       in: CalibrationPlan.limits, step: d < 1.0 ? 0.02 : 0.1) {
            HStack {
                Text(CalibrationPlan.labels[k])
                Spacer()
                Text(d < 1.0 ? String(format: "%.0f cm (%.1f ft)", d * 100, d / 0.3048)
                             : String(format: "%.1f m", d))
                    .monospacedDigit().bold()
            }
        }
    }

    // MARK: - Steps

    @ViewBuilder
    private var content: some View {
        switch step {
        case .check: checkStep
        case .lensTest: lensTestStep
        case .mark(let i): markStep(i)
        case .extra: extraStep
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
                ForEach(Subject.offered) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            Text("Marks are saved for this mode only, so each mode needs its own calibration.")
                .font(.footnote).foregroundStyle(.secondary)
            if tracker.subject == .body, controller.canLearnBodyFromFace {
                Button {
                    if controller.hasBodyMarks {
                        askReplaceBody = true
                    } else {
                        onClose()
                        controller.startBodyLearning()
                    }
                } label: {
                    Label("Solo: learn Body from your Face calibration", systemImage: "figure.walk")
                }
                .buttonStyle(.bordered)
                Text("Walk into frame facing the camera. The phone tells you out loud where to stand and when each mark is saved.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .confirmationDialog("Body already has marks for this lens preset", isPresented: $askReplaceBody,
                                        titleVisibility: .visible) {
                        Button("Replace Body marks", role: .destructive) {
                            onClose()
                            controller.startBodyLearning(replaceExisting: true)
                        }
                        Button("Keep them and add") {
                            onClose()
                            controller.startBodyLearning()
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("Replacing clears old Body marks that may be bunched together. Face and the other modes are not touched.")
                    }
            }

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
                Picker("Calibrating with", selection: Binding(get: { tracker.person }, set: { tracker.person = $0 })) {
                    ForEach(PersonSize.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("Pick who is in front of the phone while you calibrate: Adult for the laptop face or a grown-up.")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Text("Calibration distances for \(tracker.subject.title)").font(.subheadline.bold())
            Text("Pick distances you can comfortably set up with a tape measure. They are saved for \(tracker.subject.title) only.")
                .font(.footnote).foregroundStyle(.secondary)
            ForEach(0..<3, id: \.self) { distanceEditor($0) }
            ForEach(plan.problems(), id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if let rec = controller.recommendation(for: tracker.subject), !rec.extras.isEmpty {
                Text(lensPlanText(rec))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if plan != recommendedPlan {
                Button("Use the recommended distances") {
                    CalibrationPlanStore.reset(tracker.subject, preset: controller.activeProfile.id)
                    plan = recommendedPlan
                }
                .font(.footnote)
            }

            if marks > 0 {
                Text("This setup already has \(marks) \(tracker.subject.title.lowercased()) marks.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("Start fresh (clear them)", role: .destructive) { controller.resetCalibration() }
                    .font(.footnote)
            }

            Button("Next") { go(.lensTest) }
                .buttonStyle(.borderedProminent)
                .disabled(camera.state != .connected || !plan.isValid)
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
        let target = targets.indices.contains(i) ? targets[i] : (targets.last ?? 1)
        let existing = existingMark(for: i)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Put \(noun) \(distanceText(target)) from the camera's sensor mark (the ⦶ symbol on top of the body). Use a tape measure.")
                .font(.subheadline)
            // Only the three editable distances have an editor; a lens's extra distances are fixed steps.
            // (Showing an editor for step 4 or 5 read past the end of the plan and crashed, 30 Nov 2026.)
            if let j = planIndex(for: target) { distanceEditor(j) }
            if !plan.isValid {
                Text(plan.problems().joined(separator: " ")).font(.footnote).foregroundStyle(.orange)
            }

            // Re-read about four times a second without redrawing the rest of the app.
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                readingCard(target: target)
            }

            if canFixSize(target: target) {
                Button("Reading is off? Match size to \(distanceText(target))") { fixSize(target: target) }
                    .font(.footnote)
            }

            Text("Drag until the subject is as sharp as you can get it on the camera's monitor. Use the small buttons for fine adjustment.")
                .font(.footnote).foregroundStyle(.secondary)
            focusControls

            if let existing {
                Label(String(format: "Already marked: focus %.3f. Marking again replaces only this point.", existing.focus),
                      systemImage: "checkmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let reading = controller.calibrationReading()
                Button { mark(i) } label: {
                    Text("Confirm: subject is at \(distanceText(target)), mark sharp").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!reading.isGood || !plan.isValid)
            }
            if let markMessage {
                Label(markMessage, systemImage: "hand.raised.fill").font(.footnote).foregroundStyle(.orange)
            }

            HStack {
                Button("Back") { go(i == 0 ? .lensTest : .mark(i - 1)) }
                Spacer()
                Button("Skip this distance") { advance(from: i) }
            }
            .font(.callout)
        }
    }

    /// Live reading, its reliability, and whether it is steady enough to record.
    private func readingCard(target: Double) -> some View {
        let reading = controller.calibrationReading()
        let shown = reading.distance ?? controller.distance
        let verdict = readingVerdict(target: target, reading: shown)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(tracker.hasLiDAR ? "Phone measures:" : "Phone estimates:")
                Text(shown.map { EstimateFormat.text($0) } ?? "no reading").bold().monospacedDigit()
                Spacer()
                Label(verdict.text, systemImage: verdict.icon).font(.footnote).foregroundStyle(verdict.color)
            }
            HStack {
                Label(reading.advice, systemImage: reading.isGood ? "checkmark.seal.fill" : "hourglass")
                    .font(.footnote).foregroundStyle(reading.isGood ? Color.green : Color.orange)
                Spacer()
                Text("reliability: \(EstimateFormat.reliability(reading.confidence))").font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    /// The mark (if any) already saved for this step: matched by the distance you confirmed.
    private func existingMark(for i: Int) -> FocusPoint? {
        guard targets.indices.contains(i) else { return nil }
        let target = targets[i]
        return controller.focusMap.points.first { p in
            guard let c = p.confirmed else { return false }
            return abs(c - target) / target < 0.03
        }
    }

    private var extraStep: some View {
        let target = extraDistance
        return VStack(alignment: .leading, spacing: 10) {
            Text("Put \(noun) \(distanceText(target)) from the camera's sensor mark. Use a tape measure.")
                .font(.subheadline)
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                readingCard(target: target)
            }
            Text("Focus by eye with focus peaking, then confirm. Your other marks are not changed.")
                .font(.footnote).foregroundStyle(.secondary)
            focusControls
            TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                let reading = controller.calibrationReading()
                Button {
                    switch controller.markSharp(focus: focus, confirmed: target, requireSteady: true) {
                    case .recorded: markMessage = nil; go(.done)
                    case .rejected(let why): markMessage = why + " Then tap again."
                    }
                } label: {
                    Text("Confirm: subject is at \(distanceText(target)), mark sharp").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!reading.isGood)
            }
            if let markMessage {
                Label(markMessage, systemImage: "hand.raised.fill").font(.footnote).foregroundStyle(.orange)
            }
            Button("Back") { markMessage = nil; go(.done) }.font(.callout)
        }
    }

    private var doneStep: some View {
        let points = controller.focusMap.points
        return VStack(alignment: .leading, spacing: 10) {
            Text("\(points.count) marks saved for \(controller.activeProfile.name), \(tracker.subject.title) tracking.")
                .font(.subheadline)
            ForEach(points) { p in
                HStack {
                    Text(p.confirmed.map { String(format: "%g m (confirmed)", $0) } ?? String(format: "%.2f m", p.distance))
                    Spacer()
                    Text(String(format: "focus %.3f", p.focus)).foregroundStyle(.secondary)
                    if let i = targets.firstIndex(where: { t in p.confirmed.map { abs($0 - t) / t < 0.03 } ?? false }) {
                        Button("Redo") { go(.mark(i)) }.buttonStyle(.bordered)
                    }
                }
                .font(.footnote)
            }
            if let far = points.first?.distance, let near = points.last?.distance, points.count >= 2 {
                Text(String(format: "Autofocus is most accurate between %.1f and %.1f m. Beyond that it extrapolates a little, then holds, with a warning and lower confidence.", near, far))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !tracker.hasLiDAR {
                Text("Distances on screen are estimates from the camera picture, not LiDAR measurements.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            ForEach(controller.focusMap.problems(), id: \.self) { problem in
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote).foregroundStyle(.orange)
            }
            if points.count < 2 {
                Text("You need at least 2 marks. Go back and add more.")
                    .font(.footnote).foregroundStyle(.orange)
            } else {
                Text("Test it: turn on autofocus, then walk towards and away from the camera.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            // Lens-specific marks still to do (they change as field tests teach us more about each lens).
            let missing = controller.missingRecommendedMarks
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Recommended for this lens, not marked yet:").font(.footnote).bold()
                    ForEach(missing, id: \.self) { d in
                        Button("Add a mark at \(distanceText(d))") {
                            extraDistance = d; markMessage = nil; go(.extra)
                        }
                        .buttonStyle(.bordered).font(.footnote)
                    }
                }
            }
            // More reference points: for example 2.3 and 2.6 m if you film further than the far mark.
            Stepper(value: $extraDistance, in: CalibrationPlan.limits, step: extraDistance < 1 ? 0.02 : 0.1) {
                HStack {
                    Text("Add a mark at")
                    Spacer()
                    Text(distanceText(extraDistance)).monospacedDigit().bold()
                }
            }
            .font(.footnote)
            Button("Add this mark") { markMessage = nil; go(.extra) }
                .buttonStyle(.bordered)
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
            // Test 03 (1 Dec): a mark was saved at 1.000 while the lens sat near. The app saves the value set
            // here; the camera did not report the lens position, so focus set any other way goes unseen.
            Text("Focus only with these controls. If you turn the lens ring or use the camera's focus button, the app can't see it and saves the wrong value.")
                .font(.caption).foregroundStyle(.secondary)
            LensReportView(camera: controller.camera)
        }
    }

    private func checkRow(_ ok: Bool, _ text: String) -> some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
            .font(.subheadline)
            .foregroundStyle(ok ? Color.green : Color.orange)
    }

    // MARK: - Logic

    private var stepCount: Int { 3 + targets.count }

    private var stepNumber: Int {
        switch step {
        case .check: return 1
        case .lensTest: return 2
        case .mark(let i): return 3 + i
        case .extra, .done: return stepCount
        }
    }

    private var title: String {
        switch step {
        case .check: return "Check your setup"
        case .lensTest: return "Test the lens"
        case .mark(let i):
            guard targets.indices.contains(i) else { return "Mark" }
            let where_ = distanceText(targets[i])
            if targets.count == 3, CalibrationPlan.labels.indices.contains(i) {
                return "\(CalibrationPlan.labels[i]) mark: \(where_)"
            }
            return "Mark \(i + 1) of \(targets.count): \(where_)"
        case .extra: return "Extra mark: \(distanceText(extraDistance))"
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

    private func distanceText(_ d: Double) -> String {
        d < 1.0 ? String(format: "%.0f cm (%.1f ft)", d * 100, d / 0.3048) : String(format: "%g m", d)
    }

    private func go(_ s: Step) { step = s }

    /// Which of the three editable distances (0 near, 1 middle, 2 far) a step's target is, if any.
    private func planIndex(for target: Double) -> Int? {
        plan.distances.firstIndex { abs($0 - target) < 0.0005 }
    }

    private func advance(from i: Int) {
        markMessage = nil
        step = i + 1 < targets.count ? .mark(i + 1) : .done
    }

    /// Only accepts a steady, confident reading. Otherwise says why and lets you try again; nothing
    /// that was already marked is touched.
    private func mark(_ i: Int) {
        guard targets.indices.contains(i) else { go(.done); return }
        switch controller.markSharp(focus: focus, confirmed: targets[i], requireSteady: true) {
        case .recorded: advance(from: i)
        case .rejected(let why): markMessage = why + " Then tap again."
        }
    }

    private func setFocus(_ v: Double) {
        focus = min(max(v, 0), 1)
        controller.manualFocus(focus)
    }

    private func readingVerdict(target: Double, reading: Double?) -> (text: String, icon: String, color: Color) {
        guard let d = reading else {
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
