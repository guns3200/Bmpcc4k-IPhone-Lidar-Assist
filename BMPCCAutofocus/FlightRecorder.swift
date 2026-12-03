import Foundation
import Combine          // ObservableObject / @Published (Foundation alone does not provide them)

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
    // Raw measurements behind the reading (TrackerDiag), added 1 Dec after Test 02: they tell a real move
    // from a misread face. Placed before `status` so the earlier columns keep their positions.
    var faceWidthPx: Double? = nil   // followed face box width, pixels
    var yaw: Double? = nil           // head turn, radians
    var faces: Int? = nil            // faces found in the frame (face mode)
    var bodyM: Double? = nil         // shoulders' reading of the same person, metres (no mount offset)
    var check = ""                   // "veto" when the shoulders overrode a turned face
    // Three separate measurements, added after the review of Test 03: `commanded` is what the driver asked for
    // and `sent` means it was queued for Bluetooth on this line (a newer value can replace it before it goes
    // out); tx_* is the packet that really went over the air; lens_* is what the camera reported back. The
    // times are absolute (system uptime) here and written on the log's own clock, like t_s.
    var txFocus: Double? = nil       // newest focus packet written to the camera
    var txAt: Double? = nil          // when it was written
    var txAckMs: Double? = nil       // its acknowledgement round trip; blank while still in flight
    var lensFocusAt: Double? = nil   // when the camera's focus report last changed
    var lensDistanceRaw: String? = nil // lens distance exactly as the camera sent it (metadata 12.12)
    var lensDistanceAt: Double? = nil  // when that text last changed
    var pitch: Double? = nil         // head tilt down/up, radians as Vision gives it (2 Dec: looking down misread)
    var who: String? = nil           // recognition, watch only: the known person the followed face looks most like
    var whoDist: Double? = nil       //   its feature-print distance (smaller = more alike)
    var whoNext: Double? = nil       //   the next known person's distance
    var status = ""                  // tracker status line (or the event text)

    static let header = "t_s,kind,detect_ms,handoff_ms,raw_m,conf,via_body,lost,engine,smoothed_m,target_m,speed_mps,tau_s,map_focus,commanded,sent,af,lens_focus,lens_dist_m,bt_ms,face_px,yaw,faces,body_m,check,tx_focus,tx_t_s,tx_ack_ms,lens_focus_t_s,lens_dist_raw,lens_dist_t_s,pitch,who,who_d,who_next,status"

    var csv: String {
        func n(_ v: Double?, _ digits: Int) -> String {
            guard let v = v, v.isFinite else { return "" }
            return String(format: "%.\(digits)f", v)
        }
        func flag(_ b: Bool) -> String { b ? "1" : "0" }
        // Built one column at a time: one long array literal of mixed expressions is slow for the compiler.
        // Enough digits that a replay of the log reproduces the app's commands (tools/replay checks this).
        var c: [String] = []
        c.reserveCapacity(32)
        c.append(n(t, 4))
        c.append(kind)
        c.append(n(detectMs, 1))
        c.append(n(handoffMs, 1))
        c.append(n(rawM, 4))
        c.append(n(confidence, 3))
        c.append(flag(viaBody))
        c.append(flag(lost))
        c.append(engineState ?? "")
        c.append(n(smoothedM, 4))
        c.append(n(targetM, 4))
        c.append(n(speedMS, 3))
        c.append(n(tau, 3))
        c.append(n(mapFocus, 5))
        c.append(n(commanded, 5))
        c.append(flag(sent))
        c.append(flag(afOn))
        c.append(n(lensFocus, 5))
        c.append(n(lensDistanceM, 3))
        c.append(n(bluetoothMs, 1))
        c.append(n(faceWidthPx, 1))
        c.append(n(yaw, 3))
        c.append(faces.map(String.init) ?? "")
        c.append(n(bodyM, 3))
        c.append(check)
        c.append(n(txFocus, 5))
        c.append(n(txAt, 4))
        c.append(n(txAckMs, 1))
        c.append(n(lensFocusAt, 4))
        c.append(lensDistanceRaw.map(FlightRow.quote) ?? "")
        c.append(n(lensDistanceAt, 4))
        c.append(n(pitch, 3))
        c.append(who.map(FlightRow.quote) ?? "")
        c.append(n(whoDist, 3))
        c.append(n(whoNext, 3))
        c.append(FlightRow.quote(status))
        return c.joined(separator: ",")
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
    static let keepFiles = 40         // more, now that logs also record by themselves while AF is on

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
        let zero = t0 ?? time
        var r = row
        r.t = time - zero
        // Bluetooth and lens-report times arrive as absolute uptimes: put them on the log's clock.
        r.txAt = r.txAt.map { $0 - zero }
        r.lensFocusAt = r.lensFocusAt.map { $0 - zero }
        r.lensDistanceAt = r.lensDistanceAt.map { $0 - zero }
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

    /// Writes what is buffered now (before sharing the file that is still being recorded).
    func flushNow() { if isRecording { flush() } }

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
