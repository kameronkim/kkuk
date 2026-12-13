import Foundation
import XCTest
@testable import KkukCore

final class CompressionMethodTests: XCTestCase {
    private func alternatives(_ snapshot: InputSnapshot, preset: CompressionPreset, budget: UInt64 = .max,
                              checkCancellation: () throws -> Void = {}) throws -> [CompressionTrial] {
        let parent = try PinnedDestinationDirectory(snapshot.input.deletingLastPathComponent())
        return try CompressionTrial.alternatives(for: snapshot, in: parent, preset: preset,
                                                 memoryBudgetBytes: budget, checkCancellation: checkCancellation)
    }

    func testCandidatePolicyUsesNonemptyRegularFilesOnly() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let preset = CompressionPreset(dictionaryMiB: 64)
        func trials() throws -> [CompressionTrial] {
            try alternatives(InputScanner.scan(root), preset: preset)
        }
        try Data([1, 2]).write(to: root.appendingPathComponent("image.png"))
        try Data().write(to: root.appendingPathComponent("empty.swift"))
        try fm.createSymbolicLink(atPath: root.appendingPathComponent("link.csv").path,
                                  withDestinationPath: "image.png")
        XCTAssertEqual(try trials(), [])
        try Data([3]).write(to: root.appendingPathComponent("data.bin"))
        XCTAssertEqual(try trials().map(\.method), [.lzma2LC4])
        try Data("source".utf8).write(to: root.appendingPathComponent("README.MD"))
        XCTAssertEqual(try trials().map(\.method), [.ppmd16, .lzma2LC4, .lzma2])
        try Data("A,1".utf8).write(to: root.appendingPathComponent("row.CSV"))
        let deferred = try XCTUnwrap(trials().last?.deferredFiles)
        XCTAssertEqual(deferred.paths, ["data.bin", "image.png"].map { root.lastPathComponent + "/" + $0 })
        XCTAssertEqual(deferred.bytes, 3)
        for size in [16, 32] {
            let low = CompressionPreset(dictionaryMiB: size)
            XCTAssertEqual(try alternatives(InputScanner.scan(root), preset: low), [])
        }
    }

    func testUnknownNamesUseUTF8SamplesWithoutFollowingLinksOrReadingReplacements() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let preset = CompressionPreset(dictionaryMiB: 64)
        func methods(_ snapshot: InputSnapshot) throws -> [ArchiveMethod] {
            try alternatives(snapshot, preset: preset).map(\.archiveMethod)
        }
        let text = Data((String(repeating: "a", count: 4095) + "한글\n").utf8)
        let file = root.appendingPathComponent("data.dat")
        try text.write(to: file)
        let original = try InputScanner.scan(file)
        XCTAssertEqual(try methods(original), [.ppmd16, .lzma2LC4])
        let other = root.appendingPathComponent("notes")
        try fm.moveItem(at: file, to: other)
        try text.write(to: file)
        XCTAssertEqual(try methods(original), [.lzma2LC4])
        XCTAssertEqual(try methods(InputScanner.scan(other)), [.ppmd16, .lzma2LC4])
        try fm.removeItem(at: file)
        try fm.createSymbolicLink(at: file, withDestinationURL: other)
        XCTAssertTrue(try methods(InputScanner.scan(file)).isEmpty)
        try fm.removeItem(at: file)
        for binary in [Data([65, 0, 66]), Data([0xff, 0xfe, 0xfa])] {
            try binary.write(to: file)
            XCTAssertEqual(try methods(InputScanner.scan(file)), [.lzma2LC4])
        }
        XCTAssertEqual(try methods(InputScanner.scan(root)), [.ppmd16, .lzma2LC4, .mixed])
        XCTAssertThrowsError(try alternatives(original, preset: preset) {
            throw CancellationError()
        })
    }

    func testTextSamplingPreservesTheOriginalSplitAndAddsOnlyDistinctTrials() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        func groups() throws -> [CompressionTrial.DeferredFiles] {
            try alternatives(InputScanner.scan(root), preset: CompressionPreset(dictionaryMiB: 64))
                .compactMap(\.deferredFiles)
        }
        func group(_ files: [String], bytes: UInt64) -> CompressionTrial.DeferredFiles {
            .init(paths: files.map { root.lastPathComponent + "/" + $0 }, bytes: bytes)
        }
        try Data("source".utf8).write(to: root.appendingPathComponent("code.swift"))
        try Data("row".utf8).write(to: root.appendingPathComponent("table.dat"))
        XCTAssertEqual(try groups(), [group(["table.dat"], bytes: 3)])

        try Data([0]).write(to: root.appendingPathComponent("a.bin"))
        try Data([0, 1]).write(to: root.appendingPathComponent("z.bin"))
        XCTAssertEqual(try groups(), [
            group(["a.bin", "table.dat", "z.bin"], bytes: 6),
            group(["a.bin", "z.bin"], bytes: 3)
        ])
    }

    func testLargerMixedTrialUsesOnlyTheSecondPassSizeAndFitsTheBudget() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let preset = CompressionPreset(dictionaryMiB: 64)
        let larger = CompressionPreset(dictionaryMiB: 128)
        let budget = larger.estimatedMemoryBytes
        func trials(_ budget: UInt64) throws -> [CompressionTrial] {
            try alternatives(InputScanner.scan(root), preset: preset, budget: budget)
        }
        try Data([1]).write(to: root.appendingPathComponent("README.md"))
        let binary = root.appendingPathComponent("data.bin")
        try Data().write(to: binary)
        let file = try FileHandle(forWritingTo: binary)
        try file.truncate(atOffset: 64 * 1_048_576)
        try file.close()

        // The full input exceeds 64 MiB but the second pass still fits exactly.
        XCTAssertEqual(try trials(budget).map(\.archiveMethod), [.ppmd16, .lzma2LC4, .lzma2, .lzma2LC4, .mixed])
        try Data([2]).write(to: root.appendingPathComponent("extra.png"))
        XCTAssertEqual(try trials(budget - 1).map(\.archiveMethod), [.ppmd16, .lzma2LC4, .mixed])
        let mixed = try trials(budget).filter { $0.archiveMethod == .mixed }
        XCTAssertEqual(mixed.map(\.preset), [preset, larger])
        XCTAssertEqual(mixed.first?.deferredFiles, mixed.last?.deferredFiles)
        XCTAssertEqual(mixed.last?.requiredBudget, budget)
    }

    func testPPMdUsesAFixedMemoryModelAndNoLZMAOptions() {
        let preset = CompressionPreset(dictionaryMiB: 256)
        XCTAssertEqual(CompressionMethod.ppmd16.arguments(for: preset), ["-m0=PPMd:o=16:mem=64m", "-mx=9"])
        XCTAssertEqual(CompressionMethod.ppmd16.requiredBudget(for: preset), 896 * 1_048_576)
        XCTAssertEqual(CompressionMethod.lzma2LC4.requiredBudget(for: preset), preset.estimatedMemoryBytes)
    }
}
