import Foundation

/// One line of the flight log: what the phone measured, what the engine made of it, and what was sent to
/// the lens, all on the same clock (ARFrame timestamps / system uptime). Optional values are left empty.
struct FlightRow: Equatable {
    var t: Double                    // seconds since recording started (frame time)
    var kind = "reading"             // "reading", "event" or "mark"
    var detectMs: Double? = nil      // frame captured -> detection finished
    var handoffMs: Double? = nil     // detection finished -> focus engine
    var rawM: Double? = nil          // measured distance incl. the mount offset, metres
    var confidence: Double? = nil
    var viaBody = false
    var lost = false
    var engineState: String? = nil   // idle / tracking / coasting / lost
    var smoothedM: Double? = nil     // filtered distance, metres
    var targetM: Double? = nil       // filtered + prediction, metres
    var speedMS: Double? = nil       // subject speed, m/s (+ = away)
    var tau: Double? = nil           // smoothing time constant used, s
    var mapFocus: Double? = nil      // focus the calibration curve gives for the target (before limits)
    var commanded: Double? = nil     // focus value the driver produced
    var sent = false                 // a Bluetooth command went out on this line
    var afOn = false
    var lensFocus: Double? = nil     // focus value the camera last reported
    var lensDistanceM: Double? = nil // focus distance the lens last reported (metadata 12.12)
    var bluetoothMs: Double? = nil   // latest command -> camera reply round trip
    var status = ""                  // tracker status line (or the event text)

    static let header = "t_s,kind,detect_ms,handoff_ms,raw_m,conf,via_body,lost,engine,smoothed_m,target_m,speed_mps,tau_s,map_focus,commanded,sent,af,lens_focus,lens_dist_m,bt_ms,status"

    var csv: String {
        func n(_ v: Double?, _ digits: Int) -> String {
            guard let v, v.isFinite else { return "" }
            return String(format: "%.\(digits)f", v)
        }
        // Enough digits that a replay of the log reproduces the app's commands (tools/replay checks this).
        return [n(t, 4), kind, n(detectMs, 1), n(handoffMs, 1), n(rawM, 4), n(confidence, 3),
                viaBody ? "1" : "0", lost ? "1" : "0", engineState ?? "", n(smoothedM, 4), n(targetM, 4),
                n(speedMS, 3), n(tau, 3), n(mapFocus, 5), n(commanded, 5), sent ? "1" : "0", afOn ? "1" : "0",
                n(lensFocus, 5), n(lensDistanceM, 3), n(bluetoothMs, 1), FlightRow.quote(status)]
            .joined(separator: ",")
    }

    /// CSV-safe text: quoted, inner quotes doubled, line breaks removed.
    static func quote(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return "\"" + flat.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

/// Records the autofocus pipeline to a CSV file in the app's Documents/FlightLogs folder, for sharing
/// and analysis (replay in the simulator, exact delays, where focus went wrong). Off unless started.
/// Rows are buffered and written on a background queue every ~2 s, so a crash loses at most that much.
final class FlightRecorder: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var rowCount = 0
    @Published private(set) var startedAt: Date?
    @Published private(set) var lastFile: URL?

    /// Safety stop so a forgotten recording can't fill the phone: 60 min (about 15 MB at 20 readings/s).
    static let maxDuration: TimeInterval = 60 * 60
    static let keepFiles = 20

    private let queue = DispatchQueue(label: "flight.recorder", qos: .utility)
    private var handle: FileHandle?
    private var buffer: [String] = []
    private var lastFlush: TimeInterval = 0
    private var t0: TimeInterval?
    private var startUptime: TimeInterval = 0

    static var folder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return docs.appendingPathComponent("FlightLogs", isDirectory: true)
    }

    /// Saved logs, newest first.
    static func savedLogs() -> [URL] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey])) ?? []
        return urls.filter { $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static func delete(_ url: URL) { try? FileManager.default.removeItem(at: url) }

    /// File name for a recording started at `date`, sortable by time.
    static func fileName(for date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "flight-\(f.string(from: date)).csv"
    }

    /// Starts a new log. `header` lines describe the setup (preset, marks, settings) and are written as
    /// "# ..." comments above the column names.
    func start(header: [String]) {
        guard !isRecording else { return }
        let now = Date()
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let url = Self.folder.appendingPathComponent(Self.fileName(for: now))
        let top = (header.map { "# " + $0.replacingOccurrences(of: "\n", with: " ") } + [FlightRow.header])
            .joined(separator: "\n") + "\n"
        guard FileManager.default.createFile(atPath: url.path, contents: Data(top.utf8)),
              let h = try? FileHandle(forWritingTo: url) else { return }
        h.seekToEndOfFile()
        handle = h
        buffer.removeAll()
        t0 = nil
        startUptime = ProcessInfo.processInfo.systemUptime
        lastFlush = startUptime
        rowCount = 0
        startedAt = now
        lastFile = url
        isRecording = true
        pruneOldLogs()
    }

    func stop() {
        guard isRecording else { return }
        flush()
        let h = handle
        queue.async { try? h?.close() }
        handle = nil
        isRecording = false
    }

    /// `time` on the frame clock (ARFrame timestamp / system uptime). Main thread.
    func log(_ row: FlightRow, at time: TimeInterval) {
        guard isRecording else { return }
        if t0 == nil { t0 = time }
        var r = row
        r.t = time - (t0 ?? time)
        buffer.append(r.csv)
        rowCount += 1
        let now = ProcessInfo.processInfo.systemUptime
        if now - startUptime > Self.maxDuration { stop(); return }
        if now - lastFlush > 2 { flush() }
    }

    /// A one-off event (AF on, Re-sync, preset change...) or a user "mark" (clap, start of a move).
    func event(_ text: String, kind: String = "event", afOn: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        log(FlightRow(t: 0, kind: kind, afOn: afOn, status: text), at: now)
    }

    private func flush() {
        guard !buffer.isEmpty, let h = handle else { return }
        let chunk = Data((buffer.joined(separator: "\n") + "\n").utf8)
        buffer.removeAll(keepingCapacity: true)
        lastFlush = ProcessInfo.processInfo.systemUptime
        queue.async { h.write(chunk) }
    }

    private func pruneOldLogs() {
        let old = Self.savedLogs().dropFirst(Self.keepFiles)
        for url in old { Self.delete(url) }
    }
}
