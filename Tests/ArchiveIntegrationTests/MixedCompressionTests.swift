import Foundation
import XCTest
import KkukTestSupport
@testable import KkukCore

final class MixedCompressionTests: XCTestCase {
    private let fm = FileManager.default
    private let preset = CompressionPreset(dictionaryMiB: 64)
    private let sentinel = Data("existing archive".utf8)
    private let text = "자료 폴더/@본문 [*].txt"
    private let image = "그림.png"
    private var engine: URL!
    private var root: URL!
    private var parent: URL { root.appendingPathComponent("inputs") }
    private var input: URL { parent.appendingPathComponent("example") }
    private var existing: URL { parent.appendingPathComponent("example.7z") }

    override func setUpWithError() throws {
        engine = try requireEngineURL()
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-mixed-\(UUID())")
        try fm.createDirectory(at: input.appendingPathComponent("자료 폴더/빈 폴더"), withIntermediateDirectories: true)
        try sentinel.write(to: existing)
        try bytes(65_536, mask: 7, offset: 65).write(to: input.appendingPathComponent(text))
        try bytes(32_768, mask: 255, offset: 0).write(to: input.appendingPathComponent(image))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func bytes(_ count: Int, mask: UInt8, offset: UInt8) -> Data {
        var seed: UInt32 = 42
        return Data((0..<count).map { _ -> UInt8 in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            return (UInt8(seed >> 24) & mask) + offset
        })
    }

    private func checkFiles(_ result: ArchiveResult? = nil) throws {
        var names = Set(["example", "example.7z"])
        if let result {
            XCTAssertEqual(result.url.lastPathComponent, "example (2).7z")
            names.insert(result.url.lastPathComponent)
        }
        XCTAssertEqual(try Data(contentsOf: existing), sentinel)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: parent.path)), names)
    }

    private func extract(_ result: ArchiveResult) throws -> URL {
        let out = root.appendingPathComponent("restored")
        try ProcessRunner().run(executable: engine, arguments: ["x", "-y", "-o\(out.path)", "--", result.url.path])
        return out
    }

    func testMixedFolderEncodesEachFileOnceAndRestoresAllEntries() throws {
        let wrapper = try recordingEngine(engine, in: root, traceFiles: true)
        let snapshot = try InputScanner.scan(input)
        var fractions: [Double] = []
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(
            snapshot: snapshot, preset: preset, onProgress: { fractions.append($0.fraction) })
        XCTAssertTrue(result.hasBinaryGroup)
        XCTAssertEqual(result.method, .ppmd10)
        XCTAssertEqual(result.dictionaryMiB, 64)
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "a", "t", "l"])
        let log = try String(contentsOf: wrapper.appendingPathExtension("files"), encoding: .utf8)
        // 7-Zip marks additions with "+" and re-encoded existing entries with "U".
        let encoded = log.components(separatedBy: .newlines).filter {
            $0.hasPrefix("+ ") || $0.hasPrefix("U ")
        }
        XCTAssertEqual(encoded, ["+ example/\(text)", "+ example/\(image)"])
        XCTAssertEqual(fractions, fractions.sorted())
        XCTAssertEqual(fractions.last, 1)
        let restored = try extract(result).appendingPathComponent(input.lastPathComponent)
        XCTAssertEqual(try InputScanner.scan(restored).archivePaths, snapshot.archivePaths)
        for name in [text, image] {
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)),
                           try Data(contentsOf: input.appendingPathComponent(name)))
        }
        try checkFiles(result)
    }

    func testCancellationBetweenGroupsDoesNotPublishOrRetry() throws {
        let wrapper = try recordingEngine(engine, in: root)
        let job = ArchiveJob(engine: wrapper)
        let snapshot = try InputScanner.scan(input)
        XCTAssertThrowsError(try job.execute(snapshot: snapshot, preset: preset, method: nil,
                                            onProgress: { _ in }, onStep: { step in
            if step == nil { job.cancel() }
        })) {
            guard case KkukError.cancelled = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try recordedCommands(wrapper), ["a"])
        try checkFiles()
    }

    func testFailedUpdateDiscardsPartialArchiveWithoutRetry() throws {
        let wrapper = try recordingEngine(engine, in: root, failUpdate: true)
        let snapshot = try InputScanner.scan(input)
        XCTAssertThrowsError(try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: snapshot, preset: preset)) {
            guard case KkukError.engineFailed(status: 2, details: _) = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "a"])
        try checkFiles()
    }

    func testEmbeddedDocumentSharesDictionaryAcrossFileTypes() throws {
        let document = try Data(contentsOf: input.appendingPathComponent(text))
        let unrelated = bytes(24 * 1024, mask: 255, offset: 0)
        let directory = try PinnedDestinationDirectory(parent)
        try (unrelated + document.prefix(4096)).write(to: input.appendingPathComponent(image))
        let partial = try CompressionInputProfile.analyze(InputScanner.scan(input), in: directory, checkCancellation: {})
        XCTAssertNotNil(partial.binaryGroup)

        // A stored container can include both unrelated bytes and a shifted copy.
        let container = unrelated + document
        try container.write(to: input.appendingPathComponent(image))
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
        XCTAssertFalse(result.hasBinaryGroup)
        XCTAssertEqual(result.method, .lzma2)
        XCTAssertLessThan(result.archiveBytes, UInt64(document.count))
        let restored = try extract(result).appendingPathComponent(input.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(image)), container)
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(text)), document)
    }

    func testLowMemoryChoosesOneDictionaryBeforeEncoding() throws {
        let wrapper = try recordingEngine(engine, in: root)
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(
            snapshot: snapshot, preset: preset, memoryBudget: { 700 * 1_048_576 }, onProgress: { _ in })
        XCTAssertFalse(result.hasBinaryGroup)
        XCTAssertEqual(result.dictionaryMiB, 32)
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
    }

    func testRepeatedBinaryAssetsShareDictionaryMatchesWithOneAdd() throws {
        try checkRepeatedAssets(blockSize: 96 * 1024, copies: 3, expected: .lzma2)
    }

    func testSmallCopiesThatExceedTheTextModelUseTheDictionary() throws {
        try checkRepeatedAssets(blockSize: 16 * 1024, copies: 5, expected: .lzma2)
    }

    func testSmallCopiesThatFitTheTextModelUseAShorterContext() throws {
        try checkRepeatedAssets(blockSize: 12 * 1024, copies: 6, expected: .ppmd10)
    }

    private func checkRepeatedAssets(blockSize: Int, copies: Int, expected: CompressionMethod) throws {
        let block = bytes(blockSize, mask: 255, offset: 0)
        let names = [image] + (1..<copies).map { "copy\($0).jpg" }
        for name in names { try block.write(to: input.appendingPathComponent(name)) }
        let notes = bytes(2 * block.count, mask: 7, offset: 65)
        try notes.write(to: input.appendingPathComponent(text))
        let snapshot = try InputScanner.scan(input)
        let wrapper = try recordingEngine(engine, in: root)
        let result = try ArchiveJob(engine: wrapper).executeBesideInput(snapshot: snapshot, preset: preset)
        XCTAssertEqual(try recordedCommands(wrapper), ["a", "t", "l"])
        XCTAssertEqual(result.method, expected)
        // Storing even two independent random copies would exceed this bound.
        XCTAssertLessThan(result.archiveBytes, UInt64(2 * block.count))
        let restored = try extract(result).appendingPathComponent(input.lastPathComponent)
        for name in names { XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), block) }
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(text)), notes)
        try checkFiles(result)
    }

    func testMixedSelectionPreservesFinderIconAndSymlinkWithoutIncludingSibling() throws {
        let icon = input.appendingPathComponent("Icon\r")
        let link = input.appendingPathComponent("shortcut")
        try Data("icon".utf8).write(to: icon)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: image)
        try Data("unselected".utf8).write(to: input.appendingPathComponent("sibling.txt"))
        let snapshot = try InputScanner.scanInputs([
            input.appendingPathComponent("자료 폴더"), input.appendingPathComponent(image), icon, link
        ])
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset)
        XCTAssertTrue(result.hasBinaryGroup)
        let out = try extract(result)
        let roots = try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        XCTAssertEqual(try InputScanner.scanInputs(roots).archivePaths, snapshot.archivePaths)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("shortcut").path), image)
        for name in [text, image, "Icon\r"] {
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(name)),
                           try Data(contentsOf: input.appendingPathComponent(name)))
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: input.path).contains { $0.hasPrefix(".kkuk-") })
    }
}
