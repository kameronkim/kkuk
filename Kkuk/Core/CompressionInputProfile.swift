import Foundation
import Darwin

struct CompressionInputProfile {
    let method: CompressionMethod
    var binaryGroup: CompressionPlan.BinaryGroup?
    var sharedDistance: UInt64?
    var fitsSmallerDictionary = false

    // Initial vote uses at most 16 regular files and 192 KiB of windows, plus small period probes.
    private static let slots = 16
    private static let minimumGroupBytes: UInt64 = 16 * 1024
    private static let groupingBudget: UInt64 = 8 * 1_048_576

    private struct Selection {
        let entry: InputEntry
        let weight: Int
    }

    static func analyze(_ snapshot: InputSnapshot, in parent: PinnedDestinationDirectory,
                        checkCancellation: () throws -> Void) throws -> Self {
        let (files, payloadBytes) = try representatives(snapshot, checkCancellation: checkCancellation)
        var blocks = CompressionRedundancy()
        var mix = FileMix()
        var binarySelections: [(file: Selection, sample: ByteSample)] = []
        var largestText: CompressionRedundancy.SampledFile?
        var allFonts = payloadBytes >= 1_048_576
        var fourBytePattern = false

        for file in files {
            try checkCancellation()
            guard let sample = read(file, in: parent) else { return Self(method: .lzma2) }

            allFonts = allFonts && sample.hasFontDirectory
            if sample.isText {
                if file.entry.size > (largestText?.entry.size ?? 0) { largestText = (file.entry, sample) }
                mix.includeText(sample, file: file, repeated: blocks.include(sample, isText: true) > 0.25)
            } else {
                binarySelections.append((file, sample))
            }
        }

        // Check wider windows first so a narrower copy can match its full sample.
        var deltas: [Int: Int] = [:]
        var binarySamples: [BinarySample] = []
        for (file, sample) in binarySelections.sorted(by: { $0.file.weight > $1.file.weight }) {
            try checkCancellation()
            let repeated = blocks.include(sample, isText: false)
            let binary = BinarySample(bytes: sample, weight: file.weight, repeatedShare: repeated)
            mix.includeBinary(binary, size: file.entry.size)

            if let distance = binary.independentDistance {
                deltas[distance, default: 0] += file.weight
            } else if files.count == 1 && !binary.hasMatches && !allFonts {
                fourBytePattern = sample.hasFourBytePattern
            }

            if files.count > 1 && largestText == nil { binarySamples.append(binary) }
        }

        try checkCancellation()

        if blocks.needsSharedDictionary { return Self(method: .lzma2) }

        // Ignore copies and allow one unmatched slot. A filter always covers the whole stream.
        let required = max(slots / 2, mix.effectiveWeight - 1)
        if let delta = deltas.first(where: { $0.value >= required }) { return Self(method: .delta(delta.key)) }

        if allFonts { return Self(method: .lzma2Font) }
        if fourBytePattern { return Self(method: .lzma2FourByte) }
        let binaries: [CompressionRedundancy.SampledFile] = binarySelections.map { ($0.file.entry, $0.sample) }
        guard let largestText else {
            if let distance = try sharedDelta(in: binarySamples, checkCancellation: checkCancellation) {
                return Self(method: .delta(distance))
            }
            let fits = CompressionRedundancy.fitsSmallerDictionary(binaries, payloadBytes: payloadBytes)
            return Self(method: .lzma2, fitsSmallerDictionary: fits)
        }

        let single = Self(method: mix.textMethod(inputBytes: payloadBytes))
        guard !binaries.isEmpty, mix.canSeparateText,
              payloadBytes >= 2 * minimumGroupBytes else { return single }

        // Sparse windows may miss a long copy. Keep its dictionary matches
        // even if a text-heavy selection would otherwise choose PPMd.
        guard let repeats = CompressionRedundancy.hasRepeatedPrefix(largestText.entry, in: parent) else { return single }
        if repeats { return Self(method: .lzma2) }

        let group = try binaryGroup(in: snapshot, parent: parent, payloadBytes: payloadBytes,
                                    files: files, binaries: binaries, blocks: &blocks,
                                    checkCancellation: checkCancellation)
        if blocks.needsSharedDictionary { return Self(method: .lzma2) }
        guard let group else { return single }

        let distance = try blocks.sharedDistance(text: largestText, binaries: binaries, payloadBytes: payloadBytes,
                                                 in: parent, checkCancellation: checkCancellation)
        return Self(method: single.method, binaryGroup: group, sharedDistance: distance)
    }

    private static func binaryGroup(in snapshot: InputSnapshot, parent: PinnedDestinationDirectory,
                                    payloadBytes: UInt64, files: [Selection], binaries: [CompressionRedundancy.SampledFile],
                                    blocks: inout CompressionRedundancy, checkCancellation: () throws -> Void) throws -> CompressionPlan.BinaryGroup? {
        // Check the whole budget before opening more files. Charge at least
        // one 4 KiB window per open and at most three windows per file.
        let sampled = Set(files.map { $0.entry.path })
        var remaining = groupingBudget
        var pending: [InputEntry] = []
        for entry in snapshot.entries where !entry.isDirectory && entry.linkTarget == nil && entry.size > 0 {
            try checkCancellation()
            if sampled.contains(entry.path) { continue }
            let cost = min(max(entry.size, 4096), 3 * 4096)
            guard cost <= remaining else { return nil }
            remaining -= cost
            pending.append(entry)
        }

        var paths = binaries.map { $0.entry.path }
        var bytes = binaries.reduce(UInt64(0)) { $0 + $1.entry.size }
        for entry in pending {
            try checkCancellation()
            guard let sample = read(Selection(entry: entry, weight: 1), in: parent) else { return nil }
            let isText = sample.isText
            blocks.include(sample, isText: isText)
            if !isText {
                paths.append(entry.path)
                bytes += entry.size
            }
        }

        let textBytes = payloadBytes - bytes
        guard min(textBytes, bytes) >= minimumGroupBytes, paths.allSatisfy(ArchiveFileName.fitsList) else { return nil }
        return .init(paths: paths, bytes: bytes, textBytes: textBytes)
    }

    private struct FileMix {
        private var text = TextSample()
        private var textWeight = 0
        private var repeatedText = 0
        private var distinctTextBytes: UInt64 = 0
        private var sampledBytes: UInt64 = 0
        private var weightedBinaryBytes: UInt64 = 0
        private var copyBytes: UInt64 = 0
        private var needsDictionary = false
        private(set) var effectiveWeight = slots

        var canSeparateText: Bool {
            repeatedText == 0 && copyBytes == 0 && text.hasVariedPhrases
        }

        mutating func includeText(_ sample: ByteSample, file: Selection, repeated: Bool) {
            textWeight += file.weight
            sampledBytes += file.entry.size
            if repeated {
                repeatedText += file.weight
            } else {
                distinctTextBytes += file.entry.size
            }

            // Keep a proportional share of all text windows, up to 48 KiB in total.
            let limit = file.weight * 3072 / sample.windows.count
            for window in sample.windows { text.include(window.prefix(limit)) }
        }

        mutating func includeBinary(_ sample: BinarySample, size: UInt64) {
            sampledBytes += size
            if sample.hasMatches && size > 64 * 1024 { needsDictionary = true }
            if sample.isCopy {
                effectiveWeight -= sample.weight
                copyBytes += size
            } else if textWeight > 0 {
                // Dense samples need more distinct contexts per byte.
                let dense = sample.bytes.windows.allSatisfy(ByteSample.hasHighEntropy)
                weightedBinaryBytes += dense ? size : size / 2
            }
        }

        func textMethod(inputBytes: UInt64) -> CompressionMethod {
            guard !needsDictionary else { return .lzma2 }

            if copyBytes > 0 && !fitsTextModel(inputBytes: inputBytes) { return .lzma2 }
            if copyBytes == 0 || sampledBytes != inputBytes {
                guard textWeight * 3 >= effectiveWeight * 2 else { return .lzma2 }
            }

            return text.method(inputBytes: inputBytes, mixed: textWeight < slots,
                               repeated: repeatedText * 2 >= textWeight, copiedBytes: copyBytes)
        }

        private func fitsTextModel(inputBytes: UInt64) -> Bool {
            // The dictionary can reuse both the original assets and recurring text.
            // With full coverage, byte totals stay stable when names move across slots.
            let dictionaryBytes = sampledBytes - copyBytes - distinctTextBytes
            guard dictionaryBytes <= inputBytes / 6,
                  sampledBytes != inputBytes || distinctTextBytes >= dictionaryBytes else { return false }

            // Estimate the 7-Zip model at 16 times the rounded input, up to 64 MiB.
            // Allow 128 model bytes per dense byte and reserve space for preceding text.
            let capped = min(inputBytes, 4 * 1_048_576)
            let rounded = UInt64(1) << (UInt64.bitWidth - (capped - 1).leadingZeroBitCount)
            let capacity = (16 * rounded) / 128
            let textReserve = min(capacity / 2, distinctTextBytes / 6)
            return weightedBinaryBytes <= capacity - textReserve
        }
    }

    private struct BinarySample {
        let bytes: ByteSample
        let weight: Int
        let hasMatches: Bool
        let isCopy: Bool
        let independentDistance: Int?

        init(bytes: ByteSample, weight: Int, repeatedShare: Double) {
            self.bytes = bytes
            self.weight = weight
            hasMatches = repeatedShare > 0.25
            isCopy = repeatedShare > 0.75
            independentDistance = hasMatches ? nil : bytes.deltaDistance
        }
    }

    // A recording with several backups may get too few independent votes.
    // Count copies only when all sampled records agree, allowing image previews.
    private static func sharedDelta(in files: [BinarySample], checkCancellation: () throws -> Void) throws -> Int? {
        guard files.contains(where: { !$0.isCopy }) else { return nil }
        var sharedDistance: Int?
        var weight = 0
        var hasSource = false
        var images: [ByteSample] = []

        for file in files {
            try checkCancellation()
            // The ordinary vote already checked the non-repeating samples.
            let distance = file.hasMatches ? file.bytes.deltaDistance : file.independentDistance
            guard let distance else {
                images.append(file.bytes)
                continue
            }
            guard sharedDistance == nil || sharedDistance == distance,
                  file.bytes.hasSmallChanges(at: distance) else { return nil }

            sharedDistance = distance
            weight += file.weight
            if !file.isCopy { hasSource = true }
        }

        guard hasSource, weight >= slots / 2 else { return nil }
        for image in images {
            try checkCancellation()
            guard image.hasCompressedImagePayload else { return nil }
        }
        return sharedDistance
    }

    // Sample one position per equal byte range. A large file can cover several
    // positions but contributes only one sample to the initial vote. Use the same regular-file total for
    // sampling and coverage checks, since snapshot.totalBytes includes symlinks.
    private static func representatives(_ snapshot: InputSnapshot,
                                        checkCancellation: () throws -> Void) throws -> ([Selection], UInt64) {
        var total: UInt64 = 0
        for entry in snapshot.entries where entry.linkTarget == nil && !entry.isDirectory {
            try checkCancellation()
            total += entry.size
        }
        guard total > 0 else { return ([], 0) }

        // Always taking the midpoint can miss every other file in a folder of
        // equal-sized pairs. Alternate halves and use each relative position once.
        let denominator = UInt64(2 * slots * slots)
        let positions = (0..<slots).map { index in
            let within = index / 2 + (index.isMultiple(of: 2) ? slots / 2 : 0)
            let numerator = UInt64(2 * (index * slots + within) + 1)
            return total / denominator * numerator + total % denominator * numerator / denominator
        }
        var offset: UInt64 = 0
        var next = 0
        var result: [Selection] = []
        for entry in snapshot.entries where entry.linkTarget == nil && !entry.isDirectory && entry.size > 0 {
            try checkCancellation()
            let first = next
            offset += entry.size
            while next < slots && positions[next] < offset { next += 1 }
            if first < next { result.append(Selection(entry: entry, weight: next - first)) }
            if next == slots { break }
        }
        return (result, total)
    }

    private static func read(_ file: Selection, in parent: PinnedDestinationDirectory) -> ByteSample? {
        guard let fd = file.entry.openSample(in: parent) else { return nil }
        defer { close(fd) }
        let size = Int(file.entry.size)
        let width = min(size / 3, min(file.weight, 4) * 4096)
        let offsets = width < 4096 ? [0] : [0, (size - width) / 2, size - width]
        let length = offsets.count == 1 ? size : width
        var windows: [[UInt8]] = []
        for offset in offsets {
            var bytes = [UInt8](repeating: 0, count: length)
            guard pread(fd, &bytes, length, off_t(offset)) == length else { return nil }
            windows.append(bytes)
        }

        var repeats = false
        if file.weight > slots / 2, offsets.count > 1 {
            guard let periodic = CompressionRedundancy.hasPeriod(fd, size: size, windows: windows) else { return nil }
            repeats = periodic
        }
        return ByteSample(windows: windows, repeats: repeats)
    }
}

extension InputEntry {
    func openSample(in parent: PinnedDestinationDirectory) -> Int32? {
        let fd = openat(parent.descriptor, path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == deviceID, info.st_ino == fileID, info.st_size == size,
              info.st_ctimespec.tv_sec == changedSeconds,
              info.st_ctimespec.tv_nsec == changedNanoseconds else {
            close(fd)
            return nil
        }
        return fd
    }
}
