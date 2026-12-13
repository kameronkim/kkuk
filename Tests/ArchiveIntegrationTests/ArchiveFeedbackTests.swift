import Foundation
import XCTest
import KkukTestSupport
@testable import KkukCore

func checkArchiveCompletion(_ events: [ArchiveProgress], _ result: ArchiveResult) throws {
    let final = try XCTUnwrap(events.last)
    XCTAssertEqual(final.stage, .finished)
    XCTAssertEqual(final.fraction, 1)
    XCTAssertEqual(final.bestBytes, result.archiveBytes)
    XCTAssertTrue(events.dropLast().allSatisfy { $0.stage != .finished && (0.0..<1.0).contains($0.fraction) })
    let fractions = events.map(\.fraction)
    XCTAssertEqual(fractions, fractions.sorted())
    let sizes = result.trials.map(\.archiveBytes)
    XCTAssertEqual(sizes.min(), result.archiveBytes)
    XCTAssertEqual(sizes.firstIndex(of: result.archiveBytes), result.selectedIndex)
}

final class ArchiveFeedbackTests: XCTestCase {
    private let fm = FileManager.default
    private let preset = CompressionPreset(dictionaryMiB: 64)
    private var engine: URL!
    private var root: URL!
    private var input: URL { root.appendingPathComponent("project") }

    override func setUpWithError() throws {
        engine = try requireEngineURL()
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-feedback-\(UUID())")
        try fm.createDirectory(at: input, withIntermediateDirectories: true)
        try Data(String(repeating: "let sample = 42\n", count: 512).utf8)
            .write(to: input.appendingPathComponent("sample.swift"))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    func testBothMixedPassesShareOneAttemptAndOnlyShowPreviouslyVerifiedSizes() throws {
        try Data(repeating: 42, count: 8192).write(to: input.appendingPathComponent("icon.png"))
        var events: [ArchiveProgress] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, onProgress: { events.append($0) })
        try checkArchiveCompletion(events, result)
        XCTAssertEqual(result.trials.map(\.method), [.lzma2, .ppmd16, .lzma2LC4, .mixed])
        XCTAssertEqual(result.trials.map(\.dictionaryMiB), [64, nil, 64, 64])
        let work = events.dropLast()
        XCTAssertTrue(work.allSatisfy { $0.total == 4 })
        XCTAssertEqual(work.filter { $0.stage == .verifying }.map(\.attempt), [1, 2, 3, 4])
        XCTAssertEqual(work.filter { $0.stage == .checkingContents }.map(\.attempt), [1, 2, 3, 4])
        for (index, trial) in result.trials.enumerated() {
            let previousBest = result.trials.prefix(index).map(\.archiveBytes).min()
            let updates = work.filter { $0.attempt == index + 1 }
            XCTAssertTrue(updates.allSatisfy { $0.method == trial.method && $0.bestBytes == previousBest })
        }
        let mixed = work.filter { $0.method == .mixed && $0.stage == .compressing }
        XCTAssertGreaterThanOrEqual(Set(mixed.map(\.fraction)).count, 2)
    }

    func testLowMemoryHasOneAttemptAndNoPriorBest() throws {
        var events: [ArchiveProgress] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: CompressionPreset(dictionaryMiB: 16),
            onProgress: { events.append($0) })
        try checkArchiveCompletion(events, result)
        XCTAssertEqual(result.trials.map(\.method), [.lzma2])
        XCTAssertEqual(result.trials.first?.dictionaryMiB, 16)
        XCTAssertTrue(events.dropLast().allSatisfy { $0.attempt == 1 && $0.total == 1 && $0.bestBytes == nil })
    }

    func testSkippedTrialRescalesRemainingProgressWithoutCountingAnAttempt() throws {
        var events: [ArchiveProgress] = []
        var budgets = [preset.estimatedMemoryBytes, 0, preset.estimatedMemoryBytes].makeIterator()
        let result = try ArchiveJob(engine: engine).execute(
            snapshot: InputScanner.scan(input), preset: preset, method: nil,
            memoryBudget: {
                guard let budget = budgets.next() else {
                    XCTFail("Unexpected extra memory budget check")
                    return 0
                }
                return budget
            }, onProgress: { events.append($0) })
        try checkArchiveCompletion(events, result)
        XCTAssertEqual(events.first?.total, 3)
        XCTAssertEqual(result.trials.map(\.method), [.lzma2, .lzma2LC4])
        let last = try XCTUnwrap(events.first { $0.method == .lzma2LC4 })
        XCTAssertEqual(last.attempt, 2)
        XCTAssertEqual(last.total, 2)
        XCTAssertEqual(last.fraction, 0.5)
        for (previous, current) in zip(events, events.dropFirst()) where current.stage == .verifying {
            XCTAssertEqual(current.fraction, previous.fraction)
        }
    }
}
