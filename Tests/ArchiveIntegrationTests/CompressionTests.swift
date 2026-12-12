import Foundation
import Darwin
import XCTest
@testable import KkukCore

final class CompressionTests: XCTestCase {
    private func listedPaths(_ text: String, lineEnding: ArchivePathParser.LineEnding = .lf) -> Set<String> {
        var parser = ArchivePathParser(lineEnding: lineEnding)
        parser.consume(Data(text.utf8))
        return parser.finish()
    }
    var root: URL!
    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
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
    func engine() throws -> URL {
        let path = ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"] ?? "/opt/homebrew/bin/7zz"
        guard FileManager.default.isExecutableFile(atPath: path) else { throw XCTSkip("7zz unavailable") }
        return URL(fileURLWithPath: path)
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
        let executable = try engine()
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
        let executable = try engine()
        for (index, inputs) in [[folder], [icon], [icon, regular]].enumerated() {
            let snapshot = try InputScanner.scanInputs(inputs)
            let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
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
        let executable = try engine()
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
    func testFinderIconSocketIsRejectedBeforeExclusion() throws {
        let folder = URL(fileURLWithPath: "/private/tmp/kkuk-icon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let socket = try bindSocket(at: folder.appendingPathComponent("Icon\r"))
        defer { Darwin.close(socket) }
        try Data("keep".utf8).write(to: folder.appendingPathComponent("Icon"))
        XCTAssertThrowsError(try InputScanner.scan(folder)) {
            guard case KkukError.unsupportedFileName = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("Icon")), Data("keep".utf8))
    }
    func testOtherLineBreakNamesRemainRejected() throws {
        for name in ["other\r", "Icon\n", "prefix\rIcon\r"] {
            let input = root.appendingPathComponent(name)
            try Data().write(to: input)
            XCTAssertThrowsError(try InputScanner.scan(input)) {
                guard case KkukError.unsupportedFileName = $0 else { return XCTFail("Unexpected error: \($0)") }
            }
        }
        let directory = root.appendingPathComponent("Icon\r")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        XCTAssertThrowsError(try InputScanner.scan(directory))
    }
    func testPathParserPreservesFinderIconCarriageReturnAcrossByteSplits() {
        for lineEnding in [ArchivePathParser.LineEnding.lf, .crlf] {
            let newline = lineEnding == .lf ? "\n" : "\r\n"
            let names = ["folder/Icon\r", "Icon", "마지막/Icon\r"]
            let listing = names.map { "Path = \($0)\(newline)Size = 1\(newline)\(newline)" }.joined()
            var parser = ArchivePathParser(lineEnding: lineEnding)
            for byte in listing.utf8 { parser.consume(Data([byte])) }
            XCTAssertEqual(parser.finish(), Set(names))
        }
    }
    func testPresetBoundariesAndMemoryReduction() {
        let mib: UInt64 = 1_048_576
        let ample: UInt64 = 32 * 1024 * mib
        XCTAssertEqual(CompressionPreset.select(inputBytes: 256 * mib, memoryBudgetBytes: ample).dictionaryMiB, 64)
        XCTAssertEqual(CompressionPreset.select(inputBytes: 256 * mib + 1, memoryBudgetBytes: ample).dictionaryMiB, 128)
        XCTAssertEqual(CompressionPreset.select(inputBytes: 20 * 1024 * mib, memoryBudgetBytes: ample).dictionaryMiB, 1024)
        let limited = CompressionPreset.select(inputBytes: 20 * 1024 * mib, memoryBudgetBytes: 4 * 1024 * mib)
        XCTAssertEqual(limited.dictionaryMiB, 256)
        XCTAssertLessThanOrEqual(limited.estimatedMemoryBytes, 4 * 1024 * mib)
    }
    func testScannerIncludesHiddenAndEmptyFoldersWithoutFollowingLinks() throws {
        let folder = try fixture()
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("do not traverse this".utf8).write(to: outside.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("outside-link").path, withDestinationPath: "../outside")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.fileCount, 5)
        XCTAssertEqual(snapshot.entries.count, 7)
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/.hidden"), "\(snapshot.archivePaths.sorted())")
        XCTAssertFalse(snapshot.archivePaths.contains { $0.hasSuffix("secret.txt") })
        XCTAssertEqual(snapshot.entries.first { $0.path.hasSuffix("outside-link") }?.linkTarget, "../outside")
    }
    func testActualArchiveVerificationAndExtraction() throws {
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let output = snapshot.input.appendingPathExtension("7z")
        let executable = try engine()
        let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        XCTAssertGreaterThan(result.archiveBytes, 0)
        XCTAssertLessThan(result.archiveBytes, result.originalBytes)
        XCTAssertEqual(try InputScanner.scan(folder).entries, snapshot.entries)
        let extracted = root.appendingPathComponent("extracted")
        _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(extracted.path)", "--", output.path])
        let restored = extracted.appendingPathComponent(folder.lastPathComponent)
        for name in ["한글 공백.txt", "@file[*].txt", ".hidden"] {
            XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(name)), try Data(contentsOf: folder.appendingPathComponent(name)))
        }
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: restored.appendingPathComponent("shortcut").path), "한글 공백.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: restored.appendingPathComponent("빈 폴더").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testRejectsMissingInputAndSystemRoot() throws {
        XCTAssertThrowsError(try InputScanner.scan(root.appendingPathComponent("missing"))) {
            guard case KkukError.inputMissing = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
        XCTAssertThrowsError(try InputScanner.scan(URL(fileURLWithPath: "/"))) {
            guard case KkukError.systemRoot = $0 else { return XCTFail("Unexpected error: \($0)") }
        }
    }
    func testRejectsSourceChangesAndCleansTemporaryFiles() throws {
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let job = ArchiveJob(engine: try engine())
        let output = snapshot.input.appendingPathExtension("7z")
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { try! Data("new".utf8).write(to: folder.appendingPathComponent("added.txt")) }
        }) { XCTAssertTrue($0.localizedDescription.contains("원본 파일이나 폴더가 변경"), $0.localizedDescription) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testCancellationCleansOwnedTemporaryDirectory() throws {
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let destination = snapshot.input.appendingPathExtension("7z")
        let job = ArchiveJob(engine: try engine())
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing { job.cancel() }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Expected cancellation, got \(error)") }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testRunningProcessCancellation() throws {
        let runner = ProcessRunner()
        let completed = expectation(description: "subprocess cancelled")
        DispatchQueue.global().async {
            do {
                _ = try runner.runCaptured(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["30"])
                XCTFail("Should have cancelled")
            } catch {
                guard case KkukError.cancelled = error else { XCTFail("Expected cancellation: \(error)"); completed.fulfill(); return }
            }
            completed.fulfill()
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { runner.cancel() }
        wait(for: [completed], timeout: 5)
    }
    func testUnresponsiveEngineCancellationForcesExitAndCleansArchive() throws {
        let input = root.appendingPathComponent("original.txt")
        let bytes = Data("source must remain unchanged".utf8)
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let fakeEngine = root.appendingPathComponent("unresponsive-engine")
        let script = """
        #!/bin/sh
        for argument do
            case "$argument" in
                */result.7z) printf 'partial archive' > "$argument" ;;
            esac
        done
        trap '' INT TERM
        printf ' 10%%\n'
        exec /bin/sleep 12
        """
        try Data(script.utf8).write(to: fakeEngine)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeEngine.path)
        let job = ArchiveJob(engine: fakeEngine)
        let destination = snapshot.input.appendingPathExtension("7z")
        let clock = ContinuousClock()
        var cancellationStarted: ContinuousClock.Instant?
        var cancelledAfterLaunch = false
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, progress in
            if stage == .compressing, (progress ?? 0) > 0, !cancelledAfterLaunch {
                cancelledAfterLaunch = true
                cancellationStarted = clock.now
                job.cancel()
                job.cancel()
            }
        }) { error in
            guard case KkukError.cancelled = error else { return XCTFail("Expected cancellation: \(error)") }
        }
        XCTAssertTrue(cancelledAfterLaunch)
        // Measure cancellation escalation, excluding process startup and wall-clock changes.
        let cancellationTime = try XCTUnwrap(cancellationStarted).duration(to: clock.now)
        XCTAssertGreaterThanOrEqual(cancellationTime, .milliseconds(3500))
        XCTAssertLessThan(cancellationTime, .seconds(7))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testSingleFilesArchiveAndRestoreWithoutParentFolder() throws {
        let executable = try engine()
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
    func testSingleFileMutationRejectsResultAndCleansTemporaryFiles() throws {
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = root.appendingPathComponent("source.txt.7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { try! Data("changed contents".utf8).write(to: input) }
        }) { XCTAssertTrue($0.localizedDescription.contains("원본 파일이나 폴더가 변경")) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testCancellationDuringVerificationCleansResult() throws {
        let snapshot = try InputScanner.scan(fixture())
        let output = snapshot.input.appendingPathExtension("7z")
        let job = ArchiveJob(engine: try engine())
        XCTAssertThrowsError(try job.executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .verifying { job.cancel() }
        }) { guard case KkukError.cancelled = $0 else { return XCTFail("\($0)") } }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testUnreadableInputAndUnwritableOutputPreserveSource() throws {
        let input = root.appendingPathComponent("protected.bin")
        let bytes = Data("original".utf8)
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = snapshot.input.appendingPathExtension("7z")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: input.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path) }
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        let lockedInput = locked.appendingPathComponent(input.lastPathComponent)
        try bytes.write(to: lockedInput)
        let lockedSnapshot = try InputScanner.scan(lockedInput)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: lockedSnapshot, preset: preset(lockedSnapshot)))
        XCTAssertFalse(FileManager.default.fileExists(atPath: lockedInput.appendingPathExtension("7z").path))
        XCTAssertEqual(try Data(contentsOf: lockedInput), bytes)
        XCTAssertEqual(try Data(contentsOf: input), bytes)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testEngineFailureAndMissingEngineLeaveNoArchive() throws {
        let snapshot = try InputScanner.scan(fixture())
        for executable in [URL(fileURLWithPath: "/usr/bin/false"), root.appendingPathComponent("missing-engine")] {
            let output = snapshot.input.appendingPathExtension("7z")
            XCTAssertThrowsError(try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
                if executable.lastPathComponent == "false" {
                    guard case KkukError.engineFailed(status: 1, details: _) = error else { return XCTFail("Unexpected error: \(error)") }
                } else {
                    guard case KkukError.engineUnavailable = error else { return XCTFail("Unexpected error: \(error)") }
                }
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
        }
    }
    func testFullTestVolumeCleansTemporaryArchive() throws {
        guard let path = ProcessInfo.processInfo.environment["KKUK_QA_VOLUME"] else { throw XCTSkip("isolated test volume required") }
        let volume = URL(fileURLWithPath: path)
        let input = volume.appendingPathComponent("kkuk-qa-" + UUID().uuidString + ".bin")
        defer { try? FileManager.default.removeItem(at: input) }
        var bytes = Data(count: 32 * 1_048_576)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        try bytes.write(to: input)
        let snapshot = try InputScanner.scan(input)
        let output = input.appendingPathExtension("7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
            XCTAssertTrue(error.localizedDescription.lowercased().contains("space"), error.localizedDescription)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: volume.path).contains { $0.hasPrefix(".kkuk-") })
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: input.path)[.size] as? NSNumber, NSNumber(value: snapshot.totalBytes))
        XCTAssertEqual(try Data(contentsOf: input), bytes)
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
        let executable = try engine()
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
    func testMultipleSelectionRejectsDifferentFoldersAndEmptySelection() throws {
        let a = root.appendingPathComponent("a")
        let other = root.appendingPathComponent("other")
        try Data().write(to: a)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        let b = other.appendingPathComponent("b")
        try Data().write(to: b)
        XCTAssertThrowsError(try InputScanner.scanInputs([a,b])) { error in
            guard case KkukError.differentInputLocations = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertThrowsError(try InputScanner.scanInputs([]))
    }

    private func socketFixture(_ name: String = "fsmonitor--daemon.ipc") throws -> (URL, Int32) {
        let folder = URL(fileURLWithPath: "/private/tmp/ks-" + UUID().uuidString.prefix(8) + "/project [*]")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
        do { return (folder, try bindSocket(at: folder.appendingPathComponent(".git/" + name))) }
        catch {
            try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
            throw error
        }
    }
    private func bindSocket(at url: URL) throws -> Int32 {
        let descriptor = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(url.path.utf8) + [0]
        precondition(bytes.count <= MemoryLayout.size(ofValue: address.sun_path))
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in buffer.copyBytes(from: bytes) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0 else {
            let error = errno; Darwin.close(descriptor)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(error))
        }
        return descriptor
    }
    func testThousandsOfSocketsUseListFileAndPreserveLiteralNames() throws {
        let parent = URL(fileURLWithPath: "/private/tmp/ks-" + UUID().uuidString.prefix(8))
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent(" 한글 [*] \"묶음\" ")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<6000 {
            let name = index == 0 ? " 소켓\"[*]? " : "socket-\(index)"
            let descriptor = try bindSocket(at: folder.appendingPathComponent(name))
            Darwin.close(descriptor)
        }
        let filename = " regular\"[*]?.sock "
        let bytes = Data("keep the regular file".utf8)
        try bytes.write(to: folder.appendingPathComponent(filename))
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths.count, 6000)
        let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, progress in
            if stage == .compressing, progress == 0 {
                do {
                    let temp = try FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil).first { $0.lastPathComponent.hasPrefix(".kkuk-") }
                    let list = try XCTUnwrap(temp).appendingPathComponent("excluded-paths.txt")
                    XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: list.path)[.posixPermissions] as! NSNumber).intValue, 0o600)
                    XCTAssertFalse(try self.hasACLEntries(list))
                } catch { XCTFail("Could not inspect exclusion list: \(error)") }
            }
        }
        let restored = parent.appendingPathComponent("restored")
        _ = try ProcessRunner().runCaptured(executable: engine(), arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(folder.lastPathComponent).appendingPathComponent(filename)), bytes)
        XCTAssertEqual(try InputScanner.scan(folder).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: parent.path).contains { $0.hasPrefix(".kkuk-") })
    }
    func testEngineEnvironmentDoesNotInheritAppVariables() throws {
        let keys = ["KKUK_REVIEW_SECRET", "PYTHONPATH", "DYLD_LIBRARY_PATH", "PATH"]
        let previous = Dictionary(uniqueKeysWithValues: keys.map { ($0, getenv($0).map { String(cString: $0) }) })
        defer {
            for key in keys {
                if let value = previous[key] ?? nil { setenv(key, value, 1) }
                else { unsetenv(key) }
            }
        }
        for key in keys { setenv(key, "kkuk-harmless-review-marker", 1) }
        let output = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: [])
        XCTAssertFalse(output.contains("kkuk-harmless-review-marker"))
        let lines = Set(output.split(separator: "\n").map(String.init))
        XCTAssertEqual(lines.count, 5)
        XCTAssertTrue(lines.contains("LC_ALL=en_US.UTF-8"))
        XCTAssertTrue(lines.contains("LANG=en_US.UTF-8"))
        XCTAssertTrue(lines.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        XCTAssertTrue(lines.contains("HOME=" + NSHomeDirectory()))
        XCTAssertTrue(lines.contains("TMPDIR=" + FileManager.default.temporaryDirectory.path))
    }
    func testGitFsmonitorSocketExcludedAndExternalLinkPreserved() throws {
        let (folder, descriptor) = try socketFixture()
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try Data("tracked data".utf8).write(to: folder.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("external-link").path, withDestinationPath: "/private/tmp/external-agent")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths, [folder.lastPathComponent + "/.git/fsmonitor--daemon.ipc"])
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/external-link"))
        let output = snapshot.input.appendingPathExtension("7z")
        _ = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        let listing = try ProcessRunner().runCaptured(executable: engine(), arguments: ["l", "-slt", "-ba", output.path])
        XCTAssertEqual(listedPaths(listing), snapshot.archivePaths)
        XCTAssertFalse(listing.contains("Path = " + snapshot.excludedPaths[0]))
    }
    func testFsmonitorNamedRegularFileIsKept() throws {
        let folder = root.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try Data("regular file must be kept".utf8).write(to: folder.appendingPathComponent(".git/fsmonitor--daemon.ipc"))
        let snapshot = try InputScanner.scan(folder)
        XCTAssertTrue(snapshot.excludedPaths.isEmpty)
        XCTAssertTrue(snapshot.archivePaths.contains("project/.git/fsmonitor--daemon.ipc"))
        _ = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
    }
    func testDirectSocketInputIsRejected() throws {
        let socketURL = URL(fileURLWithPath: "/private/tmp/kkuk-\(UUID().uuidString).sock")
        let descriptor = try bindSocket(at: socketURL)
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: socketURL) }
        XCTAssertThrowsError(try InputScanner.scan(socketURL)) { error in
            guard case KkukError.unsupportedInput = error else {
                return XCTFail("Expected unsupported input, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.appendingPathExtension("7z").path))
    }

    func testOtherSocketsAreExcludedByType() throws {
        let (folder, descriptor) = try socketFixture("other.sock")
        defer { Darwin.close(descriptor); try? FileManager.default.removeItem(at: folder.deletingLastPathComponent()) }
        try Data("regular file".utf8).write(to: folder.appendingPathComponent("regular.sock"))
        try FileManager.default.createSymbolicLink(atPath: folder.appendingPathComponent("link.sock").path, withDestinationPath: ".git/other.sock")
        let snapshot = try InputScanner.scan(folder)
        XCTAssertEqual(snapshot.excludedPaths, [folder.lastPathComponent + "/.git/other.sock"])
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/regular.sock"))
        XCTAssertTrue(snapshot.archivePaths.contains(folder.lastPathComponent + "/link.sock"))
        let output = snapshot.input.appendingPathExtension("7z")
        _ = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        let listing = try ProcessRunner().runCaptured(executable: engine(), arguments: ["l", "-slt", "-ba", output.path])
        XCTAssertEqual(listedPaths(listing), snapshot.archivePaths)
    }

    func testAutomaticDestinationNumbersCollisionsAndCommitRace() throws {
        let input = root.appendingPathComponent("메모.txt")
        try Data("original".utf8).write(to: input)
        let base = root.appendingPathComponent("메모.txt.7z")
        let second = root.appendingPathComponent("메모.txt (2).7z")
        let third = root.appendingPathComponent("메모.txt (3).7z")
        let existing = Data("keep existing".utf8)
        try existing.write(to: base)
        try FileManager.default.createSymbolicLink(atPath: second.path, withDestinationPath: "missing")
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents { try! existing.write(to: third) }
        }
        XCTAssertEqual(result.url, root.appendingPathComponent("메모.txt (4).7z"))
        XCTAssertEqual(try Data(contentsOf: base), existing)
        XCTAssertEqual(try Data(contentsOf: third), existing)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: second.path), "missing")
        XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
    }
    func testAutomaticFolderDestinationIsBesideSource() throws {
        let folder = try fixture()
        let snapshot = try InputScanner.scan(folder)
        let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        XCTAssertEqual(result.url, folder.appendingPathExtension("7z"))
        XCTAssertEqual(result.url.deletingLastPathComponent(), folder.deletingLastPathComponent())
    }

    func testSameSizeContentChangeWithRestoredModificationTimeRejectsArchive() throws {
        let input = root.appendingPathComponent("restored-mtime.txt")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("AAAAAAAA".utf8).write(to: input)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let output = snapshot.input.appendingPathExtension("7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents {
                try! Data("BBBBBBBB".utf8).write(to: input)
                try! FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
            }
        }) { XCTAssertTrue($0.localizedDescription.contains("원본 파일이나 폴더가 변경"), $0.localizedDescription) }
        let current = try InputScanner.scan(input)
        XCTAssertEqual(current.totalBytes, snapshot.totalBytes)
        XCTAssertEqual(current.entries[0].modified, snapshot.entries[0].modified)
        XCTAssertEqual(current.entries[0].fileID, snapshot.entries[0].fileID)
        XCTAssertNotEqual(current.entries, snapshot.entries)
        XCTAssertEqual(try Data(contentsOf: input), Data("BBBBBBBB".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testFileReplacementWithSameSizeAndModificationTimeRejectsArchive() throws {
        let input = root.appendingPathComponent("replaced.txt")
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try Data("AAAAAAAA".utf8).write(to: input)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let output = snapshot.input.appendingPathExtension("7z")
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents {
                try! Data("BBBBBBBB".utf8).write(to: input, options: .atomic)
                try! FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: input.path)
            }
        }) { XCTAssertTrue($0.localizedDescription.contains("원본 파일이나 폴더가 변경"), $0.localizedDescription) }
        let current = try InputScanner.scan(input)
        XCTAssertEqual(current.totalBytes, snapshot.totalBytes)
        XCTAssertEqual(current.entries[0].modified, snapshot.entries[0].modified)
        XCTAssertNotEqual(current.entries[0].fileID, snapshot.entries[0].fileID)
        XCTAssertEqual(try Data(contentsOf: input), Data("BBBBBBBB".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testListedPathsPreservesUnicodeSeparatorsWithLFAndCRLF() {
        let names = ["line\u{2028}name.txt", "paragraph\u{2029}name.txt", "next\u{0085}line.txt", "vertical\u{000B}tab.txt", "form\u{000C}feed.txt"]
        for newline in ["\n", "\r\n"] {
            let listing = names.map { "Path = \($0)\(newline)Size = 4\(newline)\(newline)" }.joined()
            XCTAssertEqual(listedPaths(listing, lineEnding: newline == "\n" ? .lf : .crlf), Set(names))
        }
    }

    func testUnicodeSeparatorNamesArchiveAndRestore() throws {
        let folder = root.appendingPathComponent("root\u{2028}folder")
        let emptyName = "empty\u{2029}folder"
        try FileManager.default.createDirectory(at: folder.appendingPathComponent(emptyName), withIntermediateDirectories: true)
        let names = ["line\u{2028}name.txt", "paragraph\u{2029}name.txt", "next\u{0085}line.txt", "vertical\u{000B}tab.txt", "form\u{000C}feed.txt"]
        for name in names { try Data(name.utf8).write(to: folder.appendingPathComponent(name)) }
        let snapshot = try InputScanner.scan(folder)
        let executable = try engine()
        let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
        let restored = root.appendingPathComponent("unicode-restored")
        _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
        let restoredFolder = restored.appendingPathComponent(folder.lastPathComponent)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: restoredFolder.path)), Set(names + [emptyName]))
        for name in names {
            XCTAssertEqual(try Data(contentsOf: restoredFolder.appendingPathComponent(name)), Data(name.utf8))
        }
        XCTAssertEqual(try InputScanner.scan(folder).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    func testLongNamesArchiveAndRestoreWithoutChangingSourceNames() throws {
        let names = [String(repeating: "a", count: 251) + ".txt",
                     String(repeating: "꾹", count: 83) + ".txt",
                     String(repeating: "📦", count: 62) + ".txt"]
        let executable = try engine()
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
        let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .checkingContents {
                try! existing.write(to: third)
                try! existing.write(to: tenth)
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

    func testProgressParserHandlesSplitTokensAndIgnoresUnrelatedNumbers() {
        var parser = CompressionProgressParser()
        XCTAssertNil(parser.consume(Data("7-Zip 26.03 2026\n 5".utf8)))
        XCTAssertEqual(parser.consume(Data("0%".utf8)), 0.5)
        XCTAssertNil(parser.consume(Data("\u{0008} 10".utf8)))
        XCTAssertNil(parser.consume(Data("0".utf8)))
        XCTAssertEqual(parser.consume(Data("%".utf8)), 1)
        XCTAssertNil(parser.consume(Data("\n1234".utf8)))
        XCTAssertNil(parser.consume(Data("% name99%".utf8)))
        XCTAssertEqual(parser.consume(Data("\r 0%\u{0008} 7%".utf8)), 0.07)
    }

    func testPathParserPreservesByteSplitUnicodeNames() {
        let names = ["폴더/메모😀.txt", "folder/line\u{2028}separator", "last"]
        let listing = "Type = 7z\nPath = " + names.joined(separator: "\nSize = 1\nPath = ")
        var parser = ArchivePathParser()
        for byte in listing.utf8 { parser.consume(Data([byte])) }
        XCTAssertEqual(parser.finish(), Set(names))
    }

    func testStreamedEngineOutputKeepsBoundedFailureDiagnostics() throws {
        var bytes = 0
        XCTAssertThrowsError(try ProcessRunner().run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/usr/bin/yes log | /usr/bin/head -c 2000000; printf diagnostic-tail; exit 2"]) { chunk in
                bytes += chunk.count
            }) { error in
                guard case KkukError.engineFailed(let status, let details) = error else {
                    return XCTFail("Unexpected error: \(error)")
                }
                XCTAssertEqual(status, 2)
                XCTAssertLessThanOrEqual(details.count, 1400)
                XCTAssertTrue(details.hasSuffix("diagnostic-tail"))
            }
        XCTAssertEqual(bytes, 2000015)
    }

    func testProcessOutputArrivesBeforeChildExit() throws {
        let marker = root.appendingPathComponent("progress-received")
        let script = """
        printf ' 10%%\n'
        attempts=0
        while [ ! -e "$1" ]; do
            attempts=$((attempts + 1))
            if [ "$attempts" -ge 50 ]; then exit 42; fi
            /bin/sleep 0.1
        done
        printf ' 20%%\n'
        """
        var parser = CompressionProgressParser()
        var received: [Double] = []
        let transcript = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", script, "progress-test", marker.path]) { chunk in
            if let value = parser.consume(Data(chunk.utf8)) {
                received.append(value)
                if value == 0.1 { try! Data().write(to: marker) }
            }
        }
        XCTAssertEqual(received, [0.1, 0.2])
        XCTAssertEqual(transcript, " 10%\n 20%\n")
    }

    private func hasACLEntries(_ url: URL) throws -> Bool {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }
        guard let acl = acl_get_fd(descriptor) else {
            let code = errno
            if code == ENOENT || code == ENOATTR || code == ENOTSUP { return false }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        var entry: acl_entry_t?
        return acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) == 0
    }

    func testArchiveIsPrivateBeforePublicationAndSourcePermissionsAreKept() throws {
        let input = root.appendingPathComponent("private.txt")
        let bytes = Data("private fixture".utf8)
        try bytes.write(to: input)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let executable = try engine()
        let result = try ArchiveJob(engine: executable).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing {
                let folders = try! FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".kkuk-") }
                XCTAssertEqual(folders.count, 1)
                for folder in folders {
                    XCTAssertEqual((try! FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as! NSNumber).intValue, 0o700)
                    XCTAssertFalse(try! self.hasACLEntries(folder))
                }
            }
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: result.url.path)[.posixPermissions] as! NSNumber).intValue, 0o600)
        XCTAssertFalse(try hasACLEntries(result.url))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: input.path)[.posixPermissions] as! NSNumber).intValue, 0o600)
        let restored = root.appendingPathComponent("private-restored")
        _ = try ProcessRunner().runCaptured(executable: executable, arguments: ["x", "-y", "-o\(restored.path)", "--", result.url.path])
        XCTAssertEqual(try Data(contentsOf: restored.appendingPathComponent(input.lastPathComponent)), bytes)
    }

    func testPrivateFolderAllowsOnlyTrustedUserWriteACLs() throws {
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        for user in [NSUserName(), "root"] {
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
                arguments: ["+a", "user:" + user + " allow add_file,delete_child", root.path])
            let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))
            XCTAssertGreaterThan(result.archiveBytes, 0)
            XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
        }
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
            arguments: ["+a", "user:nobody allow add_file,delete_child", root.path])
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
            guard case KkukError.unsafeDestination = error else { return XCTFail("Unexpected error: \(error)") }
        }
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
    }

    func testSharedWritePermissionsRejectDestinationBeforeEngineStarts() throws {
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        for acl in [false, true] {
            if acl {
                _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
                    arguments: ["+a", "everyone allow add_file,delete_child", root.path])
            } else {
                try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: root.path)
            }
            XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot))) { error in
                guard case KkukError.unsafeDestination = error else { return XCTFail("Unexpected error: \(error)") }
            }
            XCTAssertEqual(try Data(contentsOf: input), Data("original".utf8))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
            _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", root.path])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        }
    }

    func testMovedParentAbortsAndCleansThroughPinnedDirectory() throws {
        let input = root.appendingPathComponent("source.txt")
        try Data("original".utf8).write(to: input)
        let snapshot = try InputScanner.scan(input)
        let held = root.appendingPathExtension("held")
        var changed = false
        defer {
            if changed {
                try? FileManager.default.removeItem(at: root)
                try? FileManager.default.moveItem(at: held, to: root)
            }
        }
        XCTAssertThrowsError(try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .verifying {
                try! FileManager.default.moveItem(at: self.root, to: held)
                try! FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: false)
                try! Data("keep".utf8).write(to: self.root.appendingPathComponent("sentinel"))
                changed = true
            }
        }) { error in
            guard case KkukError.sourceChanged = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(changed)
        XCTAssertEqual(try Data(contentsOf: held.appendingPathComponent("source.txt")), Data("original".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), ["sentinel"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: held.path).contains { $0.hasPrefix(".kkuk-") || $0.hasSuffix(".7z") })
    }

    func testArchiveDoesNotInheritSharedDirectoryACL() throws {
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"),
            arguments: ["+a", "everyone allow read,readattr,readextattr,readsecurity,file_inherit,directory_inherit", root.path])
        XCTAssertTrue(try hasACLEntries(root))
        let input = root.appendingPathComponent("shared-parent.txt")
        try Data("private source".utf8).write(to: input)
        XCTAssertTrue(try hasACLEntries(input))
        _ = try ProcessRunner().runCaptured(executable: URL(fileURLWithPath: "/bin/chmod"), arguments: ["-N", input.path])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: input.path)
        let snapshot = try InputScanner.scan(input)
        let result = try ArchiveJob(engine: engine()).executeBesideInput(snapshot: snapshot, preset: preset(snapshot)) { stage, _ in
            if stage == .compressing {
                let folders = try! FileManager.default.contentsOfDirectory(at: self.root, includingPropertiesForKeys: nil).filter { $0.lastPathComponent.hasPrefix(".kkuk-") }
                for folder in folders { XCTAssertFalse(try! self.hasACLEntries(folder)) }
            }
        }
        XCTAssertEqual((try FileManager.default.attributesOfItem(atPath: result.url.path)[.posixPermissions] as! NSNumber).intValue, 0o600)
        XCTAssertFalse(try hasACLEntries(result.url))
        XCTAssertTrue(try hasACLEntries(root))
        XCTAssertFalse(try hasACLEntries(input))
        XCTAssertEqual(try InputScanner.scan(input).entries, snapshot.entries)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

}

// Full output collection is a test utility; the app always streams bounded output.
private extension ProcessRunner {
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
