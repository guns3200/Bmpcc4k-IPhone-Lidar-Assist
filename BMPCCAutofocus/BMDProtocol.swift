import Foundation

/// Pure (no CoreBluetooth) encoding/decoding of the Blackmagic Camera Control protocol,
/// so it can be unit tested without a camera.
///
/// Packet layout (little endian), as used over Bluetooth:
///   [0] destination (0xFF = broadcast)
///   [1] length of the command data that follows the 4-byte header
///   [2] command id (0 = change configuration)
///   [3] reserved
///   [4] category   (0 = Lens)
///   [5] parameter  (0 = Focus)
///   [6] data type  (0x80 = fixed16)
///   [7] operation  (0 = assign value)
///   [8...] data    (fixed16 = Int16 of value * 2048)
/// The whole packet is padded with zeros to a multiple of 4 bytes.
enum BMDProtocol {
    static let lensCategory: UInt8 = 0
    static let focusParameter: UInt8 = 0
    static let fixed16Type: UInt8 = 0x80
    static let int16Type: UInt8 = 0x02
    static let zoomMMParameter: UInt8 = 7

    static func fixed16(_ value: Double) -> Int16 {
        let clamped = max(-16.0, min(15.9995, value))
        return Int16((clamped * 2048.0).rounded())
    }

    static func decodeFixed16(low: UInt8, high: UInt8) -> Double {
        let raw = Int16(bitPattern: UInt16(low) | (UInt16(high) << 8))
        return Double(raw) / 2048.0
    }

    /// Lens focus, 0.0 = near, 1.0 = far.
    static func focusPacket(_ value: Double) -> Data {
        let v = fixed16(max(0, min(1, value)))
        let u = UInt16(bitPattern: v)
        var bytes: [UInt8] = [
            0xFF, 0x06, 0x00, 0x00,
            lensCategory, focusParameter, fixed16Type, 0x00,
            UInt8(u & 0xFF), UInt8(u >> 8),
        ]
        while bytes.count % 4 != 0 { bytes.append(0) }
        return Data(bytes)
    }

    struct Update: Equatable {
        var category: UInt8
        var parameter: UInt8
        var dataType: UInt8
        var payload: [UInt8]
    }

    /// Splits a notification into its commands. A notification may hold several packed commands.
    static func parse(_ data: Data) -> [Update] {
        let b = [UInt8](data)
        var updates: [Update] = []
        var i = 0
        while i + 4 <= b.count {
            let length = Int(b[i + 1])
            let end = i + 4 + length
            guard end <= b.count else { break }
            if b[i + 2] == 0, length >= 4 {
                updates.append(Update(category: b[i + 4],
                                      parameter: b[i + 5],
                                      dataType: b[i + 6],
                                      payload: Array(b[(i + 8)..<end])))
            }
            i = (end + 3) & ~3
        }
        return updates
    }

    /// The lens focus value (0...1) if the notification contains one.
    static func focusValue(in data: Data) -> Double? {
        for u in parse(data)
        where u.category == lensCategory && u.parameter == focusParameter
            && u.dataType == fixed16Type && u.payload.count >= 2 {
            return decodeFixed16(low: u.payload[0], high: u.payload[1])
        }
        return nil
    }

    // Metadata the camera may broadcast about the lens (group 12, UTF-8 strings). Whether the BMPCC 4K
    // sends these over Bluetooth, and for which lenses, is NOT confirmed yet: this is read for display
    // and diagnosis only and never drives focus.
    static let metadataCategory: UInt8 = 12
    static let stringType: UInt8 = 5
    static let lensTypeParameter: UInt8 = 9
    static let lensDistanceParameter: UInt8 = 12

    /// A metadata text value (for example the lens name) if the notification contains one.
    static func metadataString(in data: Data, parameter: UInt8) -> String? {
        for u in parse(data)
        where u.category == metadataCategory && u.parameter == parameter && u.dataType == stringType {
            let text = String(decoding: u.payload.prefix { $0 != 0 }, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    static func lensType(in data: Data) -> String? { metadataString(in: data, parameter: lensTypeParameter) }
    static func lensDistance(in data: Data) -> String? { metadataString(in: data, parameter: lensDistanceParameter) }

    /// Reads a lens distance text such as "1.2m", "1200mm", "120 cm", "4ft" or "Inf" as metres.
    /// The exact format the camera uses is not documented, so this is deliberately forgiving and
    /// returns nil for anything it does not understand. Infinity is returned as `.infinity`.
    static func metres(fromLensDistance text: String) -> Double? {
        let t = text.lowercased().replacingOccurrences(of: " ", with: "")
        if t.hasPrefix("inf") || t.contains("∞") { return .infinity }
        let number = t.prefix { $0.isNumber || $0 == "." || $0 == "," }.replacingOccurrences(of: ",", with: ".")
        guard let value = Double(number), value >= 0 else { return nil }
        let unit = t.dropFirst(number.count)
        switch unit {
        case "mm": return value / 1000
        case "cm": return value / 100
        case "m", "": return value
        case "ft", "'": return value * 0.3048
        case "in", "\"": return value * 0.0254
        default: return nil
        }
    }

    /// The lens focal length in mm if the notification contains one (Lens / zoom, int16).
    static func zoomMM(in data: Data) -> Int? {
        for u in parse(data)
        where u.category == lensCategory && u.parameter == zoomMMParameter
            && u.dataType == int16Type && u.payload.count >= 2 {
            return Int(Int16(bitPattern: UInt16(u.payload[0]) | (UInt16(u.payload[1]) << 8)))
        }
        return nil
    }
}
