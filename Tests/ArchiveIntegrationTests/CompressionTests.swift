import Foundation
import Darwin
import XCTest
import KkukTestSupport
@testable import KkukCore

// Progress callbacks cannot throw. Report setup failures at the test's call site.
func writeFixture(_ data: Data, to url: URL, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNoThrow(try data.write(to: url), file: file, line: line)
}

final class CompressionTests: XCTestCase {
    func listedPaths(_ text: String) -> Set<String> {
        var parser = ArchivePathParser()
        parser.consume(Data(text.utf8))
        return parser.finish()
    }
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws {
        if let root { try FileManager.default.removeItem(at: root) }
    }
    func fixture() throws -> URL {
        let folder = root.appendingPathComponent("-@ 한글 [프로젝트]*")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("빈 폴더"), withIntermediateDirectories: true)
        try Data(String(repeating: "작은 파일을 꾹 압축합니다.\n", count: 4000).utf8).write(to: folder.appendingPathComponent("한글 공백.txt"))
        try Data("literal wildcard".utf8).write(to: folder.appendingPathComponent("@file[*].txt"))
        try Data().write(to: folder.appendingPathComponent(".hidden"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("shortcut").path,
                                                  withDestinationPath: "한글 공백.txt")
        return folder
    }
    func preset(_ snapshot: InputSnapshot) -> CompressionPreset {
        CompressionPreset.select(inputBytes: snapshot.totalBytes, memoryBudgetBytes: MemoryBudget.current())
    }
    func testTopLevelSymbolicLinksKeepSelectionAndArchiveLinkTargets() throws {
        let target = root.appendingPathComponent("target")
        let selected = root.appendingPathComponent("selected")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        try Data("Do not follow target contents".utf8).write(to: target.appendingPathComponent("data.txt"))
        let executable = try requireEngineURL()
        for (name, destination) in [("file-link", "../target/data.txt"), ("folder-link", "../target"), ("broken-link", "missing")] {
            let link = selected.appendingPathComponent(name)
            try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: destination)
            let snapshot = try InputScanner.scan(link)
            XCTAssertEqual(snapshot.entries.count, 1)
            XCTAssertEqual(snapshot.entries.first?.linkTarget, destination)
            XCTAssertFalse(snapshot.isDirectory)
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            XCTAssertEqual(result.url.lastPathComponent, name + ".7z")
            XCTAssertEqual(result.url.deletingLastPathComponent().resolvingSymlinksInPath().path,
                           selected.resolvingSymlinksInPath().path)
            let listing = try ProcessRunner().runCaptured(executable: executable, arguments: ["l", "-slt", "-ba", "--", result.url.path])
            XCTAssertTrue(listing.contains("Attributes = A l"))
            XCTAssertEqual(listedPaths(listing), [name])
            let storedTarget = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-so", "--", result.url.path, name])
            XCTAssertEqual(storedTarget, destination)
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), destination)
        }
    }
    func testFinderIconCarriageReturnArchivesWithoutRenamingOrSkipping() throws {
        let folder = root.appendingPathComponent("custom-icon")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let icon = folder.appendingPathComponent("Icon\r")
        let regular = folder.appendingPathComponent("normal.txt")
        try Data("icon data".utf8).write(to: icon)
        try Data("normal data".utf8).write(to: regular)
        let executable = try requireEngineURL()
        for (index, inputs) in [[folder], [icon], [icon, regular]].enumerated() {
            let snapshot = try InputScanner.scanInputs(inputs)
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            if inputs == [icon] {
                XCTAssertEqual(result.url.lastPathComponent, "Icon.7z")
                XCTAssertNoThrow(try InputScanner.scan(result.url))
            }
            let output = root.appendingPathComponent("icon-restored-\(index)")
            _ = try ProcessRunner().runCaptured(executable: executable,
                arguments: ["x", "-y", "-o\(output.path)", "--", result.url.path])
            let restored = index == 0 ? output.appendingPathComponent(folder.lastPathComponent) : output
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("Icon\r")), Data("icon data".utf8))
            if index != 1 {
                XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("normal.txt")), Data("normal data".utf8))
            }
        }
        XCTAssertEqual(try Data(contentsOf: icon), Data("icon data".utf8))
    }
    func testOnDiskUnicodeNamesWithIconAndSocketArchiveLiterally() throws {
        // POSIX calls create NFC names verbatim; URL filesystem conversion can use NFD.
        let name = "-@ 한글 [폴더]*".precomposedStringWithCanonicalMapping
        // Keep the Unix-domain socket path below sockaddr_un.sun_path's limit.
        let parent = URL(fileURLWithPath: "/private/tmp/ku-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let rawPath = parent.path + "/" + name
        XCTAssertEqual(Darwin.mkdir(rawPath, 0o700), 0)
        let folder = URL(fileURLWithPath: rawPath)
        let fileName = "문서 😀.txt".precomposedStringWithCanonicalMapping
        let fd = Darwin.open(rawPath + "/" + fileName, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let bytes = Data("literal Unicode payload".utf8)
        try handle.write(contentsOf: bytes)
        try handle.close()
        let icon = folder.appendingPathComponent("Icon\r")
        try Data("icon".utf8).write(to: icon)
        let socket = try bindSocket(at: folder.appendingPathComponent("endpoint.sock"))
        defer { Darwin.close(socket) }
        let executable = try requireEngineURL()
        for (index, inputs) in [[folder], [icon, folder.appendingPathComponent(fileName)]].enumerated() {
            let snapshot = try InputScanner.scanInputs(inputs)
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            let output = root.appendingPathComponent("literal-restored-\(index)")
            _ = try ProcessRunner().runCaptured(executable: executable,
                arguments: ["x", "-spd", "-y", "-o\(output.path)", "--", result.url.path])
            let restored = index == 0 ? output.appendingPathComponent(name) : output
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(fileName)), bytes)
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent("Icon\r")), Data("icon".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: restored.appendingPathComponent("endpoint.sock").path))
        }
    }

    func testActualArchiveVerificationAndExtraction() throws {
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let executable = try requireEngineURL()
        let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        XCTAssertEqual(result.url.deletingLastPathComponent(), folder.deletingLastPathComponent())
        XCTAssertEqual(result.url.lastPathComponent, folder.lastPathComponent + ".7z")
        XCTAssertFalse(result.url.hasDirectoryPath)
        XCTAssertGreaterThan(result.archiveBytes, 0)
        XCTAssertLessThan(result.archiveBytes, result.originalBytes)
        XCTAssertEqual(try InputScanner.scan(folder).entries, snapshot.entries)
        let extracted = root.appendingPathComponent("extracted")
        _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(extracted.path)", "--", result.url.path])
        let restored = extracted.appendingPathComponent(folder.lastPathComponent)
        for name in ["한글 공백.txt", "@file[*].txt", ".hidden"] {
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), try Data(contentsOf: folder.appendingPathComponent(name)))
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("shortcut").path), "한글 공백.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.appendingPathComponent("빈 폴더").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testSingleFilesArchiveAndRestoreWithoutParentFolder() throws {
        let executable = try requireEngineURL()
        for (index, name) in ["-@ 한글 [문서]*.txt", ".hidden", "empty.bin"].enumerated() {
            let input = root.appendingPathComponent(name)
            let bytes = index == 2 ? Data() : Data(String(repeating: "단일 파일 압축\n", count: 1000).utf8)
            try bytes.write(to: input)
            let snapshot = try InputScanner.scan(input)
            XCTAssertFalse(snapshot.isDirectory)
            XCTAssertEqual(snapshot.fileCount, 1)
            XCTAssertEqual(snapshot.totalBytes, UInt64(bytes.count))
            XCTAssertEqual(snapshot.archivePaths, [name])
            let output = root.appendingPathComponent(name + ".7z")
            _ = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            let restored = root.appendingPathComponent("restored-\(index)")
            _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(restored.path)", "--", output.path])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: restored.path), [name])
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), bytes)
            XCTAssertEqual(try Data(contentsOf: input), bytes)
        }
    }

    func testMultipleSelectionArchivesOnlySelectedItemsAndNumbersCollisions() throws {
        // Unix-domain socket paths have a much smaller limit than file paths.
        try FileManager.default.removeItem(at: root)
        root = URL(fileURLWithPath: "/private/tmp/km-" + UUID().uuidString.prefix(8))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let folder = try fixture()
        let a = root.appendingPathComponent("-@ first [*].txt")
        let b = root.appendingPathComponent("unselected.txt")
        try Data("selected".utf8).write(to: a)
        try Data("not selected".utf8).write(to: b)
        let socketPath = folder.appendingPathComponent("live.sock")
        let socket = try bindSocket(at: socketPath)
        defer { close(socket) }
        let snapshot = try InputScanner.scanInputs([a, folder, a])
        XCTAssertEqual(snapshot.excludedPaths, [folder.lastPathComponent + "/live.sock"])
        XCTAssertEqual(snapshot.inputs.count, 2)
        XCTAssertFalse(snapshot.archivePaths.contains("unselected.txt"))
        let executable = try requireEngineURL()
        for number in 1...2 {
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            XCTAssertEqual(result.url.lastPathComponent, root.lastPathComponent + (number == 1 ? "" : " (2)") + ".7z")
            let listing = try ProcessRunner().runCaptured(executable: executable, arguments: ["l", "-slt", "-ba", "--", result.url.path])
            XCTAssertEqual(listedPaths(listing), snapshot.archivePaths)
            let output = root.appendingPathComponent("restored-\(number)")
            try ProcessRunner().run(executable: executable, arguments: ["x", "-o" + output.path, "--", result.url.path])
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent(a.lastPathComponent)), Data("selected".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("unselected.txt").path))
        }
    }
    func testAutomaticDestinationNumbersCollisionsAndCommitRace() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent("메모.txt")
        try Data("original".utf8).write(to: input)
        let base = root.appendingPathComponent("메모.txt.7z")
        let second = root.appendingPathComponent("메모.txt (2).7z")
        let third = root.appendingPathComponent("메모.txt (3).7z")
        let existing = Data("keep existing".utf8)
        try existing.write(to: base)
        try FileManager.default.createSymbolicLink(atPath: second.path, withDestinationPath: "missing")
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { writeFixture(existing, to: third) }
        }
        XCTAssertEqual(result.url, root.appendingPathComponent("메모.txt (4).7z"))
        XCTAssertEqual(try Data(contentsOf: base), existing)
        XCTAssertEqual(try Data(contentsOf: third), existing)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: second.path), "missing")
        XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
    }
    func testLongNamesArchiveAndRestoreWithoutChangingSourceNames() throws {
        let names = [String(repeating: "a", count: 251) + ".txt",
                     String(repeating: "꾹", count: 83) + ".txt",
                     String(repeating: "📦", count: 62) + ".txt"]
        let executable = try requireEngineURL()
        for (index, name) in names.enumerated() {
            let input = root.appendingPathComponent(name)
            let data = Data("long name fixture".utf8)
            try data.write(to: input)
            let snapshot = try InputScanner.scan(input)
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            let limit = Int(pathconf(root.path, _PC_NAME_MAX))
            XCTAssertLessThanOrEqual(result.url.lastPathComponent.utf8.count, limit)
            XCTAssertTrue(result.url.lastPathComponent.hasSuffix(".7z"))
            XCTAssertFalse(result.url.lastPathComponent.contains("\u{FFFD}"))
            let restored = root.appendingPathComponent("long-restored-\(index)")
            _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: restored.path), [name])
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), data)
            XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        }
    }

    func testLongNameCollisionsAndCommitRacePreserveExistingEntries() throws {
        let engine = try requireEngineURL()
        let input = root.appendingPathComponent(String(repeating: "a", count: 251) + ".txt")
        try Data("source".utf8).write(to: input)
        let first = root.appendingPathComponent(String(repeating: "a", count: 251) + ".7z")
        let second = root.appendingPathComponent(String(repeating: "a", count: 248) + " (2).7z")
        let third = root.appendingPathComponent(String(repeating: "a", count: 248) + " (3).7z")
        let tenth = root.appendingPathComponent(String(repeating: "a", count: 247) + " (10).7z")
        let existing = Data("preserve".utf8)
        try existing.write(to: first)
        try FileManager.default.createSymbolicLink(atPath: second.path, withDestinationPath: "missing")
        for number in 4...9 {
            try existing.write(to: root.appendingPathComponent(String(repeating: "a", count: 248) + " (\(number)).7z"))
        }
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: engine).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents {
                writeFixture(existing, to: third)
                writeFixture(existing, to: tenth)
            }
        }
        XCTAssertEqual(result.url.lastPathComponent, String(repeating: "a", count: 247) + " (11).7z")
        XCTAssertEqual(try Data(contentsOf: first), existing)
        XCTAssertEqual(try Data(contentsOf: third), existing)
        XCTAssertEqual(try Data(contentsOf: tenth), existing)
        for number in 4...9 {
            XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent(String(repeating: "a", count: 248) + " (\(number)).7z")), existing)
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: second.path), "missing")
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
}

// Full output collection is a test utility; the app always streams bounded output.
extension ProcessRunner {
    func runCaptured(executable: URL, arguments: [String], directory: URL? = nil,
                     output: (String) -> Void = { _ in }) throws -> String {
        var transcript = Data()
        try run(executable: executable, arguments: arguments, directory: directory) { chunk in
            transcript.append(chunk)
            output(String(decoding: chunk, as: UTF8.self))
        }
        return String(decoding: transcript, as: UTF8.self)
    }
}
