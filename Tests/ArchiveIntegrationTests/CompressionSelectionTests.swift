import Foundation
import XCTest
import KkukTestSupport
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
        engine = try requireEngineURL()
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-selection-\(UUID())")
        let folder = root.appendingPathComponent("inputs")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        input = folder.appendingPathComponent("source.py")
        try sentinel.write(to: existing)

        // An eight-letter alphabet favors PPMd.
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

    private func checkFiles(_ result: ArchiveResult? = nil) throws {
        var expected = ["source.py", "source.py.7z"]
        if let result {
            XCTAssertEqual(result.url.lastPathComponent, "source.py (2).7z")
            expected.append(result.url.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        let names = try fm.contentsOfDirectory(atPath: input.deletingLastPathComponent().path)
        XCTAssertEqual(Set(names), Set(expected))
    }

    func testOneAddThenIntegrityAndPathChecks() throws {
        let wrapper = try recordingEngine(engine, in: root)
        var events: [ArchiveProgress] = []
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(
            snapshot: InputScanner.scan(input), preset: preset, onProgress: { events.append($0) })
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
        XCTAssertNotNil(result.method.order)
        XCTAssertNil(result.dictionaryMiB)
        XCTAssertEqual(events.filter { $0.stage != .compressing }.map(\.stage), [.verifying, .checkingContents, .finished])
        let final = try XCTUnwrap(events.last)
        XCTAssertEqual(final.stage, .finished)
        XCTAssertEqual(final.fraction, 1)
        XCTAssertTrue(events.dropLast().allSatisfy { $0.stage != .finished && (0.0..<1.0).contains($0.fraction) })
        let fractions = events.map(\.fraction)
        XCTAssertEqual(fractions, fractions.sorted())
        try checkFiles(result)
    }

    func testBudgetDropAfterProfilingShrinksTheDictionaryBeforeTheOnlyAdd() throws {
        let wrapper = try recordingEngine(engine, in: root)
        let snapshot = try InputScanner.scan(input)
        let budget: UInt64 = 700 * 1_048_576
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(
            snapshot: snapshot, preset: preset, memoryBudget: { budget }, onProgress: { _ in })
        XCTAssertEqual(result.method, .lzma2)
        XCTAssertEqual(result.dictionaryMiB, 32)
        XCTAssertLessThanOrEqual(result.plan.requiredBudget, budget)

        // A fixed benchmark method must never silently change its requested settings.
        XCTAssertThrowsError(try ArchiveJob(engine: wrapper).execute(
            snapshot: snapshot, preset: preset, method: .ppmd16, memoryBudget: { budget }, onProgress: { _ in })) {
            guard case KkukError.insufficientMemory = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
        try checkFiles(result)
    }

    func testDuplicateListingDoesNotRetryOrPublish() throws {
        let wrapper = try recordingEngine(engine, in: root, duplicateListing: true)
        XCTAssertThrowsError(try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)) {
            guard case KkukError.archiveContentsMismatch = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
        try checkFiles()
    }

    func testLongDistanceMatchUsesOneLargerDictionaryWhenAvailable() throws {
        let larger = CompressionPreset(dictionaryMiB: 128)
        try XCTSkipUnless(MemoryBudget.current() >= larger.estimatedMemoryBytes, "128 MiB dictionary requires 1664 MiB")
        let block = try Data(contentsOf: input)
        let file = try FileHandle(forWritingTo: input)
        try file.seek(toOffset: 65 * 1_048_576)
        try file.write(contentsOf: block)
        try file.close()
        let snapshot = try InputScanner.scan(input)
        let job = ArchiveJob(engine: engine)
        let small = try job.execute(snapshot: snapshot, preset: preset, method: .lzma2, onProgress: { _ in })
        let wrapper = try recordingEngine(engine, in: root)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: snapshot, preset: preset)
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
        XCTAssertEqual(result.dictionaryMiB, 128)
        XCTAssertLessThan(result.archiveBytes, small.archiveBytes)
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
