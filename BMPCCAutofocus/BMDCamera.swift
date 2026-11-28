import CoreBluetooth

/// Bluetooth LE link to a Blackmagic Pocket Cinema Camera (tested protocol: BMPCC 4K/6K).
/// Pair once from the camera's Bluetooth menu; iOS shows the PIN prompt on first connect.
final class BMDCamera: NSObject, ObservableObject {
    static let cameraService = CBUUID(string: "291D567A-6D75-11E6-8B77-86F30CA893D3")
    static let outgoingControl = CBUUID(string: "5DD3465F-1AEE-4299-8493-D2ECA2F8E1BB")
    static let incomingControl = CBUUID(string: "B864E140-76A0-416A-BF30-5876504537D9")

    enum State: Equatable { case bluetoothOff, idle, scanning, connecting, connected }

    struct DiscoveredCamera: Identifiable, Equatable {
        let id: UUID
        let name: String
        let rssi: Int
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var cameras: [DiscoveredCamera] = []
    @Published private(set) var connectedName: String?
    /// Focus value (0...1) the camera last reported, if it reports one.
    @Published private(set) var reportedFocus: Double?
    /// Focal length in mm the camera last reported, if the lens/adapter provides it.
    @Published private(set) var reportedZoomMM: Int?
    @Published private(set) var lastError: String?
    /// Diagnostics deliberately report observable BLE facts, not guessed adapter firmware.
    @Published private(set) var diagnosticLines: [String] = []
    @Published private(set) var lastWriteStatus: String = "No focus command sent"
    @Published private(set) var lastNotificationAt: Date?
    @Published private(set) var notificationCount: Int = 0
    @Published private(set) var writeCount: Int = 0
    @Published private(set) var focusUpdateCount: Int = 0
    @Published private(set) var selectedWriteMode: String = "Not determined"

    private lazy var central = CBCentralManager(delegate: self, queue: .main)
    private var known: [UUID: CBPeripheral] = [:]
    private var peripheral: CBPeripheral?
    private var outgoing: CBCharacteristic?
    private var incoming: CBCharacteristic?
    private var wantsConnection = false

    private var pendingFocus: Double?
    private var writeInFlight = false
    private var writeStarted = Date.distantPast

    private static let lastCameraKey = "lastCameraID"

    override init() {
        super.init()
        _ = central   // start the manager so state updates arrive
    }

    // MARK: - Connecting

    func startScan() {
        guard central.state == .poweredOn else { state = .bluetoothOff; return }
        cameras = []
        for p in central.retrieveConnectedPeripherals(withServices: [Self.cameraService]) {
            remember(p, name: p.name, rssi: 0)
        }
        central.scanForPeripherals(withServices: [Self.cameraService])
        state = .scanning
    }

    func stopScan() {
        central.stopScan()
        if state == .scanning { state = .idle }
    }

    func connect(_ id: UUID) {
        guard let p = known[id] else { return }
        central.stopScan()
        wantsConnection = true
        peripheral = p
        p.delegate = self
        state = .connecting
        UserDefaults.standard.set(id.uuidString, forKey: Self.lastCameraKey)
        central.connect(p)
    }

    func disconnect() {
        wantsConnection = false
        if let p = peripheral { central.cancelPeripheralConnection(p) }
        resetLink()
        state = .idle
    }

    private func reconnectLastCamera() {
        guard let s = UserDefaults.standard.string(forKey: Self.lastCameraKey),
              let id = UUID(uuidString: s),
              let p = central.retrievePeripherals(withIdentifiers: [id]).first else { return }
        known[id] = p
        connect(id)
    }

    private func remember(_ p: CBPeripheral, name: String?, rssi: Int) {
        known[p.identifier] = p
        let display = name ?? p.name ?? "Blackmagic camera"
        let item = DiscoveredCamera(id: p.identifier, name: display, rssi: rssi)
        if let i = cameras.firstIndex(where: { $0.id == item.id }) { cameras[i] = item } else { cameras.append(item) }
    }

    private func resetLink() {
        outgoing = nil
        incoming = nil
        connectedName = nil
        reportedFocus = nil
        reportedZoomMM = nil
        pendingFocus = nil
        writeInFlight = false
        selectedWriteMode = "Not determined"
        lastWriteStatus = "Disconnected"
        appendDiagnostic("Link reset")
    }

    private func appendDiagnostic(_ message: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        diagnosticLines.append("\(stamp)  \(message)")
        if diagnosticLines.count > 80 { diagnosticLines.removeFirst(diagnosticLines.count - 80) }
    }

    // MARK: - Focus

    /// 0.0 = near, 1.0 = far. Writes are coalesced so the newest value always wins.
    func sendFocus(_ value: Double) {
        guard value.isFinite else { return }
        pendingFocus = max(0, min(1, value))
        flush()
    }

    private func flush() {
        guard let p = peripheral, let c = outgoing, let v = pendingFocus else { return }
        if writeInFlight, Date().timeIntervalSince(writeStarted) < 0.5 { return }
        guard c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) else {
            lastWriteStatus = "Unavailable: camera characteristic is not writable"
            appendDiagnostic(lastWriteStatus)
            pendingFocus = nil
            return
        }
        pendingFocus = nil
        writeInFlight = c.properties.contains(.write)
        writeStarted = Date()
        let type: CBCharacteristicWriteType = c.properties.contains(.write) ? .withResponse : .withoutResponse
        selectedWriteMode = type == .withResponse ? "Write with response" : "Write without response"
        writeCount += 1
        lastWriteStatus = "Sent focus \(String(format: "%.3f", v)); awaiting BLE acknowledgement/state update"
        let packet = BMDProtocol.focusPacket(v)
        appendDiagnostic("TX focus=\(String(format: "%.3f", v)) (\(selectedWriteMode))")
        appendDiagnostic("TX packet [\(BMDProtocol.hex(packet))]")
        p.writeValue(packet, for: c, type: type)
        if type == .withoutResponse {
            // CoreBluetooth provides no per-packet acknowledgement for this mode.
            lastWriteStatus = "Sent without response; physical lens movement is unconfirmed"
            appendDiagnostic("No-response write queued; lens movement not confirmed")
        }
    }
}

// MARK: - CoreBluetooth delegates

extension BMDCamera: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        appendDiagnostic("Bluetooth state: \(central.state.rawValue)")
        if central.state == .poweredOn {
            if state == .bluetoothOff { state = .idle }
            if peripheral == nil { reconnectLastCamera() }
        } else {
            state = .bluetoothOff
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        remember(peripheral, name: name, rssi: RSSI.intValue)
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.delegate = self
        appendDiagnostic("Connected to peripheral; discovering Blackmagic service")
        peripheral.discoverServices([Self.cameraService])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        lastError = error?.localizedDescription
        state = .idle
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        resetLink()
        if wantsConnection {
            // CoreBluetooth keeps this request open and reconnects when the camera comes back.
            state = .connecting
            central.connect(peripheral)
        } else {
            state = .idle
        }
    }
}

extension BMDCamera: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.cameraService }) else {
            lastError = error?.localizedDescription ?? "Camera service not found"
            appendDiagnostic("Service discovery failed: \(lastError ?? "unknown error")")
            return
        }
        peripheral.discoverCharacteristics([Self.outgoingControl, Self.incomingControl], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            lastError = "Characteristic discovery: \(error.localizedDescription)"
            appendDiagnostic(lastError!)
        }
        for c in service.characteristics ?? [] {
            let props = c.properties
            let names: [String] = [
                (props.contains(.read) ? "read" : nil),
                (props.contains(.write) ? "write" : nil),
                (props.contains(.writeWithoutResponse) ? "writeWithoutResponse" : nil),
                (props.contains(.notify) ? "notify" : nil),
                (props.contains(.indicate) ? "indicate" : nil)
            ].compactMap { $0 }
            appendDiagnostic("Characteristic \(c.uuid.uuidString): \(names.isEmpty ? "no standard properties" : names.joined(separator: ", "))")
            if c.uuid == Self.outgoingControl { outgoing = c }
            if c.uuid == Self.incomingControl {
                incoming = c
                // Subscribe only when the characteristic advertises a supported update mode.
                if props.contains(.notify) || props.contains(.indicate) {
                    peripheral.setNotifyValue(true, for: c)
                } else {
                    appendDiagnostic("Incoming characteristic does not advertise notify/indicate")
                }
            }
        }
        if outgoing != nil {
            connectedName = peripheral.name ?? "Blackmagic camera"
            state = .connected
            lastError = nil
            appendDiagnostic("Control characteristics discovered; camera link ready")
            flush()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            lastError = "Notification subscription failed: \(error.localizedDescription)"
            appendDiagnostic(lastError!)
        } else {
            appendDiagnostic("Incoming notifications \(characteristic.isNotifying ? "enabled" : "disabled")")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            lastError = "Incoming state error: \(error.localizedDescription)"
            appendDiagnostic(lastError!)
            return
        }
        guard characteristic.uuid == Self.incomingControl, let data = characteristic.value else { return }
        notificationCount += 1
        lastNotificationAt = Date()
        let updates = BMDProtocol.parse(data)
        let hex = data.map { String(format: "%02X", $0) }.joined(separator: " ")
        appendDiagnostic("RX [\(hex)] (\(updates.count) parsed update(s))")
        for description in BMDProtocol.diagnosticDescriptions(in: data) {
            appendDiagnostic(description)
        }
        if updates.isEmpty {
            appendDiagnostic("RX could not be structurally decoded; raw bytes retained above")
        }
        if let focus = BMDProtocol.focusValue(in: data) {
            reportedFocus = focus
            focusUpdateCount += 1
            appendDiagnostic("Camera-reported focus=\(String(format: "%.3f", focus))")
        }
        if let mm = BMDProtocol.zoomMM(in: data), mm > 0 {
            reportedZoomMM = mm
            appendDiagnostic("Camera-reported focal length=\(mm) mm")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writeInFlight = false
        if let error {
            lastError = "Focus write failed: \(error.localizedDescription)"
            lastWriteStatus = lastError!
            appendDiagnostic(lastWriteStatus)
        } else {
            lastWriteStatus = "BLE write acknowledged; physical lens movement still unconfirmed"
            appendDiagnostic("BLE write acknowledged (not proof of lens movement)")
        }
        flush()
    }
}
