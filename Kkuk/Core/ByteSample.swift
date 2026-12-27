import Foundation
import ImageIO

struct ByteSample {
    let windows: [[UInt8]]
    let repeats: Bool

    var isText: Bool {
        windows.enumerated().allSatisfy { index, bytes in
            // Some text exports retain a DOS end-of-file marker (SUB).
            guard bytes.allSatisfy({ $0 >= 32 || (9...13).contains($0) || $0 == 26 }) else { return false }
            // Only a cut through a UTF-8 scalar can leave up to three partial bytes.
            let skip = index == 0 ? 0 : bytes.prefix(3).prefix { $0 & 0xc0 == 0x80 }.count
            let trim = index == windows.count - 1 ? 0 : 3
            return (0...trim).contains { count in
                String(validating: bytes.dropFirst(skip).dropLast(count), as: UTF8.self) != nil
            }
        }
    }

    // Rolling fingerprints find shifted matches across windows and across files.
    // A collision can only change the choice of encoder, never the archived bytes.
    func forEachFingerprint(_ visit: (UInt64) -> Void) {
        let width = 128
        var scale: UInt64 = 1
        for _ in 0..<width { scale = scale &* 257 }
        for bytes in windows where bytes.count >= width {
            var fingerprint: UInt64 = 0, smallest = UInt64.max
            for (index, byte) in bytes.enumerated() {
                fingerprint = fingerprint &* 257 &+ UInt64(byte)
                if index >= width { fingerprint &-= UInt64(bytes[index - width]) &* scale }
                guard index >= width - 1 else { continue }
                // Keep one representative per 16 overlapping spans. Taking the minimum
                // preserves shifted matches without retaining a key at every byte.
                smallest = min(smallest, fingerprint)
                if (index - width + 2).isMultiple(of: 16) || index == bytes.count - 1 {
                    visit(smallest)
                    smallest = .max
                }
            }
        }
    }

    // Check the first OpenType directory in the existing leading window.
    // In a collection, offsets are relative to the start of the file.
    var hasFontDirectory: Bool {
        guard let header = windows.first?.prefix(4096), header.count >= 16 else { return false }
        var directory = 0
        if header.starts(with: "ttcf".utf8) {
            let fonts = header[8..<12].reduce(0) { $0 << 8 | Int($1) }
            directory = header[12..<16].reduce(0) { $0 << 8 | Int($1) }
            guard fonts > 0, directory >= 12 + 4 * fonts, directory <= header.count - 12 else { return false }
        }

        let sfnt = header[directory...]
        guard sfnt.starts(with: [0, 1, 0, 0]) || sfnt.starts(with: "OTTO".utf8) else { return false }
        let count = Int(header[directory + 4]) << 8 | Int(header[directory + 5])
        let first = directory + 12
        let end = first + count * 16
        guard end <= header.count else { return false }
        return stride(from: first, to: end, by: 16).contains { header[$0...].starts(with: "head".utf8) }
    }

    private static func entropy(_ counts: [Int], total: Int) -> Double {
        var value = 0.0
        for count in counts where count > 0 {
            let p = Double(count) / Double(total)
            value -= p * log2(p)
        }
        return value
    }

    private static func byteEntropy(_ bytes: [UInt8]) -> Double {
        var counts = [Int](repeating: 0, count: 256)
        for byte in bytes { counts[Int(byte)] += 1 }
        return entropy(counts, total: bytes.count)
    }

    static func hasHighEntropy(_ bytes: [UInt8]) -> Bool {
        byteEntropy(bytes) >= 7.5
    }

    // Recognize containers from the existing header without decoding pixels.
    // Even a PNG can store raw records. Repeated short keys throughout the
    // payload make it risky to apply another file's filter to the whole stream.
    var hasCompressedImagePayload: Bool {
        let payload = windows.dropFirst()
        guard windows.count == 3,
              payload.allSatisfy(Self.hasHighEntropy),
              let source = CGImageSourceCreateWithData(Data(windows[0]) as CFData, nil),
              CGImageSourceGetType(source) != nil else { return false }

        // Count a long match only once, even across overlapping four-byte words.
        let length = payload.reduce(0) { $0 + $1.count }
        var seen = Set<UInt32>(minimumCapacity: length)
        var runs = 0
        for bytes in payload {
            var word: UInt32 = 0
            var matched = false
            for (index, byte) in bytes.enumerated() {
                word = word << 8 | UInt32(byte)
                guard index >= 3 else { continue }
                let repeated = !seen.insert(word).inserted
                if repeated && !matched {
                    runs += 1
                    if runs > length / 128 { return false }
                }
                matched = repeated
            }
        }
        return true
    }

    // Equal bytes alone can come from padding. Look for small changes among
    // unequal bytes in every window, and avoid low-entropy multi-byte records.
    func hasSmallChanges(at distance: Int) -> Bool {
        guard windows.count == 3, CompressionMethod.deltaDistances.contains(distance) else { return false }
        return windows.allSatisfy { bytes in
            guard distance == 1 || Self.byteEntropy(bytes) >= 6 else { return false }
            var changed = 0, small = 0
            for i in distance..<bytes.count {
                let delta = bytes[i] &- bytes[i - distance]
                if delta == 0 { continue }
                changed += 1
                if delta < 8 || delta > 248 { small += 1 }
            }
            return changed > 0 && small * 8 >= changed
        }
    }

    // A four-byte context must explain more than an even/odd split in every window.
    var hasFourBytePattern: Bool {
        windows.allSatisfy { bytes in
            guard bytes.count >= 4096 else { return false }
            let length = bytes.count - bytes.count % 4
            func entropyByPosition(_ period: Int) -> Double {
                var counts = [Int](repeating: 0, count: period * 256)
                for i in 0..<length { counts[(i % period) * 256 + Int(bytes[i])] += 1 }
                // Whole groups give every position equal weight.
                return Self.entropy(counts, total: length) - log2(Double(period))
            }

            return entropyByPosition(1) >= 6 && entropyByPosition(2) - entropyByPosition(4) > 0.15
        }
    }

    // A fixed record stride concentrates the byte differences around a few values.
    // Compare only their distributions. No sample is ever encoded.
    var deltaDistance: Int? {
        let distances = CompressionMethod.deltaDistances
        let start = distances.upperBound
        var gains = [Double](repeating: 0, count: start + 1)
        var identical = [Double](repeating: 1, count: start + 1)
        for bytes in windows {
            let end = bytes.count
            guard end >= 1024 else { return nil }

            func distribution(distance: Int) -> (entropy: Double, zeros: Double) {
                var counts = [Int](repeating: 0, count: 256)
                for i in start..<end {
                    let byte = distance == 0 ? bytes[i] : bytes[i] &- bytes[i - distance]
                    counts[Int(byte)] += 1
                }
                let total = end - start
                return (Self.entropy(counts, total: total), Double(counts[0]) / Double(total))
            }

            // Every window must show a gain, including the middle and tail.
            let minimumGain = 0.35
            let original = distribution(distance: 0).entropy
            guard original >= minimumGain else { return nil }
            for distance in distances where gains[distance] >= 0 {
                let delta = distribution(distance: distance)
                let gain = original - delta.entropy
                gains[distance] = gain >= minimumGain ? gains[distance] + gain : -1
                identical[distance] = min(identical[distance], delta.zeros)
            }
        }

        // Harmonics often tie. Prefer the shortest stride with comparable evidence.
        let minimum = 0.75 * Double(windows.count)
        let threshold = max(minimum, (gains.max() ?? 0) * 0.9)
        guard let stride = distances.first(where: { gains[$0] >= threshold }) else { return nil }

        // A shorter pattern of identical fields already gives the dictionary
        // useful matches. Differencing the whole record can destroy those matches.
        for distance in 1..<stride where gains[distance] >= minimum && identical[distance] >= 1.0 / 3 {
            return nil
        }
        return losesShortMatches(at: stride) ? nil : stride
    }

    // A record can mix recurring keys with slowly changing measurements.
    // Check whether the same four-byte matches survive differencing at their positions.
    private func losesShortMatches(at distance: Int) -> Bool {
        let limit = 8 * 1024
        let length = windows.reduce(0) { $0 + min($1.count, limit) - distance - 3 }
        var original = Set<UInt32>(minimumCapacity: length)
        var filtered = Set<UInt32>(minimumCapacity: length)
        var matches = 0, retained = 0

        for bytes in windows {
            var word: UInt32 = 0, delta: UInt32 = 0
            for i in distance..<min(bytes.count, limit) {
                word = word << 8 | UInt32(bytes[i])
                delta = delta << 8 | UInt32(bytes[i] &- bytes[i - distance])
                guard i >= distance + 3 else { continue }

                let repeated = !filtered.insert(delta).inserted
                if !original.insert(word).inserted {
                    matches += 1
                    if repeated { retained += 1 }
                }
            }
        }

        // Require stronger evidence of loss when the original matches are sparse.
        // New matches elsewhere in the record can also make the filter worthwhile.
        let filteredMatches = length - filtered.count
        guard matches * 32 >= length, filteredMatches * 2 < 3 * matches else { return false }
        let originalShare = Double(matches) / Double(length)
        return Double(retained) / Double(matches) < originalShare / 6
    }
}
