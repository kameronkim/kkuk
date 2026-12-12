import Foundation
import XCTest
@testable import KkukCore

final class ArchiveFeedbackTests: XCTestCase {
    private let fm = FileManager.default
    private let preset = CompressionPreset(dictionaryMiB: 64)
    private var engine: URL!
    private var root: URL!
    private var input: URL { root.appendingPathComponent("project") }

    override func setUpWithError() throws {
        engine = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"]))
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-feedback-\(UUID())")
        try fm.createDirectory(at: input, withIntermediateDirectories: true)
        try Data(String(repeating: "let sample = 42\n", count: 512).utf8)
            .write(to: input.appendingPathComponent("sample.swift"))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func checkCompletion(_ events: [ArchiveProgress], _ result: ArchiveResult) throws {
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

    func testBothMixedPassesShareOneAttemptAndOnlyShowPreviouslyVerifiedSizes() throws {
        try Data(repeating: 42, count: 8192).write(to: input.appendingPathComponent("icon.png"))
        var events: [ArchiveProgress] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, onProgress: { events.append($0) })
        try checkCompletion(events, result)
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
        try checkCompletion(events, result)
        XCTAssertEqual(result.trials.map(\.method), [.lzma2])
        XCTAssertEqual(result.trials.first?.dictionaryMiB, 16)
        XCTAssertTrue(events.dropLast().allSatisfy { $0.attempt == 1 && $0.total == 1 && $0.bestBytes == nil })
    }

    func testSkippedTrialRescalesRemainingProgressWithoutCountingAnAttempt() throws {
        var events: [ArchiveProgress] = []
        var budgets: [UInt64] = [preset.estimatedMemoryBytes, 0, preset.estimatedMemoryBytes]
        let result = try ArchiveJob(engine: engine).execute(
            snapshot: InputScanner.scan(input), preset: preset, method: nil,
            memoryBudget: { budgets.removeFirst() }, onProgress: { events.append($0) })
        try checkCompletion(events, result)
        XCTAssertEqual(events.first?.total, 3)
        XCTAssertEqual(result.trials.map(\.method), [.lzma2, .lzma2LC4])
        let last = try XCTUnwrap(events.first { $0.method == .lzma2LC4 })
        XCTAssertEqual(last.attempt, 2)
        XCTAssertEqual(last.total, 2)
        XCTAssertEqual(last.fraction, 0.5)
        for check in events.indices where events[check].stage == .verifying {
            XCTAssertEqual(events[check].fraction, events[check - 1].fraction)
        }
    }

    func testFailedIntegrityCheckNeverContributesAResultOrBestSize() throws {
        // Reject only the PPMd integrity check. The next LC4 trial should still run.
        let wrapper = root.appendingPathComponent("engine")
        let real = engine.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        set -eu
        for arg do
          case "$arg" in -m0=PPMd:*) : > "$0.reject" ;; esac
        done
        if [ "$1" = t ] && [ -f "$0.reject" ]; then
          mv "$0.reject" "$0.rejected"
          exit 2
        fi
        exec '\(real)' "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        var events: [ArchiveProgress] = []
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, onProgress: { events.append($0) })
        try checkCompletion(events, result)
        XCTAssertTrue(fm.fileExists(atPath: wrapper.path + ".rejected"))
        XCTAssertEqual(result.trials.map(\.method), [.lzma2, .lzma2LC4])
        let next = try XCTUnwrap(events.first { $0.method == .lzma2LC4 && $0.stage == .compressing })
        XCTAssertEqual(next.bestBytes, result.trials.first?.archiveBytes)
    }

    func testCancellationDuringVerificationNeverReportsCompletion() throws {
        let job = ArchiveJob(engine: engine)
        var events: [ArchiveProgress] = []
        XCTAssertThrowsError(try job.executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, onProgress: { event in
                events.append(event)
                if event.attempt == 2 && event.stage == .verifying { job.cancel() }
            })) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(events.contains { $0.attempt == 2 && $0.bestBytes != nil })
        XCTAssertTrue(events.allSatisfy { $0.stage != .finished && $0.fraction < 1 })
    }
}
