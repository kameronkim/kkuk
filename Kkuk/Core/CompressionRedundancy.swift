import Foundation
import Darwin

// Samples can influence the encoding plan, never the set of archived files.
struct CompressionRedundancy {
    typealias SampledFile = (entry: InputEntry, sample: ByteSample)

    private var text = Set<UInt64>()
    private var binary = Set<UInt64>()

    private var sharedCount = 0
    private var hasSharedBlocks: Bool { sharedCount >= 128 }

    // A shared header or a few matching records in a large folder are
    // insufficient. Require substantial overlap in the smaller sample.
    var needsSharedDictionary: Bool {
        hasSharedBlocks && sharedCount * 4 > min(text.count, binary.count)
    }

    @discardableResult
    mutating func include(_ sample: ByteSample, isText: Bool) -> Double {
        var count = 0, repeated = 0
        sample.forEachFingerprint { key in
            count += 1
            let inserted = isText ? text.insert(key).inserted : binary.insert(key).inserted
            if !inserted { repeated += 1 }
            if inserted && (isText ? binary.contains(key) : text.contains(key)) {
                sharedCount += 1
            }
        }
        return sample.repeats ? 1 : Double(repeated) / Double(max(1, count))
    }

    // Only a fully sampled set of equal-size files provides a known spacing.
    // Outside the smaller window, internal repetitions may still need a larger one.
    static func fitsSmallerDictionary(_ files: [SampledFile], payloadBytes: UInt64) -> Bool {
        guard payloadBytes > 1024 * 1_048_576, files.count > 1, let first = files.first,
              first.entry.size <= 256 * 1_048_576,
              files.allSatisfy({ $0.entry.size == first.entry.size && $0.sample.windows.count == 3 }),
              first.entry.size * UInt64(files.count) == payloadBytes else { return false }

        let prefix = Array(first.sample.windows[0].prefix(4096))
        guard ByteSample.hasHighEntropy(prefix) else { return false }

        // Sampling weights differ. Compare the same bytes around each midpoint.
        func center(_ sample: ByteSample) -> ArraySlice<UInt8> {
            let window = sample.windows[1]
            let start = (window.count - 4096) / 2
            return window[start..<(start + 4096)]
        }

        let middle = center(first.sample)
        guard files.dropFirst().allSatisfy({
            $0.sample.windows[0].starts(with: prefix) && center($0.sample) == middle
        }) else { return false }
        return true
    }

    func sharedDistance(text: SampledFile, binaries: [SampledFile], payloadBytes: UInt64,
                        in parent: PinnedDestinationDirectory, checkCancellation: () throws -> Void) throws -> UInt64? {
        guard hasSharedBlocks, text.sample.windows.count == 3 else { return nil }
        var distance: UInt64?
        for binary in binaries where binary.entry.size >= text.entry.size {
            try checkCancellation()
            guard let start = Self.copyStart(text: text, binary: binary, in: parent) else { continue }
            // Allow every other file between the container and the document.
            let span = payloadBytes - start - text.entry.size
            distance = min(distance ?? span, span)
        }
        return distance
    }

    // A copy may intersect only one of the container's three windows.
    // Infer its start from that match, then check the other two positions.
    private static func copyStart(text: SampledFile, binary: SampledFile,
                                  in parent: PinnedDestinationDirectory) -> UInt64? {
        let width = 4096
        let length = Int(text.entry.size)
        let size = Int(binary.entry.size)
        let center = text.sample.windows[1]
        let skip = (center.count - width) / 2
        // Use the actual window origin. Rounding twice can shift the sample by one byte.
        let middle = (length - center.count) / 2 + skip
        let offsets = [0, middle, length - width]
        let samples = [
            Data(text.sample.windows[0].prefix(width)),
            Data(center[skip..<(skip + width)]),
            Data(text.sample.windows[2].suffix(width))
        ]
        let windowSize = binary.sample.windows[0].count
        let positions = [0, (size - windowSize) / 2, size - windowSize]
        var descriptor: Int32?
        defer { if let descriptor { close(descriptor) } }
        var bytes = [UInt8](repeating: 0, count: width)

        // Later copies need less dictionary space when the container precedes the document.
        for index in positions.indices.reversed() {
            let window = Data(binary.sample.windows[index])
            let fromEnd = index == 2
            var range = window.startIndex..<window.endIndex

            // Keep the first four matches, then check the opposite edge of the remaining range.
            for attempt in 1...5 {
                guard range.count >= width else { break }
                let backwards = attempt == 5 ? !fromEnd : fromEnd
                guard let match = window.range(of: samples[index], options: backwards ? .backwards : [],
                                               in: range) else { break }
                range = backwards
                    ? range.lowerBound..<(match.upperBound - 1)
                    : (match.lowerBound + 1)..<range.upperBound

                let start = positions[index] + match.lowerBound - offsets[index]
                guard start >= 0, start <= size - length else { continue }
                if descriptor == nil { descriptor = binary.entry.openSample(in: parent) }
                guard let fd = descriptor else { return nil }

                let aligned = offsets.indices.allSatisfy { i in
                    if i == index { return true }
                    return pread(fd, &bytes, width, off_t(start + offsets[i])) == width && samples[i].elementsEqual(bytes)
                }
                if aligned { return UInt64(start) }
            }
        }
        return nil
    }

    static func hasRepeatedPrefix(_ entry: InputEntry, in parent: PinnedDestinationDirectory) -> Bool? {
        guard entry.size > 64 * 1024 else { return false }
        guard let fd = entry.openSample(in: parent) else { return nil }
        defer { close(fd) }
        let length = min(Int(entry.size), 128 * 1024)
        var bytes = [UInt8](repeating: 0, count: length)
        guard pread(fd, &bytes, length, 0) == length else { return nil }
        // A repeated heading alone is not evidence of a long duplicated section.
        let prefix = Data(bytes.prefix(4096))
        return Data(bytes.dropFirst(prefix.count)).range(of: prefix) != nil
    }

    // The middle window can miss an odd number of exact copies.
    static func hasPeriod(_ fd: Int32, size: Int, windows: [[UInt8]]) -> Bool? {
        var anchor = [UInt8](repeating: 0, count: 256)
        for count in (2...16).reversed() where size % count == 0 {
            let period = size / count
            guard pread(fd, &anchor, 256, off_t(period)) == 256 else { return nil }
            if !windows[0].starts(with: anchor) { continue }
            guard pread(fd, &anchor, 256, off_t(period - 256)) == 256 else { return nil }
            if windows[2].suffix(256).elementsEqual(anchor) { return true }
        }
        return false
    }
}
