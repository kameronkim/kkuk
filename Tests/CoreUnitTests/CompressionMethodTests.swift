import Foundation
import XCTest
@testable import KkukCore

final class CompressionMethodTests: XCTestCase {
    private let fm = FileManager.default
    private var folder: URL!

    override func setUpWithError() throws {
        folder = fm.temporaryDirectory.appendingPathComponent("kkuk-profile-\(UUID())")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if let folder { try fm.removeItem(at: folder) }
    }

    private func method(_ input: URL, snapshot: InputSnapshot? = nil) throws -> CompressionMethod {
        let snapshot = try snapshot ?? InputScanner.scan(input)
        let parent = try PinnedDestinationDirectory(input.deletingLastPathComponent())
        return try CompressionInputProfile.analyze(snapshot, in: parent, checkCancellation: {}).method
    }

    private struct SampleBytes {
        var state: UInt32

        mutating func data(_ count: Int, mask: UInt8 = 255, offset: UInt8 = 0) -> Data {
            Data((0..<count).map { _ in
                state = state &* 1_664_525 &+ 1_013_904_223
                return (UInt8(state >> 24) & mask) + offset
            })
        }
    }

    private func folderPlan(budgetMiB: UInt64) throws -> CompressionPlan {
        let snapshot = try InputScanner.scan(folder)
        let parent = try PinnedDestinationDirectory(folder.deletingLastPathComponent())
        let profile = try CompressionInputProfile.analyze(snapshot, in: parent, checkCancellation: {})
        let budget = budgetMiB * 1_048_576
        let preset = CompressionPreset.select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: budget)
        return CompressionPlan.select(profile: profile, preset: preset, inputBytes: snapshot.totalBytes,
                                      budget: budget, canStage: { _ in true })
    }

    private func koreanText() -> Data {
        let words = ["문서", "파일", "그림", "여름", "오늘", "내일", "단어", "확인", "선택", "장소", "시간", "제목"]
        var state: UInt32 = 91
        var text = ""
        for _ in 0..<12000 {
            state = state &* 1_664_525 &+ 1_013_904_223
            text += words[Int(state >> 16) % words.count] + " "
        }
        return Data(text.utf8)
    }

    func testSameExtensionWithCountersOrTextUsesDifferentModels() throws {
        let input = folder.appendingPathComponent("table.csv")
        let rows = (0..<4000).map { "\($0),item\($0 % 237),123\n" }.joined()
        try Data(rows.utf8).write(to: input)
        XCTAssertEqual(try method(input), .lzma2LC4)
        let sentences = ["새로 만든 항목을 보관합니다", "주문 내역을 확인합니다", "변경한 설정을 저장합니다"]
        let words = (0..<3000).map { "\($0),\(sentences[$0 % sentences.count]),\($0 % 47)\n" }.joined()
        try Data(words.utf8).write(to: input)
        XCTAssertNil(try method(input).order)

        try koreanText().write(to: input)
        XCTAssertNotNil(try method(input).order)
    }

    func testSamplesPreserveUTF8AndCheckTheMiddleAndTailOfNamedText() throws {
        let input = folder.appendingPathComponent("notes.txt")
        var bytes = Data((0..<5000).map { "문서 \($0)번째 문단에 기록한 메모 \($0 * 913).\n" }.joined().utf8)
        try bytes.write(to: input)
        XCTAssertNil(try method(input).order)

        bytes = koreanText()
        try bytes.write(to: input)
        XCTAssertNotNil(try method(input).order)
        for index in [bytes.count / 2, bytes.count - 1] {
            let original = bytes[index]
            bytes[index] = 0
            try bytes.write(to: input)
            XCTAssertEqual(try method(input), .lzma2)
            bytes[index] = original
        }
    }

    func testSingleTextAndThreeDistantCopiesUseDifferentMethods() throws {
        let file = folder.appendingPathComponent("notes.txt")
        let block = koreanText()
        try block.write(to: file)
        XCTAssertNotNil(try method(file).order)

        // At three copies the middle window starts in the middle of the original.
        try (block + block + block).write(to: file)
        XCTAssertEqual(try method(file), .lzma2)

        try Data().write(to: folder.appendingPathComponent("empty"))
        try fm.createSymbolicLink(at: folder.appendingPathComponent("shortcut"), withDestinationURL: file)
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testLargeJSONLSeparatesCountersFromMeasurementsWithoutLC4() {
        var state: UInt32 = 42
        func choose(_ values: (Int) -> Int) -> CompressionMethod {
            let records = (0..<900).map { i in
                let samples = (0..<6).map { String(values(i + $0)) }.joined(separator: ",")
                return "{\"id\":\(i),\"samples\":[\(samples)]}\n"
            }.joined()
            var sample = TextSample()
            sample.include(Array(records.utf8)[...])
            return sample.method(inputBytes: 66 * 1_048_576, mixed: false, repeated: false)
        }
        XCTAssertEqual(choose { $0 }, .lzma2)
        let noisy = choose { _ in
            state = state &* 1_664_525 &+ 1_013_904_223
            return Int(state >> 24)
        }
        XCTAssertNotNil(noisy.order)
    }

    func testBinaryStrideRequiresAgreementAcrossTheSelection() throws {
        let raw = folder.appendingPathComponent("source.txt")
        var records = Data()
        for i in 0..<16_384 {
            var value = UInt32(i).littleEndian
            withUnsafeBytes(of: &value) { records.append(contentsOf: $0) }
        }
        try records.write(to: raw)
        XCTAssertEqual(try method(raw), .delta(4))

        try Data([0]).write(to: folder.appendingPathComponent("flag"))
        XCTAssertEqual(try method(folder), .delta(4))
        try koreanText().write(to: folder.appendingPathComponent("payload.zip"))
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testDeltaPreservesRepeatedRecordKeysWithAndWithoutCopies() throws {
        var state: UInt32 = 481
        func next() -> UInt32 {
            state = state &* 1_664_525 &+ 1_013_904_223
            return state
        }

        let keys = (0..<512).map { _ in (0..<16).map { _ in UInt8(next() >> 24) } }
        var channels = [UInt8](repeating: 0, count: 12)
        var records = Data()
        for _ in 0..<4096 {
            records.append(contentsOf: keys[Int(next() >> 23)])
            for i in channels.indices { channels[i] &+= UInt8(next() >> 28) &- 8 }
            records.append(contentsOf: channels)
        }

        let source = folder.appendingPathComponent("source")
        try records.write(to: source)
        XCTAssertEqual(try method(source), .lzma2)

        try records.write(to: folder.appendingPathComponent("copy"))
        try records.write(to: folder.appendingPathComponent("backup"))
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testSharedDeltaRequiresConsistentBinarySamples() throws {
        // Each of the three copies is too small to supply half the votes alone.
        func capture(stride: Int) -> Data {
            var state: UInt32 = 91
            var channels = [UInt8](repeating: 0, count: stride)
            return Data((0..<(96 * 1024)).map { index -> UInt8 in
                state = state &* 1_664_525 &+ 1_013_904_223
                let lane = index % stride
                channels[lane] &+= UInt8(state >> 28) &- 8
                return channels[lane]
            })
        }

        let samples = capture(stride: 8)
        let third = folder.appendingPathComponent("preview.png")
        try samples.write(to: folder.appendingPathComponent("source"))
        try samples.write(to: folder.appendingPathComponent("copy.bak"))
        try samples.write(to: third)
        XCTAssertEqual(try method(folder), .delta(8))

        try capture(stride: 4).write(to: third)
        XCTAssertEqual(try method(folder), .lzma2)

        // A uniform distribution and a misleading name are not evidence of a compressed image.
        var bytes = SampleBytes(state: 42)
        try bytes.data(samples.count).write(to: third)
        XCTAssertEqual(try method(folder), .lzma2)

        try koreanText().write(to: third)
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testFourBytePatternMustHoldAcrossTheWholeSample() throws {
        let file = folder.appendingPathComponent("vectors")
        var state: UInt32 = 314
        let values = (0..<12_288).map { _ -> UInt32 in
            state = state &* 1_664_525 &+ 1_013_904_223
            return (Float(state) / Float(1 << 31) - 1).bitPattern.littleEndian
        }
        let data = values.withUnsafeBytes { Data($0) }
        try data.write(to: file)
        XCTAssertEqual(try method(file), .lzma2FourByte)
        XCTAssertFalse(ByteSample(windows: [Array(data.prefix(4095))], repeats: false).hasFourBytePattern)

        // Break only the middle window with an even/odd pattern.
        var mixed = data
        for i in stride(from: 16_384, to: 32_768, by: 2) {
            state = state &* 1_664_525 &+ 1_013_904_223
            mixed[i] = UInt8(state >> 24)
            mixed[i + 1] = UInt8(state >> 27)
        }
        try mixed.write(to: file)
        XCTAssertEqual(try method(file), .lzma2)

        try (data + data).write(to: file)
        XCTAssertEqual(try method(file), .lzma2)
    }

    func testFontPresetRequiresLargeInputAndOnlyFontDirectories() throws {
        let single = folder.appendingPathComponent("asset.bin")
        let collection = folder.appendingPathComponent("second.ttc")
        let record = [UInt8]("head".utf8) + [UInt8](repeating: 0, count: 12)
        let directory: [UInt8] = [0, 1, 0, 0, 0, 1, 0, 16, 0, 0, 0, 0] + record
        var bytes = Data(count: 512 * 1024)
        bytes.replaceSubrange(0..<directory.count, with: directory)
        try bytes.write(to: single)
        XCTAssertEqual(try method(single), .lzma2)

        let ttc = Array("ttcf".utf8) + [0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 16]
        let face = Array("OTTO".utf8) + directory.dropFirst(4)
        bytes.replaceSubrange(0..<(ttc.count + face.count), with: ttc + face)
        try bytes.write(to: collection)
        XCTAssertEqual(try method(folder), .lzma2Font)

        // The string "head" in a table's payload is not a directory entry.
        bytes.replaceSubrange(28..<32, with: "name".utf8)
        bytes.replaceSubrange(64..<68, with: "head".utf8)
        try bytes.write(to: collection)
        XCTAssertEqual(try method(folder), .lzma2)

        bytes.replaceSubrange(12..<16, with: [255, 255, 255, 255])
        try bytes.write(to: collection)
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testFolderUsesContentBeyondTheFourLargestFiles() throws {
        let text = koreanText()
        for i in 0..<4 {
            let start = i * 17_920
            try text[start..<(start + 17_920)].write(to: folder.appendingPathComponent("part\(i).txt"))
        }
        XCTAssertNotNil(try method(folder).order)

        var bytes = SampleBytes(state: 781)
        for i in 0..<12 {
            let data = bytes.data(16_000)
            try data.write(to: folder.appendingPathComponent("asset\(i).bin"))
        }
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testEqualSizedPairsDoNotHideEveryOtherFile() throws {
        // With 32 files, the midpoint of every range lands on a counter file.
        let size = 4096
        for index in 0..<16 {
            let counters = (0..<size).map { UInt32(index * size + $0).littleEndian }
            let bytes = counters.withUnsafeBytes { Data($0) }
            try bytes.write(to: folder.appendingPathComponent("\(index)-b.bin"))
        }
        XCTAssertEqual(try method(folder), .delta(4))

        let other = Data(repeating: UInt8(ascii: "A"), count: size * 4)
        for index in 0..<16 {
            try other.write(to: folder.appendingPathComponent("\(index)-a.bin"))
        }
        XCTAssertEqual(try method(folder), .lzma2)
    }

    func testMovingTextBeforeOrAfterRepeatedAssetsKeepsTheSameMethod() throws {
        let text = folder.appendingPathComponent("A")
        try koreanText().prefix(24 * 1024).write(to: text)

        var bytes = SampleBytes(state: 42)
        let asset = bytes.data(12 * 1024)
        for i in 0..<5 { try asset.write(to: folder.appendingPathComponent("asset\(i)")) }

        XCTAssertEqual(try method(folder), .ppmd10)
        try fm.moveItem(at: text, to: folder.appendingPathComponent("z"))
        XCTAssertEqual(try method(folder), .ppmd10)
        try fm.createSymbolicLink(atPath: folder.appendingPathComponent("link").path, withDestinationPath: "asset0")
        XCTAssertEqual(try method(folder), .ppmd10)
    }

    func testRenamingSameContentDoesNotChangeSelection() throws {
        let text = koreanText()
        let expected = folder.appendingPathComponent("notes.txt")
        try text.write(to: expected)
        let reference = try method(expected)
        XCTAssertNotNil(reference.order)
        for name in ["photo.jpg", "source.zip", "data.bin", "page.svg", "notes"] {
            let input = folder.appendingPathComponent(name)
            try text.write(to: input)
            XCTAssertEqual(try method(input), reference)
        }
    }

    func testSortedAndUnsortedWordListsUseDifferentMethods() {
        let parts = ["apricot", "baseball", "camera", "daisy", "earthquake", "farmer", "guitar", "honey"]
        let words = parts.flatMap { a in parts.map { b in a + b } }
        let interleaved = (0..<words.count).map { words[($0 * 17) % words.count] }
        func choose(_ list: [String]) -> CompressionMethod {
            let bytes = Array(list.joined(separator: "\n").utf8)
            var sample = TextSample()
            sample.include(bytes[...])
            return sample.method(inputBytes: UInt64(bytes.count), mixed: false, repeated: false)
        }
        XCTAssertEqual(choose(words), .lzma2Text)
        XCTAssertNotNil(choose(interleaved).order)
    }

    func testProfileIgnoresEmptyEntriesAndLinksAndRejectsChangedSamples() throws {
        let input = folder.appendingPathComponent("README")
        let text = Data("This document contains several words and a short introduction.\n".utf8)
        try text.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let link = folder.appendingPathComponent("link.txt")
        try fm.createSymbolicLink(at: link, withDestinationURL: input)
        try Data().write(to: folder.appendingPathComponent("empty.bin"))
        XCTAssertEqual(try method(folder), try method(input))

        let other = folder.appendingPathComponent("another")
        try text.write(to: other)
        try fm.removeItem(at: input)
        try fm.createSymbolicLink(at: input, withDestinationURL: other)
        XCTAssertEqual(try method(input, snapshot: snapshot), .lzma2)
        try fm.removeItem(at: input)
        try fm.moveItem(at: other, to: input)
        XCTAssertEqual(try method(input, snapshot: snapshot), .lzma2)
    }

    func testCancellationStopsProfiling() throws {
        let input = folder.appendingPathComponent("report")
        try Data("contents".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        let parent = try PinnedDestinationDirectory(folder)
        XCTAssertThrowsError(try CompressionInputProfile.analyze(snapshot, in: parent) { throw KkukError.cancelled }) {
            guard case KkukError.cancelled = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }

    func testOnlyLongDocumentCopiesDisableGrouping() throws {
        var bytes = SampleBytes(state: 42)
        let document = bytes.data(80 * 1024, mask: 7, offset: 65)
        try bytes.data(32 * 1024).write(to: folder.appendingPathComponent("asset"))
        let text = folder.appendingPathComponent("text")
        try (document + document.prefix(256)).write(to: text)
        XCTAssertNotNil(try folderPlan(budgetMiB: 896).binaryGroup)

        try (document + document.prefix(30 * 1024)).write(to: text)
        let plan = try folderPlan(budgetMiB: 896)
        XCTAssertNil(plan.binaryGroup)
        XCTAssertEqual(plan.method, .lzma2)
    }

    func testEmbeddedCopyRequiresAlignedWindowsAndEnoughDictionarySpace() throws {
        let mib: UInt64 = 1_048_576
        let size = 64 * mib
        let trailer: UInt64 = 136
        let document = folder.appendingPathComponent("document")
        let container = folder.appendingPathComponent("container")

        // Sparse files exercise GiB offsets without writing or encoding a GiB.
        try Data().write(to: document)
        try Data().write(to: container)
        let source = try FileHandle(forWritingTo: document)
        let target = try FileHandle(forWritingTo: container)
        defer { try? source.close(); try? target.close() }
        try target.truncate(atOffset: 1024 * mib)
        let start = 1024 * mib - size - trailer
        var state: UInt32 = 91
        for offset in [0, 512 * mib - 8192, 1024 * mib - 16384] {
            let window = Data((0..<16384).map { _ -> UInt8 in
                state = state &* 1_664_525 &+ 1_013_904_223
                return UInt8(state >> 24)
            })
            try target.seek(toOffset: offset)
            try target.write(contentsOf: window)
        }
        for offset in [0, (size - 4096) / 2, size - 4096] {
            let window = Data((0..<4096).map { _ -> UInt8 in
                state = state &* 1_664_525 &+ 1_013_904_223
                return 65 + UInt8(state >> 28)
            })
            try source.seek(toOffset: offset)
            try source.write(contentsOf: window)
            try target.seek(toOffset: start + offset)
            try target.write(contentsOf: window)
        }

        XCTAssertNotNil(try folderPlan(budgetMiB: 896).binaryGroup)
        let shared = try folderPlan(budgetMiB: 1664)
        XCTAssertNil(shared.binaryGroup)
        XCTAssertEqual(shared.method, .lzma2)
        XCTAssertEqual(shared.dictionaryMiB, 128)

        // Matching headers and trailers alone do not establish a copy.
        try target.seek(toOffset: start + (size - 4096) / 2)
        try target.write(contentsOf: Data([0]))
        XCTAssertNotNil(try folderPlan(budgetMiB: 1664).binaryGroup)
    }

    func testLaterEmbeddedCopyFitsWhenTheFirstIsOutOfRange() throws {
        let mib = 1_048_576
        let length = 32 * mib
        let size = 148 * mib
        let document = folder.appendingPathComponent("notes.txt")
        let container = folder.appendingPathComponent("store.bin")
        var bytes = SampleBytes(state: 501)

        // Populate only the sampled regions of the sparse files.
        try Data().write(to: document)
        try Data().write(to: container)
        let source = try FileHandle(forWritingTo: document)
        let target = try FileHandle(forWritingTo: container)
        defer { try? source.close(); try? target.close() }
        try target.truncate(atOffset: UInt64(size))
        for offset in [0, (size - 16384) / 2, size - 16384] {
            try target.seek(toOffset: UInt64(offset))
            try target.write(contentsOf: bytes.data(16384))
        }

        let first = 12_001
        let last = size - length - first
        for offset in [0, (length - 16384) / 2, length - 16384] {
            let block = bytes.data(16384, mask: 15, offset: 65)
            try source.seek(toOffset: UInt64(offset))
            try source.write(contentsOf: block)
            for start in [first, last] {
                try target.seek(toOffset: UInt64(start + offset))
                try target.write(contentsOf: block)
            }
        }

        let plan = try folderPlan(budgetMiB: 1664)
        XCTAssertNil(plan.binaryGroup)
        XCTAssertEqual(plan.method, .lzma2)

        // With only the distant copy intact, keep the two groups.
        try target.seek(toOffset: UInt64(last + length / 2))
        try target.write(contentsOf: Data([0]))
        XCTAssertNotNil(try folderPlan(budgetMiB: 1664).binaryGroup)
    }

    func testEmbeddedCopyUsesTheSampledMidpointForOddWindowWidths() throws {
        var bytes = SampleBytes(state: 501)
        let document = bytes.data(50_000, mask: 15, offset: 65)
        let container = bytes.data(105_000)
        let start = 11_007

        // The middle window is 8,193 bytes wide for both even and odd document lengths.
        for length in 24_578...24_582 {
            let text = document.prefix(length)
            var payload = container
            payload.replaceSubrange(start..<(start + length), with: text)
            try text.write(to: folder.appendingPathComponent("notes.txt"))
            try payload.write(to: folder.appendingPathComponent("store.bin"))

            let plan = try folderPlan(budgetMiB: 896)
            XCTAssertNil(plan.binaryGroup, "length \(length)")
            XCTAssertEqual(plan.method, .lzma2)
        }
    }

    func testEmbeddedCopySkipsUnalignedMatchesInTheSameWindow() throws {
        var bytes = SampleBytes(state: 501)
        let document = bytes.data(24_580, mask: 15, offset: 65)
        let container = bytes.data(105_000)
        let file = folder.appendingPathComponent("store.bin")

        // A repeated header can make the fourth match valid. Five decoys require the opposite edge.
        for (period, count, repeatsHeader) in [(3_000, 1, false), (3_000, 3, true), (3_000, 4, false), (2_400, 5, false)] {
            let block = document.prefix(period)
            let start = repeatsHeader ? 9_000 : 12_000
            let headerSize = 4096 + (repeatsHeader ? period : 0)
            var text = document
            for i in period..<headerSize { text[i] = block[i % period] }

            var payload = container
            for i in (start - count * period)..<start { payload[i] = block[i % period] }
            payload.replaceSubrange(start..<(start + text.count), with: text)

            for reversed in [false, true] {
                try (reversed ? Data(text.reversed()) : text).write(to: folder.appendingPathComponent("notes.txt"))
                var data = reversed ? Data(payload.reversed()) : payload
                try data.write(to: file)
                XCTAssertNil(try folderPlan(budgetMiB: 896).binaryGroup, "count \(count), reversed \(reversed)")

                let middle = start + text.count / 2
                data[reversed ? data.count - 1 - middle : middle] ^= 1
                try data.write(to: file)
                XCTAssertNotNil(try folderPlan(budgetMiB: 896).binaryGroup)
            }
        }
    }

    func testEmbeddedCopyAtEachSamplePositionUsesOneDictionary() throws {
        let length = 64 * 1024
        let size = 16 * length
        var bytes = SampleBytes(state: 501)
        let document = bytes.data(length, mask: 15, offset: 65)
        try document.write(to: folder.appendingPathComponent("notes.txt"))
        let container = folder.appendingPathComponent("store.bin")
        let data = bytes.data(size)
        for start in [39, (size - length) / 2 + 7, size - length - 137] {
            var payload = data
            payload.replaceSubrange(start..<(start + length), with: document)
            try payload.write(to: container)
            let plan = try folderPlan(budgetMiB: 896)
            XCTAssertNil(plan.binaryGroup, "offset \(start)")
            XCTAssertEqual(plan.method, .lzma2)
        }
    }

    func testDictionaryReductionRequiresReachableRepeatedFiles() throws {
        let mib: UInt64 = 1_048_576
        var bytes = SampleBytes(state: 91)
        let block = bytes.data(4096)
        // Five files keep the total above 1 GiB at both sides of the 256 MiB boundary.
        for size in [256 * mib, 256 * mib + 1, 640 * mib + 1] {
            for index in 0..<5 {
                let file = folder.appendingPathComponent("snapshot-\(index)")
                try block.write(to: file)
                let handle = try FileHandle(forWritingTo: file)
                defer { try? handle.close() }
                try handle.truncate(atOffset: size)
                if size > 512 * mib {
                    // Two copies plus one trailing byte defeat exact period detection.
                    try handle.seek(toOffset: 320 * mib)
                    try handle.write(contentsOf: block)
                }
            }
            let expected = size <= 256 * mib ? 256 : 512
            XCTAssertEqual(try folderPlan(budgetMiB: 6272).dictionaryMiB, expected)
        }
        XCTAssertEqual(try folderPlan(budgetMiB: 3200).dictionaryMiB, 256)
    }

    func testGroupingBudgetIncludesTheCostOfOpeningSmallFiles() throws {
        var bytes = SampleBytes(state: 42)
        try bytes.data(65536, mask: 7, offset: 65).write(to: folder.appendingPathComponent("a"))
        try bytes.data(65536).write(to: folder.appendingPathComponent("z"))
        // One byte per file still consumes 4 KiB of the 8 MiB grouping budget.
        for index in 0..<2048 {
            try Data([65]).write(to: folder.appendingPathComponent("note-\(index)"))
        }
        XCTAssertNotNil(try folderPlan(budgetMiB: 896).binaryGroup)
        try Data([65]).write(to: folder.appendingPathComponent("extra"))
        XCTAssertNil(try folderPlan(budgetMiB: 896).binaryGroup)
    }

    func testGroupingRequiresRoomForAnAdditionalCopyOfTheFirstGroup() {
        let mib: UInt64 = 1_048_576
        let group = CompressionPlan.BinaryGroup(paths: ["blob"], bytes: 70 * mib, textBytes: 10 * mib)
        let profile = CompressionInputProfile(method: .lzma2, binaryGroup: group)
        for enoughSpace in [false, true] {
            let plan = CompressionPlan.select(profile: profile, preset: CompressionPreset(dictionaryMiB: 64),
                                              inputBytes: 80 * mib, budget: 1664 * mib) { extra in
                XCTAssertEqual(extra, 10 * mib)
                return enoughSpace
            }
            XCTAssertEqual(plan.method, enoughSpace ? .ppmd16 : .lzma2)
            XCTAssertEqual(plan.binaryGroup != nil, enoughSpace)
            XCTAssertEqual(plan.dictionaryMiB, 128)
        }
    }

    func testModelAndDictionaryRespectTheBudgetBeforeEncoding() throws {
        let mib: UInt64 = 1_048_576
        func plan(_ method: CompressionMethod, _ dictionary: Int, _ budget: UInt64) -> CompressionPlan {
            .select(profile: CompressionInputProfile(method: method), preset: CompressionPreset(dictionaryMiB: dictionary),
                    inputBytes: 80 * mib, budget: budget * mib, canStage: { _ in true })
        }
        XCTAssertEqual(plan(.ppmd10Large, 64, 1088).method, .ppmd10Large)
        XCTAssertEqual(plan(.ppmd10Large, 64, 1087).method, .ppmd10)
        XCTAssertEqual(plan(.ppmd16, 32, 512).method, .lzma2)
        XCTAssertEqual(plan(.ppmd10Large, 64, 700).dictionaryMiB, 32)
        XCTAssertEqual(plan(.delta(4), 128, 511).dictionaryMiB, 16)
        XCTAssertGreaterThan(plan(.lzma2, 64, 319).requiredBudget, 319 * mib)
        XCTAssertEqual(plan(.lzma2, 64, 1663).dictionaryMiB, 64)
        XCTAssertEqual(plan(.lzma2, 64, 1664).dictionaryMiB, 128)

        let preset = CompressionPreset(dictionaryMiB: 64)
        for (method, option) in [(CompressionMethod.lzma2FourByte, "-m0=lzma2:lc=2:lp=2:pb=2"),
                                 (.lzma2Font, "-m0=lzma2:lc=4:pb=1")] {
            XCTAssertEqual(method.arguments(for: preset), [option, "-mx=9", "-md=64m", "-mfb=273"])
            XCTAssertEqual(plan(method, 64, 700).method, .lzma2)
            XCTAssertEqual(plan(method, 64, 1664).dictionaryMiB, 128)
        }
        for method in [CompressionMethod.ppmd6, .ppmd10, .ppmd10Large, .ppmd16] {
            let order = try XCTUnwrap(method.order)
            let memory = try XCTUnwrap(method.modelMiB)
            XCTAssertEqual(method.arguments(for: preset), ["-m0=PPMd:o=\(order):mem=\(memory)m", "-mx=9"])
        }
    }
}
