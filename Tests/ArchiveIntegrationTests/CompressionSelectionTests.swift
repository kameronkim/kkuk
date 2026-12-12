import Foundation
import XCTest
@testable import KkukCore

final class CompressionSelectionTests: XCTestCase {
    private let fm = FileManager.default
    private let preset = CompressionPreset(dictionaryMiB: 64)
    private let sentinel = Data("existing archive".utf8)
    private var root: URL!
    private var engine: URL!
    private var input: URL!
    private var existing: URL { input.appendingPathExtension("7z") }

    override func setUpWithError() throws {
        engine = URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"]))
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-selection-\(UUID())")
        let folder = root.appendingPathComponent("inputs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        input = folder.appendingPathComponent("source.txt")
        try sentinel.write(to: existing)

        // An eight-letter alphabet favors PPMd. Duplicating the entire block favors LZMA2.
        var seed: UInt32 = 42
        let bytes = (0..<16_000).map { _ -> UInt8 in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return 65 + UInt8((seed >> 16) % 8)
        }
        try Data(bytes).write(to: input)
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func reference(_ method: CompressionMethod) throws -> Data {
        let archive = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, method: method)
        let bytes = try Data(contentsOf: archive.url)
        try fm.removeItem(at: archive.url)
        return bytes
    }

    private func checkFiles(_ result: ArchiveResult? = nil) throws {
        var expected = ["source.txt", "source.txt.7z"]
        if let result {
            XCTAssertEqual(result.url.lastPathComponent, "source.txt (2).7z")
            expected.append(result.url.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        let names = try fm.contentsOfDirectory(atPath: input.deletingLastPathComponent().path)
        XCTAssertEqual(Set(names), Set(expected))
    }

    private func checkWinner(ppmdWins: Bool) throws {
        let original = try Data(contentsOf: input)
        let baseline = try reference(.lzma2)
        let candidate = try reference(.ppmd16)
        let lc4 = try reference(.lzma2LC4)
        let winner = ppmdWins ? candidate : baseline
        XCTAssertLessThanOrEqual(winner.count, lc4.count)
        XCTAssertLessThan(winner.count, ppmdWins ? baseline.count : candidate.count)
        var finished = 0
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset
        ) { stage, _ in
            if stage == .finished { finished += 1; return }
            let names = try? self.fm.contentsOfDirectory(atPath: self.input.deletingLastPathComponent().path)
            XCTAssertEqual(names?.filter { $0.hasSuffix(".7z") }, ["source.txt.7z"])
        }
        XCTAssertEqual(finished, 1)
        XCTAssertEqual(try Data(contentsOf: result.url), winner)
        XCTAssertEqual(result.archiveBytes, UInt64(winner.count))
        var extracted = Data()
        try ProcessRunner().run(executable: engine, arguments: ["x", "-so", "--", result.url.path]) {
            extracted.append($0)
        }
        XCTAssertEqual(extracted, original)
        XCTAssertEqual(try Data(contentsOf: input), original)
        try checkFiles(result)
    }

    func testSmallerPPMdWins() throws {
        try checkWinner(ppmdWins: true)
    }

    func testLargerPPMdDoesNotReplaceBaseline() throws {
        let block = try Data(contentsOf: input)
        try (block + block).write(to: input)
        try checkWinner(ppmdWins: false)
    }

    private func failingEngine(command: String, ppmd: Bool, duplicatePath: Bool = false) throws -> URL {
        let markerTest = ppmd ? "-f" : "! -f"
        let wrapper = root.appendingPathComponent("engine")
        let real = engine.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        set -eu
        for arg do
          case "$arg" in -m0=PPMd:*) : > "$0.ppmd" ;; esac
        done
        if [ \(markerTest) "$0.ppmd" ] && [ "$1" = "\(command)" ]; then
          : > "$0.failed"
          \(duplicatePath ? "echo 'Path = source.txt'" : "exit 2")
        fi
        exec '\(real)' "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return wrapper
    }

    func testBaselineFailureNeverTriesCandidate() throws {
        let wrapper = try failingEngine(command: "a", ppmd: false)
        let job = ArchiveJob(engine: wrapper)
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)) { error in
            guard case KkukError.engineFailed(status: 2, details: _) = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(fm.fileExists(atPath: wrapper.path + ".failed"))
        XCTAssertFalse(fm.fileExists(atPath: wrapper.path + ".ppmd"))
        try checkFiles()
    }

    private func failPPMd(at command: String) throws {
        let baseline = try reference(.lzma2)
        let wrapper = try failingEngine(command: command, ppmd: true)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
        XCTAssertTrue(fm.fileExists(atPath: wrapper.path + ".failed"))
        XCTAssertEqual(try Data(contentsOf: result.url), baseline)
        try checkFiles(result)
    }

    func testCandidateCompressionFailureKeepsVerifiedBaseline() throws {
        try failPPMd(at: "a")
    }

    func testCandidateIntegrityFailureKeepsVerifiedBaseline() throws {
        try failPPMd(at: "t")
    }

    func testCancellationDuringCandidateDiscardsBothArchives() throws {
        let job = ArchiveJob(engine: engine)
        var attempts = 0
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: InputScanner.scan(input), preset: preset) { stage, _ in
            if stage == .verifying {
                attempts += 1
                if attempts == 2 { job.cancel() }
            }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(attempts, 2)
        try checkFiles()
    }

    func testSourceChangeDuringCandidateDiscardsBothArchives() throws {
        let replacement = Data("changed".utf8)
        let job = ArchiveJob(engine: engine)
        var attempts = 0
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: InputScanner.scan(input), preset: preset) { stage, _ in
            if stage == .checkingContents {
                attempts += 1
                if attempts == 2 { try? replacement.write(to: self.input) }
            }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: input), replacement)
        try checkFiles()
    }

    func testEqualSizesPreserveOriginalCandidate() throws {
        // Give the second trial a byte-identical but distinct archive.
        let wrapper = root.appendingPathComponent("tie")
        let real = engine.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        set -eu
        if [ "$1" = a ]; then
          for arg do
            case "$arg" in
              */candidate-0.7z)
                cp "$(dirname "$arg")/result.7z" "$arg"
                stat -f '%i' "$arg" > "$0.inode"
                exit 0 ;;
            esac
          done
        fi
        exec '\(real)' "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
        let second = try String(contentsOfFile: wrapper.path + ".inode", encoding: .utf8)
        let final = try XCTUnwrap(fm.attributesOfItem(atPath: result.url.path)[.systemFileNumber] as? NSNumber)
        XCTAssertNotEqual(second.trimmingCharacters(in: .newlines), final.stringValue)
        try checkFiles(result)
    }

    func testStructuredSourceCanSelectLC4AfterTwoTrials() throws {
        input = root.appendingPathComponent("code.py")
        let code = (0..<1500).map { "def f\($0)(row): return [i for i in row if i.x == \(($0 * 137) % 3217)]\n" }.joined()
        try Data(code.utf8).write(to: input)
        let baseline = try reference(.lzma2)
        let ppmd = try reference(.ppmd16)
        let lc4 = try reference(.lzma2LC4)
        XCTAssertLessThan(lc4.count, min(baseline.count, ppmd.count))
        var stages = 0
        var percentages: [Double] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset
        ) { stage, progress in
            if stage == .verifying { stages += 1 }
            if stage == .compressing, let progress { percentages.append(progress) }
        }
        XCTAssertEqual(stages, 3)
        XCTAssertEqual(percentages, percentages.sorted())
        XCTAssertEqual(try Data(contentsOf: result.url), lc4)
    }

    func testReducedMemoryPresetsOnlyRunTheBaseline() throws {
        for size in [16, 32] {
            var trials = 0
            let result = try ArchiveJob(engine: engine).executeBesideInput(
                snapshot: InputScanner.scan(input), preset: CompressionPreset(dictionaryMiB: size)
            ) { stage, _ in
                if stage == .verifying { trials += 1 }
            }
            XCTAssertEqual(trials, 1)
            try checkFiles(result)
            try fm.removeItem(at: result.url)
        }
    }

    func testRepeatedBlockBeyond64MiBUsesLargerDictionaryWithoutChangingFixedTrials() throws {
        let larger = CompressionPreset(dictionaryMiB: 128)
        try XCTSkipUnless(MemoryBudget.current() >= larger.estimatedMemoryBytes, "128 MiB dictionary requires 1664 MiB")
        let block = try Data(contentsOf: input)
        let binary = input.deletingLastPathComponent().appendingPathComponent("gap.bin")
        try block.write(to: binary)
        let file = try FileHandle(forWritingTo: binary)
        try file.seek(toOffset: 65 * 1_048_576)
        try file.write(contentsOf: block)
        try file.close()
        let snapshot = try InputScanner.scan(binary)
        func compress(_ method: CompressionMethod?, _ size: CompressionPreset, _ expectedTrials: Int) throws -> Data {
            var count = 0
            let result = try ArchiveJob(engine: engine).executeBesideInput(
                snapshot: snapshot, preset: size, method: method
            ) { stage, _ in
                if stage == .verifying { count += 1 }
            }
            defer { try? fm.removeItem(at: result.url) }
            XCTAssertEqual(count, expectedTrials)
            return try Data(contentsOf: result.url)
        }
        let small = try compress(.lzma2, preset, 1)
        let large = try compress(.lzma2, larger, 1)
        let largeLC4 = try compress(.lzma2LC4, larger, 1)
        let automatic = try compress(nil, preset, 4)
        XCTAssertLessThan(automatic.count, small.count)
        XCTAssertEqual(automatic, large.count <= largeLC4.count ? large : largeLC4)
    }

    func testListMismatchInOptionalTrialKeepsBaseline() throws {
        let baseline = try reference(.lzma2)
        let wrapper = try failingEngine(command: "l", ppmd: true, duplicatePath: true)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
        XCTAssertTrue(fm.fileExists(atPath: wrapper.path + ".ppmd"))
        XCTAssertEqual(try Data(contentsOf: result.url), baseline)
        try checkFiles(result)
    }

    func testArchiveChangedBetweenIntegrityCheckAndListingIsRejected() throws {
        let folder = input.deletingLastPathComponent()
        var changed = false
        XCTAssertThrowsError(try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset
        ) { stage, _ in
            guard stage == .checkingContents && !changed else { return }
            do {
                let files = try self.fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                let temp = try XCTUnwrap(files.first { $0.lastPathComponent.hasPrefix(".kkuk-") })
                try self.fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: temp.appendingPathComponent("result.7z").path)
                changed = true
            } catch { XCTFail("Could not change temporary permissions: \(error)") }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(changed)
        try checkFiles()
    }
}
