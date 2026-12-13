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
    private var secondPass: Bool { fm.fileExists(atPath: root.appendingPathComponent("engine.append").path) }

    override func setUpWithError() throws {
        engine = try requireEngineURL()
        root = fm.temporaryDirectory.appendingPathComponent("kkuk-mixed-\(UUID())")
        try fm.createDirectory(at: input.appendingPathComponent("자료 폴더/빈 폴더"), withIntermediateDirectories: true)
        try sentinel.write(to: existing)
        // PPMd favors the small alphabet. Simulate an incompressible image payload independently.
        func bytes(_ count: Int, mask: UInt8, offset: UInt8) -> Data {
            var seed: UInt32 = 42
            return Data((0..<count).map { _ -> UInt8 in
                seed = seed &* 1_664_525 &+ 1_013_904_223
                return (UInt8(seed >> 24) & mask) + offset
            })
        }
        try bytes(65_536, mask: 7, offset: 65).write(to: input.appendingPathComponent(text))
        try bytes(32_768, mask: 255, offset: 0).write(to: input.appendingPathComponent(image))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    private func bestSingleMethod() throws -> Data {
        let snapshot = try InputScanner.scan(input)
        let archives = try [CompressionMethod.lzma2, .ppmd16, .lzma2LC4].map { method in
            let result = try ArchiveJob(engine: engine).executeBesideInput(
                snapshot: snapshot, preset: preset, method: method)
            let data = try Data(contentsOf: result.url)
            try fm.removeItem(at: result.url)
            return data
        }
        return try XCTUnwrap(archives.min { $0.count < $1.count })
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

    private func extractMixed(_ result: ArchiveResult) throws -> URL {
        var listing = Data()
        try ProcessRunner().run(executable: engine, arguments: ["l", "-slt", "-ba", "--", result.url.path]) {
            listing.append($0)
        }
        let details = String(decoding: listing, as: UTF8.self)
        XCTAssertTrue(details.contains("Method = PPMD:o16"))
        XCTAssertTrue(details.contains("Method = LZMA2"))
        let out = root.appendingPathComponent("restored")
        try ProcessRunner().run(executable: engine, arguments: ["x", "-y", "-o\(out.path)", "--", result.url.path])
        return out
    }

    func testSmallerMixedArchiveRestoresBothGroupsAndEmptyDirectory() throws {
        let reference = try bestSingleMethod()
        let snapshot = try InputScanner.scan(input)
        var values: [Double] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset) { stage, value in
            if stage == .compressing, let value { values.append(value) }
        }
        XCTAssertEqual(values, values.sorted())
        XCTAssertLessThan(result.archiveBytes, UInt64(reference.count))
        let restored = try extractMixed(result).appendingPathComponent("example")
        XCTAssertEqual(try InputScanner.scan(restored).archivePaths, snapshot.archivePaths)
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: restored.appendingPathComponent("자료 폴더/빈 폴더").path).isEmpty)
        for name in [text, image] {
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)),
                           try Data(contentsOf: input.appendingPathComponent(name)))
        }
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        try checkFiles(result)
    }

    func testLargerMixedDictionaryWinsAcrossALongBinaryGapAndRestoresBothGroups() throws {
        let larger = CompressionPreset(dictionaryMiB: 128)
        try XCTSkipUnless(MemoryBudget.current() >= larger.estimatedMemoryBytes, "128 MiB dictionary requires 1664 MiB")
        // Repeat the image payload beyond the default dictionary while keeping the text in its own block.
        let binary = input.appendingPathComponent(image)
        let block = try Data(contentsOf: binary)
        let file = try FileHandle(forWritingTo: binary)
        try file.seek(toOffset: 65 * 1_048_576)
        try file.write(contentsOf: block)
        try file.close()

        let snapshot = try InputScanner.scan(input)
        var verified: [Int] = []
        let result = try ArchiveJob(engine: engine).executeBesideInput(
            snapshot: snapshot, preset: preset, onProgress: { event in
                if event.stage == .checkingContents { verified.append(event.attempt) }
            })
        XCTAssertEqual(verified, Array(1...7))
        XCTAssertEqual(result.trials.map(\.method), [.lzma2, .ppmd16, .lzma2LC4, .lzma2, .lzma2LC4, .mixed, .mixed])
        XCTAssertEqual(result.trials.map(\.dictionaryMiB), [64, nil, 64, 128, 128, 64, 128])
        XCTAssertEqual(result.selectedIndex, 6)
        XCTAssertTrue(result.trials.dropLast().allSatisfy { $0.archiveBytes > result.archiveBytes })
        let restored = try extractMixed(result).appendingPathComponent("example")
        XCTAssertEqual(try InputScanner.scan(restored).archivePaths, snapshot.archivePaths)
        for name in [text, image] {
            XCTAssertTrue(fm.contentsEqual(atPath: input.appendingPathComponent(name).path,
                                            andPath: restored.appendingPathComponent(name).path))
        }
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
        let out = try extractMixed(result)
        let roots = try fm.contentsOfDirectory(at: out, includingPropertiesForKeys: nil)
        XCTAssertEqual(try InputScanner.scanInputs(roots).archivePaths, snapshot.archivePaths)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: out.appendingPathComponent("shortcut").path), image)
        for name in [text, image, "Icon\r"] {
            XCTAssertEqual(try Data(contentsOf: out.appendingPathComponent(name)),
                           try Data(contentsOf: input.appendingPathComponent(name)))
        }
        XCTAssertFalse(try fm.contentsOfDirectory(atPath: input.path).contains { $0.hasPrefix(".kkuk-") })
    }

    // Only the second mixed pass adds to an existing archive. Keep the first pass real.
    private func interceptAppend(_ command: String) throws -> ArchiveJob {
        let wrapper = root.appendingPathComponent("engine")
        let real = engine.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = """
        #!/bin/sh
        set -eu
        if [ "$1" = a ]; then
          for arg do
            case "$arg" in
              *.7z)
                if [ -f "$arg" ]; then
                  : > "$0.append"
                  \(command)
                fi ;;
            esac
          done
        fi
        exec '\(real)' "$@"
        """
        try script.write(to: wrapper, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        return ArchiveJob(engine: wrapper)
    }

    func testLargerMixedArchiveKeepsTheBestSingleMethod() throws {
        let block = try Data(contentsOf: input.appendingPathComponent(text))
        try block.write(to: input.appendingPathComponent(image))
        let reference = try bestSingleMethod()
        let result = try interceptAppend(":").executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
        XCTAssertTrue(secondPass)
        XCTAssertEqual(try Data(contentsOf: result.url), reference)
        try checkFiles(result)
    }

    func testFailedOrIncompleteAppendKeepsTheBestVerifiedArchive() throws {
        let reference = try bestSingleMethod()
        // Exit 0 leaves a valid but incomplete first pass. Its path list must still fail verification.
        for command in ["exit 2", "exit 0"] {
            let result = try interceptAppend(command).executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)
            XCTAssertTrue(secondPass)
            XCTAssertEqual(try Data(contentsOf: result.url), reference)
            try checkFiles(result)
            try fm.removeItem(at: result.url)
            try fm.removeItem(at: root.appendingPathComponent("engine.append"))
        }
    }

    func testCancellationDuringAppendPublishesNothing() throws {
        let job = try interceptAppend("echo ' 42%'; exit 2")
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: InputScanner.scan(input), preset: preset) { stage, _ in
            if stage == .compressing && self.secondPass { job.cancel() }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(secondPass)
        try checkFiles()
    }

    func testSourceChangeDuringAppendPublishesNothing() throws {
        let job = try interceptAppend("printf changed > './example/그림.png'")
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: InputScanner.scan(input), preset: preset)) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(secondPass)
        XCTAssertEqual(try Data(contentsOf: input.appendingPathComponent(image)), Data("changed".utf8))
        try checkFiles()
    }
}
