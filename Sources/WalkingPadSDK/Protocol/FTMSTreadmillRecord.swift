/// The More Data flag marks intermediate notifications in a single treadmill
/// record. Instantaneous speed is only present in the final notification.
struct FTMSTreadmillRecord {
    private var fields: [Int: [UInt8]] = [:]
    private static let fieldWidths = [2, 2, 3, 4, 4, 1, 1, 5, 1, 1, 2, 2, 4]

    mutating func receive(_ data: [UInt8]) -> TreadmillStatus? {
        guard data.count >= 2 else {
            fields.removeAll()
            return nil
        }
        let flags = Int(data[0]) | Int(data[1]) << 8
        let more = flags & 1 != 0
        if !more, fields.isEmpty { return FTMSParser.parseTreadmillData(data) }

        var offset = 2
        for (bit, width) in Self.fieldWidths.enumerated() {
            let present = bit == 0 ? !more : flags & (1 << bit) != 0
            if present {
                guard offset + width <= data.count else {
                    fields.removeAll()
                    return nil
                }
                fields[bit] = Array(data[offset..<offset + width])
                offset += width
            }
        }
        guard !more else { return nil }
        var mergedFlags = 0
        var payload: [UInt8] = []
        for bit in fields.keys.sorted() {
            if bit > 0 { mergedFlags |= 1 << bit }
            payload += fields[bit] ?? []
        }
        fields.removeAll()
        let header = [UInt8(truncatingIfNeeded: mergedFlags), UInt8(mergedFlags >> 8)]
        return FTMSParser.parseTreadmillData(header + payload)
    }
}
