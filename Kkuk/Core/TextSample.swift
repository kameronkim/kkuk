struct TextSample {
    private struct Number {
        var value = 0
        var length = 0
    }

    private var patterns = Set<UInt64>()
    private var values: [Number] = []
    private var ranges: [Range<Int>] = []
    private var digits = 0, count = 0
    private var bracketed = false
    private var sharedPrefixBytes = 0, lineCount = 0

    // Reset context at every window so unrelated fragments never form one token.
    mutating func include(_ bytes: ArraySlice<UInt8>) {
        count += bytes.count
        bracketed = bracketed || bytes.contains(UInt8(ascii: "{")) || bytes.contains(UInt8(ascii: "["))
        var token: UInt64 = 0
        let first = values.count
        var length = 0, inNumber = false, collectValue = false
        for byte in bytes {
            let digit = (48...57).contains(byte)
            if digit {
                digits += 1
                if !inNumber {
                    collectValue = values.count < 4096
                    if collectValue { values.append(Number()) }
                }
                if collectValue {
                    // Limit long identifiers before subtracting adjacent values.
                    let i = values.count - 1
                    values[i].value = (values[i].value * 10 + Int(byte - 48)) % 1_000_000_000
                    values[i].length += 1
                }
                if inNumber { continue }
            }
            inNumber = digit

            // Collapse each number into one symbol when counting recurring phrases.
            token = (token << 8) | UInt64(digit ? UInt8(ascii: "#") : byte)
            length += 1
            if length >= 8 { patterns.insert(token) }
        }

        if first < values.count { ranges.append(first..<values.count) }

        let lines = bytes.split { $0 == 10 || $0 == 13 }
        lineCount += lines.count
        for (previous, line) in zip(lines, lines.dropFirst()) where previous != line {
            for (a, b) in zip(previous, line) {
                if a != b { break }
                sharedPrefixBytes += 1
            }
        }
    }

    // Uniform records and short recurring phrases benefit from a shared dictionary.
    var hasVariedPhrases: Bool { patterns.count * 4 >= count }

    func method(inputBytes: UInt64, mixed: Bool, repeated: Bool, copiedBytes: UInt64 = 0) -> CompressionMethod {
        if repeated {
            return !mixed && digits == 0 && patterns.count <= 64 ? .ppmd6 : .lzma2
        }
        if values.count >= 32 && patterns.count <= 160 && hasRegularSteps {
            // Keep bracketed records (including JSON and JSON Lines) on the default context.
            let distinct = Set(values.map(\.value)).count
            let compact = distinct * 5 < values.count || (distinct * 2 < values.count && digits * 4 >= count)
            return !bracketed && compact ? .lzma2LC4 : .lzma2
        }
        if digits * 2 > count && patterns.count * 4 > count { return .lzma2 }
        if digits * 10 < count && lineCount >= 32 && lineCount * 18 >= count && sharedPrefixBytes * 3 > count {
            return .lzma2Text
        }
        // 7-Zip scales the model down for small inputs. Long contexts can
        // exhaust it before a repeated binary asset is seen again.
        if mixed { return inputBytes <= 128 * 1024 || copiedBytes > inputBytes / 3 ? .ppmd10 : .ppmd16 }
        if inputBytes > 4 * 1_048_576 && patterns.count > 1200 { return .ppmd10Large }
        if inputBytes < 32768 || patterns.count < 64 || (digits == 0 && patterns.count < 1000) {
            return .ppmd6
        }
        return patterns.count * 2 < count && digits * 10 < count ? .ppmd16 : .ppmd10
    }

    // Look for a constant step across records, without comparing unrelated windows.
    // A trend can dominate by number of changing fields or by their combined length.
    private var hasRegularSteps: Bool {
        for lag in 1...24 {
            var fields = 0, regular = 0, bytes = 0, regularBytes = 0
            for range in ranges where range.count >= 4 * lag {
                for i in (range.lowerBound + 2 * lag)..<range.upperBound {
                    let step = values[i].value - values[i - lag].value
                    if step == 0 { continue }
                    fields += 1
                    bytes += values[i].length
                    if step == 1 || step == values[i - lag].value - values[i - 2 * lag].value {
                        regular += 1
                        regularBytes += values[i].length
                    }
                }
            }
            if fields >= 8 && (regular * 3 >= fields * 2 || regularBytes * 3 >= bytes * 2) { return true }
        }
        return false
    }
}
