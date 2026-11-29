import SwiftUI

/// One drop-down for lens presets, used in the top bar and in Calibrate. It always shows which preset is
/// active and which tracking modes it is calibrated for. Every change (switching, new, rename, duplicate,
/// delete, and every calibration mark) saves automatically; there is no Save button to forget.
struct LensPresetMenu: View {
    enum Style { case topBar, row }

    @ObservedObject var controller: FocusController
    var reportedMM: Int?
    var style: Style = .row

    @State private var showNew = false
    @State private var showRename = false
    @State private var showDelete = false
    @State private var name = ""
    @State private var mm = ""

    private var active: FocusProfile { controller.activeProfile }

    var body: some View {
        Menu {
            Section("Lens presets") {
                ForEach(controller.library.profiles) { p in
                    Button { controller.selectProfile(p.id) } label: {
                        if p.id == controller.library.activeID {
                            Label { Text(p.name); Text(Self.summary(p)) } icon: { Image(systemName: "checkmark") }
                        } else {
                            Text(p.name)
                            Text(Self.summary(p))
                        }
                    }
                }
            }
            Section {
                Button {
                    name = ""
                    mm = reportedMM.map(String.init) ?? ""
                    showNew = true
                } label: { Label("New preset…", systemImage: "plus") }
                Button { controller.duplicateActiveProfile() } label: {
                    Label("Duplicate “\(active.name)”", systemImage: "plus.square.on.square")
                }
                Button {
                    name = active.name
                    mm = active.focalLengthMM.map(String.init) ?? ""
                    showRename = true
                } label: { Label("Rename or set focal length…", systemImage: "pencil") }
                if !controller.library.profiles.contains(where: { $0.name.hasPrefix("7-14mm @") }) {
                    Button { controller.addPanasonic7to14Presets() } label: {
                        Label("Add Panasonic 7-14mm presets", systemImage: "square.stack")
                    }
                }
                if controller.library.profiles.count > 1 {
                    Button(role: .destructive) { showDelete = true } label: {
                        Label("Delete “\(active.name)”…", systemImage: "trash")
                    }
                }
            }
        } label: {
            label
        }
        .alert("New lens preset", isPresented: $showNew) {
            TextField("Name, e.g. Sigma 18-35 at 24 mm", text: $name)
            TextField("Focal length in mm (zoom lenses)", text: $mm).keyboardType(.numberPad)
            Button("Add") { controller.addProfile(name: name, focalLengthMM: Int(mm)) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Starts empty. Calibrate it with the guided calibration. It saves automatically.")
        }
        .alert("Rename preset", isPresented: $showRename) {
            TextField("Name", text: $name)
            TextField("Focal length in mm (leave empty for none)", text: $mm).keyboardType(.numberPad)
            Button("Save") {
                controller.renameActiveProfile(name)
                controller.setActiveFocalLength(Int(mm))
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The focal length lets the app switch to this preset when the camera reports that zoom.")
        }
        .confirmationDialog("Delete “\(active.name)”?", isPresented: $showDelete, titleVisibility: .visible) {
            Button("Delete preset and its marks", role: .destructive) { controller.deleteActiveProfile() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Its calibration marks for every mode are deleted too. Use Backup first if you might want them back.")
        }
    }

    @ViewBuilder
    private var label: some View {
        switch style {
        case .topBar:
            HStack(spacing: 4) {
                Image(systemName: "camera.aperture")
                Text(active.name).lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2)
            }
        case .row:
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(active.name).font(.headline).foregroundStyle(.primary)
                    Text(Self.summary(active)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.up.chevron.down").foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
    }

    /// "10 mm · Face, Object calibrated" or "Not calibrated yet".
    static func summary(_ p: FocusProfile) -> String {
        let modes = p.calibratedModes.compactMap { Subject(rawValue: $0)?.title }
        let calibration = modes.isEmpty ? "Not calibrated yet" : modes.joined(separator: ", ") + " calibrated"
        return p.focalLengthMM.map { "\($0) mm · " + calibration } ?? calibration
    }
}
