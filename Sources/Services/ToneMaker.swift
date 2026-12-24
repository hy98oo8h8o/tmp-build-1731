import Foundation

/// Small sounds made from numbers: no sound files, nothing borrowed. Pure.
enum ToneMaker {
    struct Part { var pitches: [Double]; var seconds: Double; var level = 0.35 }

    /// 16-bit mono WAV. Every part fades in and out, so nothing clicks.
    static func wav(_ parts: [Part], rate: Int = 22_050) -> Data {
        var samples: [Int16] = []
        for part in parts {
            let count = Int(part.seconds * Double(rate)), fade = max(1, min(count / 2, rate / 200))
            for i in 0..<count {
                let time = Double(i) / Double(rate)
                let edge = min(1, Double(min(i, count - 1 - i)) / Double(fade))
                let sum = part.pitches.reduce(0) { $0 + sin(2 * Double.pi * $1 * time) } / Double(max(1, part.pitches.count))
                samples.append(Int16(max(-1, min(1, sum * part.level * edge)) * 32_000))
            }
        }
        var data = Data()
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let size = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); add(36 + size)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); add(UInt32(16)); add(UInt16(1)); add(UInt16(1))
        add(UInt32(rate)); add(UInt32(rate * 2)); add(UInt16(2)); add(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); add(size)
        samples.forEach { add($0) }
        return data
    }

    /// The two pitches of a phone key.
    static func key(_ key: Character) -> [Part]? {
        let rows = ["123", "456", "789", "*0#"], low = [697.0, 770, 852, 941], high = [1209.0, 1336, 1477]
        for (row, keys) in rows.enumerated() {
            if let column = Array(keys).firstIndex(of: key) { return [Part(pitches: [low[row], high[column]], seconds: 0.12, level: 0.25)] }
        }
        return nil
    }
}
