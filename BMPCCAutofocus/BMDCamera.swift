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
    /// Lens name and focus distance as text, IF the camera broadcasts them (not confirmed for every
    /// lens or adapter). Shown for diagnosis only; they never move the lens.
    @Published private(set) var reportedLensType: String?
    @Published private(set) var reportedLensDistance: String?
    @Published private(set) var lastError: String?
    /// Diagnostics (not published, so they never redraw the UI): Bluetooth write round trips, seconds,
    /// from handing a focus packet to CoreBluetooth to the camera's acknowledgement. Last 30.
    private(set) var writeRoundTrips: [Double] = []
    private(set) var writesSent = 0
    private var writeStartedUptime: TimeInterval = 0
    /// What really went over the air, kept apart from what the app asked for (a queued value can be replaced
    /// by a newer one before it is written): the newest focus packet written to the camera, when (system
    /// uptime, 0 = none yet), and its acknowledgement round trip once the camera confirms it (nil while in flight).
    private(set) var lastWrittenFocus: Double?
    private(set) var lastWrittenAt: TimeInterval = 0
    private(set) var lastWriteAck: Double?
    /// When the camera's own lens reports last changed (system uptime, 0 = never). These reports are the only
    /// lens feedback there is: the focus value (not sent for every lens) and the lens distance text, which the
    /// Sigma on the Metabones sends in coarse steps.
    private(set) var reportedFocusChangedAt: TimeInterval = 0
    private(set) var lensDistanceChangedAt: TimeInterval = 0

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
        reportedLensType = nil
        reportedLensDistance = nil
        pendingFocus = nil
        writeInFlight = false
        lastWrittenFocus = nil
        lastWrittenAt = 0
        lastWriteAck = nil
        reportedFocusChangedAt = 0
        lensDistanceChangedAt = 0
    }

    // MARK: - Focus

    /// 0.0 = near, 1.0 = far. Writes are coalesced so the newest value always wins.
    func sendFocus(_ value: Double) {
        pendingFocus = max(0, min(1, value))
        flush()
    }

    private func flush() {
        guard let p = peripheral, let c = outgoing, let v = pendingFocus else { return }
        if writeInFlight, Date().timeIntervalSince(writeStarted) < 0.5 { return }
        pendingFocus = nil
        writeInFlight = true
        writeStarted = Date()
        writeStartedUptime = ProcessInfo.processInfo.systemUptime
        writesSent += 1
        lastWrittenFocus = v
        lastWrittenAt = writeStartedUptime
        lastWriteAck = nil
        p.writeValue(BMDProtocol.focusPacket(v), for: c, type: .withResponse)
    }
}

// MARK: - CoreBluetooth delegates

extension BMDCamera: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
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
            return
        }
        peripheral.discoverCharacteristics([Self.outgoingControl, Self.incomingControl], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == Self.outgoingControl { outgoing = c }
            if c.uuid == Self.incomingControl {
                incoming = c
                // Subscribing is also what triggers the pairing prompt the first time.
                peripheral.setNotifyValue(true, for: c)
            }
        }
        if outgoing != nil {
            connectedName = peripheral.name ?? "Blackmagic camera"
            state = .connected
            lastError = nil
            flush()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.incomingControl, let data = characteristic.value else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let focus = BMDProtocol.focusValue(in: data) {
            if focus != reportedFocus { reportedFocusChangedAt = now }
            reportedFocus = focus
        }
        if let mm = BMDProtocol.zoomMM(in: data), mm > 0 { reportedZoomMM = mm }
        if let name = BMDProtocol.lensType(in: data), name != reportedLensType { reportedLensType = name }
        if let dist = BMDProtocol.lensDistance(in: data), dist != reportedLensDistance {
            reportedLensDistance = dist
            lensDistanceChangedAt = now
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        writeInFlight = false
        if let error { lastError = error.localizedDescription }
        if writeStartedUptime > 0 {
            let roundTrip = ProcessInfo.processInfo.systemUptime - writeStartedUptime
            writeRoundTrips.append(roundTrip)
            if writeRoundTrips.count > 30 { writeRoundTrips.removeFirst() }
            if error == nil { lastWriteAck = roundTrip }
        }
        flush()
    }
}
