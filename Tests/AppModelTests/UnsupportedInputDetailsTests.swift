import Foundation
import Darwin
import XCTest
import KkukFinderSession
import KkukTestSupport
@testable import KkukCore
@testable import Kkuk

final class UnsupportedInputDetailsTests: XCTestCase {
    var root: URL!
    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/kd-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }
    private func fifo(_ url: URL) throws {
        guard mkfifo(url.path, 0o600) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }
    private func nested(_ name: String, pipe: String) throws -> URL {
        let folder = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("cache"), withIntermediateDirectories: true)
        try fifo(folder.appendingPathComponent("cache/" + pipe))
        return folder
    }
    func testTopLevelFIFOAndSocketRemainUnsupportedSelections() throws {
        let pipe = root.appendingPathComponent("selected.pipe"); try fifo(pipe)
        let socketURL = root.appendingPathComponent("selected.sock"); let fd = try bindSocket(at: socketURL)
        defer { Darwin.close(fd) }
        for input in [pipe, socketURL] {
            XCTAssertThrowsError(try InputScanner.scan(input)) {
                guard case KkukError.unsupportedInput = $0 else { return XCTFail("Unexpected error: \($0)") }
                XCTAssertEqual(TaskPresentation.userFacingError($0), L10n.text("Choose a regular file or folder."))
                XCTAssertNil(TaskPresentation.unsupportedItemPath($0))
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.appendingPathExtension("7z").path))
        var metadata = stat(); XCTAssertEqual(lstat(pipe.path, &metadata), 0)
        XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
    }
    func testNestedFIFOsHaveDistinctRelativeDetailsButShortSharedSummary() throws {
        for (name, pipe) in [("contains-pipe", "events.pipe"), ("contains-other-pipe", "different.pipe")] {
            let folder = try nested(name, pipe: pipe)
            XCTAssertThrowsError(try InputScanner.scan(folder)) {
                guard case KkukError.unsupportedEntry(let path) = $0 else { return XCTFail("Unexpected error: \($0)") }
                XCTAssertEqual(path, name + "/cache/" + pipe)
                XCTAssertEqual(TaskPresentation.unsupportedItemPath($0), path)
                XCTAssertFalse(path.hasPrefix("/"))
                XCTAssertFalse(path.contains(self.root.path))
                XCTAssertEqual(TaskPresentation.userFacingError($0), L10n.text("This folder contains an unsupported item."))
            }
            var metadata = stat()
            XCTAssertEqual(lstat(folder.appendingPathComponent("cache/" + pipe).path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathExtension("7z").path))
        }
    }
    func testLineBreakDetailsPreserveOriginalNamesAndRejectUnsafePaths() {
        for ending in ["\r", "\n", "\r\n"] {
            let error = KkukError.unsupportedFileName("자료/첫\(ending)줄.txt")
            XCTAssertEqual(error.errorDescription, "지원하지 않는 이름 형식입니다.")
            XCTAssertEqual(TaskPresentation.unsupportedItemPath(error), "자료/첫\(ending)줄.txt")
        }
        for path in ["/private/first\r\nlast", "root/../bad\nname", "root/bad\r\nname\u{0}"] {
            XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.unsupportedFileName(path)))
        }
    }
    @MainActor func testLineBreakStopsManualAndFinderScansAndPreservesOriginals() async throws {
        let folder = root.appendingPathComponent("자료")
        let nested = folder.appendingPathComponent("2026")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let file = nested.appendingPathComponent("프로젝트\r\n최종본.txt")
        XCTAssertEqual(FinderCompressionRequest(inputs: [file]).title, "프로젝트\r\n최종본.txt")
        let existing = root.appendingPathComponent("자료.7z")
        let bytes = Data("first\r\nsecond".utf8)
        try bytes.write(to: file)
        try Data("keep".utf8).write(to: existing)
        let model = AppModel()
        let summary = L10n.text("Unsupported name format.")
        model.analyze(file)
        try await waitUntil { !model.busy }
        XCTAssertNil(model.snapshot)
        XCTAssertEqual(model.error, summary)
        XCTAssertEqual(model.errorRelativePath, "프로젝트\r\n최종본.txt")

        let finder = AppModel()
        XCTAssertTrue(finder.enqueueFinderInputs([folder]))
        try await waitUntil { !finder.busy && finder.failedFinderRequests.count == 1 }
        XCTAssertNil(finder.result)
        XCTAssertEqual(finder.error, summary)
        XCTAssertEqual(finder.errorRelativePath, "자료/2026/프로젝트\r\n최종본.txt")
        XCTAssertEqual(finder.failedFinderRequests.first?.relativePath, finder.errorRelativePath)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: root.path)), ["자료", "자료.7z"])
    }
    func testFileNamesAreLiteralTextIncludingFormattingCharacters() {
        let folder = root.appendingPathComponent("팀\t👩🏽‍💻")
        let name = "**초안** [열기](mailto:test@example.org) %@ %d <b>↵⇥.txt"
        let file = folder.appendingPathComponent(name)
        let request = FinderCompressionRequest(inputs: [file])
        XCTAssertEqual(request.sourceFolderName, "팀\t👩🏽‍💻")
        XCTAssertEqual(request.title, name)
        let multiple = FinderCompressionRequest(inputs: [file, folder.appendingPathComponent("second")])
        XCTAssertTrue(multiple.title.contains(name))
        let path = "팀\t👩🏽‍💻/" + name
        XCTAssertEqual(TaskPresentation.unsupportedItemPath(KkukError.unsupportedEntry(relativePath: path)), path)
        XCTAssertEqual(TaskPresentation.unsupportedItemPath(KkukError.unsupportedFileName(path + "\r\nend")), path + "\r\nend")
    }

    @MainActor func testFinderRequiresNewSelectionForDifferentParentsAndSystemRoot() async throws {
        let folder = root.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let first = root.appendingPathComponent("one.txt")
        let second = folder.appendingPathComponent("two.txt")
        try Data([1]).write(to: first)
        try Data([2]).write(to: second)
        let model = AppModel()
        let cases: [([URL], KkukError)] = [([first, second], .differentInputLocations),
                                           ([URL(fileURLWithPath: "/")], .systemRoot)]
        for (inputs, error) in cases {
            XCTAssertTrue(model.enqueueFinderInputs(inputs))
            try await waitUntil { !model.busy }
            let failure = try XCTUnwrap(model.failedFinderRequests.first)
            XCTAssertEqual(failure.reason, TaskPresentation.userFacingError(error))
            XCTAssertTrue(failure.requiresReselection)
            XCTAssertFalse(model.retryFailedFinderRequest(id: failure.id))
            XCTAssertTrue(model.dismissFailedFinderRequest(id: failure.id))
        }
    }

    @MainActor func testInvalidSelectedFolderStopsBeforeUnsupportedChild() async throws {
        let folder = root.appendingPathComponent("자료\n폴더")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try fifo(folder.appendingPathComponent("events.pipe"))
        let model = AppModel()
        XCTAssertTrue(model.enqueueFinderInputs([folder]))
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 1 }
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.relativePath, "자료\n폴더")
        XCTAssertTrue(failure.requiresReselection)
        let view = CompressionView(model: model, updater: AppUpdater(model: model))
        XCTAssertNil(view.inputMetadata)
        XCTAssertFalse(model.retryFailedFinderRequest(id: failure.id))
        XCTAssertTrue(model.dismissFailedFinderRequest(id: failure.id))
        XCTAssertNil(model.errorRelativePath)
        XCTAssertNil(view.inputMetadata)
    }

    @MainActor func testCancelledScanDoesNotShowAnErrorInTheInputRow() async throws {
        let model = AppModel()
        let view = CompressionView(model: model, updater: AppUpdater(model: model))
        XCTAssertNotNil(view.inputMetadata)
        model.analyze(root)
        XCTAssertNotNil(view.inputMetadata)
        model.cancelCurrentTask()
        try await waitUntil { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertNil(model.snapshot)
        XCTAssertNil(view.inputMetadata)
    }

    @MainActor func testRescanRefreshesInputKindWhenFileBecomesFolder() async throws {
        let item = root.appendingPathComponent("item")
        try Data([1]).write(to: item)
        let model = AppModel(engine: try requireEngineURL())
        model.analyze(item)
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.selectedIsDirectory)
        try FileManager.default.moveItem(at: item, to: root.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
        try Data([2]).write(to: item.appendingPathComponent("child.png"))
        model.start()
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.result)
        XCTAssertTrue(model.selectedIsDirectory)
        XCTAssertEqual(model.snapshot?.fileCount, 1)
    }

    @MainActor func testFailedRescanHidesOldTotalsUntilRetrySucceeds() async throws {
        let folder = root.appendingPathComponent("작업")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data([1]).write(to: folder.appendingPathComponent("one.txt"))
        let model = AppModel(engine: try requireEngineURL())
        let view = CompressionView(model: model, updater: AppUpdater(model: model))
        model.analyze(folder)
        try await waitUntil { !model.busy }
        let previous = try XCTUnwrap(view.inputMetadata)
        let bad = folder.appendingPathComponent("bad\nname.txt")
        try Data([2]).write(to: bad)
        model.start()
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.error)
        XCTAssertNil(model.snapshot)
        XCTAssertNil(view.inputMetadata)
        XCTAssertTrue(model.canStart)
        try FileManager.default.moveItem(at: bad, to: folder.appendingPathComponent("two.txt"))
        model.start()
        XCTAssertNil(view.inputMetadata)
        model.cancelCurrentTask()
        try await waitUntil { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertNil(view.inputMetadata)
        XCTAssertTrue(model.canStart)
        model.start()
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.result)
        XCTAssertEqual(model.snapshot?.fileCount, 2)
        XCTAssertNotEqual(try XCTUnwrap(view.inputMetadata), previous)
    }

    @MainActor func testDismissingFinderFailureDoesNotRestoreOldTotals() async throws {
        let file = root.appendingPathComponent("one.txt")
        try Data([1]).write(to: file)
        let model = AppModel(engine: root.appendingPathComponent("missing-engine"))
        let view = CompressionView(model: model, updater: AppUpdater(model: model))
        XCTAssertTrue(model.enqueueFinderInputs([file]))
        try await waitUntil { !model.busy }
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(model.error, TaskPresentation.userFacingError(KkukError.engineUnavailable))
        try Data([1, 2]).write(to: file)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: failure.id))
        XCTAssertNil(model.error)
        XCTAssertNil(view.inputMetadata)
        XCTAssertTrue(model.canStart)

        model.analyze(root.appendingPathComponent("missing-input"))
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.canStart)
    }

    @MainActor func testNestedBadNameCanRetryAfterRename() async throws {
        let folder = root.appendingPathComponent("팀\t👩🏽‍💻")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let child = folder.appendingPathComponent("first\r\nbad.txt")
        try Data([1]).write(to: child)
        let model = AppModel(engine: try requireEngineURL())
        XCTAssertTrue(model.enqueueFinderInputs([folder]))
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 1 }
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.relativePath, "팀\t👩🏽‍💻/first\r\nbad.txt")
        XCTAssertFalse(failure.requiresReselection)
        try FileManager.default.moveItem(at: child, to: folder.appendingPathComponent("first.txt"))
        XCTAssertTrue(model.retryFailedFinderRequest(id: failure.id))
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.result)
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertNil(model.errorRelativePath)
    }

    func testDetailsRejectAbsoluteTraversalAndNonItemDiagnostics() {
        for path in ["", "/Users/private/secret", "../secret", "root/../secret", "root//secret", "root/./secret", "root/file\nengine log", "root/file\u{0}"] {
            XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.unsupportedEntry(relativePath: path)))
        }
        XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.unsupportedInput("/private/secret")))
        XCTAssertNil(TaskPresentation.unsupportedItemPath(KkukError.engineFailed(status: 123, details: "/private/secret")))
        let long = "root/" + String(repeating: "긴경로", count: 200) + "/events.pipe"
        XCTAssertEqual(TaskPresentation.unsupportedItemPath(KkukError.unsupportedEntry(relativePath: long)), long)
        XCTAssertFalse(TaskPresentation.userFacingError(KkukError.unsupportedEntry(relativePath: long)).contains(long))
    }
    @MainActor func testFailureRecordsRetainOwnDetailsAcrossContinueAndExclusion() async throws {
        let a = try nested("first", pipe: "A.pipe"), b = try nested("second", pipe: "B.pipe")
        let sentinel = root.appendingPathComponent("existing.7z"), bytes = Data("keep existing archive".utf8)
        try bytes.write(to: sentinel)
        let model = AppModel()
        var completions = 0; model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 1 }
        XCTAssertEqual(model.errorRelativePath, "first/cache/A.pipe")
        XCTAssertEqual(model.failedFinderRequests.first?.relativePath, model.errorRelativePath)
        XCTAssertTrue(model.resumeFinderQueue())
        XCTAssertNil(model.errorRelativePath)
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
        XCTAssertEqual(model.failedFinderRequests.map(\.relativePath), ["first/cache/A.pipe", "second/cache/B.pipe"])
        let ids = model.failedFinderRequests.map(\.id), error = model.error
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertEqual(model.errorRelativePath, "second/cache/B.pipe")
        XCTAssertEqual(model.error, error)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertNil(model.errorRelativePath)
        XCTAssertNil(model.error)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: sentinel), bytes)
        for path in [a.appendingPathComponent("cache/A.pipe"), b.appendingPathComponent("cache/B.pipe")] {
            var metadata = stat(); XCTAssertEqual(lstat(path.path, &metadata), 0)
            XCTAssertEqual(metadata.st_mode & mode_t(S_IFMT), mode_t(S_IFIFO))
        }
    }
    @MainActor func testDismissingFinderFailurePreservesLaterManualError() async throws {
        // Match the manual error in one case and supply Finder-only details in the other.
        let cases: [(URL, String?)] = [(root.appendingPathComponent("missing-finder"), nil),
                                      (try nested("first", pipe: "events.pipe"), "first/cache/events.pipe")]
        for (input, path) in cases {
            let model = AppModel()
            XCTAssertTrue(model.enqueueFinderInputs([input]))
            try await waitUntil { !model.busy && model.error != nil }
            let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
            XCTAssertEqual(model.errorRelativePath, path)
            model.analyze(root.appendingPathComponent("missing-manual"))
            XCTAssertNil(model.errorRelativePath)
            try await waitUntil { !model.busy && model.error != nil }
            let error = model.error, status = model.status
            XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
            XCTAssertEqual(model.error, error)
            XCTAssertEqual(model.status, status)
            XCTAssertNil(model.errorRelativePath)
            XCTAssertFalse(model.canFinishSession)
        }
    }
}
