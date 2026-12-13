import AppKit
import XCTest
import KkukTestSupport
@testable import Kkuk

final class FinderServiceTests: XCTestCase {
    @MainActor func testServiceReportsBlockedRequestsAndAcceptsNewWorkAfterSuccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("file.txt")
        try Data("text".utf8).write(to: file)
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.writeObjects([file as NSURL]))
        let model = AppModel(engine: try requireEngineURL())
        enum Presentation { case started, queued }
        var presentations: [Presentation] = []
        var completions = 0
        model.onFinderTaskStarted = { presentations.append(.started) }
        model.onArchiveSucceeded = { completions += 1 }
        let service = FinderCompressionService(model: model, rejectInput: { XCTFail("Valid input") },
                                               showCurrentWindow: { presentations.append(.queued) })
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertFalse(model.canFinishSession)
        var error: NSString?
        XCTAssertEqual(model.operationAction, .compress)
        model.acceptsNewInput = false
        service.compressWithKkuk(board, userData: nil, error: &error)
        XCTAssertNotNil(error)
        XCTAssertTrue(presentations.isEmpty)
        XCTAssertFalse(model.busy || model.hasFinderTasks)

        model.acceptsNewInput = true
        model.analyze(root.appendingPathComponent("missing"))
        try await waitUntil { !model.busy }
        XCTAssertNotNil(model.error)
        error = nil
        service.compressWithKkuk(board, userData: nil, error: &error)
        XCTAssertNil(error)
        XCTAssertNil(model.error)
        XCTAssertTrue(model.pendingFinderRequests.isEmpty)
        try await waitUntil { !model.busy }
        XCTAssertEqual(presentations, [.started])
        XCTAssertEqual(completions, 1)
        let first = try XCTUnwrap(model.result?.url)
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(model.operationAction, .reveal)
        service.compressWithKkuk(board, userData: nil, error: &error)
        XCTAssertNil(error)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(model.operationAction, .cancel)
        XCTAssertEqual(presentations, [.started, .started])
        presentations.removeAll()
        service.compressWithKkuk(board, userData: nil, error: &error)
        XCTAssertNil(error)
        XCTAssertEqual(presentations, [.queued])
        try await waitUntil { !model.busy && model.pendingFinderRequests.isEmpty }
        XCTAssertEqual(presentations, [.queued, .started])
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 2)
        XCTAssertNotEqual(try XCTUnwrap(model.result?.url), first)
    }

    @MainActor func testFinderRequestQueuedDuringFailedManualScanStartsAutomatically() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("queued.png")
        try Data([1]).write(to: file)
        let model = AppModel(engine: try requireEngineURL())
        model.analyze(root.appendingPathComponent("missing"))
        // Enqueue before the scan can report its failure on the main actor.
        XCTAssertTrue(model.enqueueFinderInputs([file]))
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.hasFinderTasks)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.result?.url.lastPathComponent, "queued.png.7z")
    }

    @MainActor func testFinderChecksEveryURLBeforeConvertingToPaths() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let local = URL(fileURLWithPath: "/tmp/a")
        let remote = try XCTUnwrap(URL(string: "file://example.invalid/tmp/b"))
        XCTAssertTrue(board.writeObjects([local as NSURL, remote as NSURL]))
        XCTAssertNil(FinderCompressionService.inputs(from: board))
        let model = AppModel()
        XCTAssertFalse(model.enqueueFinderInputs([local, remote]))
        XCTAssertFalse(model.busy || model.hasFinderTasks)

        board.clearContents()
        let paths = ["/tmp/a a", "/tmp/한글"]
        XCTAssertTrue(board.setPropertyList(paths, forType: .init("NSFilenamesPboardType")))
        XCTAssertEqual(FinderCompressionService.inputs(from: board)?.map(\.path), paths)
    }

    @MainActor func testScanResolvesFolderTypeForFinderPathWithoutTrailingSlash() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        XCTAssertTrue(board.setPropertyList([root.path], forType: .init("NSFilenamesPboardType")))
        let folder = try XCTUnwrap(FinderCompressionService.inputs(from: board)?.first)
        let model = AppModel()
        model.analyze(folder)
        XCTAssertFalse(model.selectedIsDirectory)
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.selectedIsDirectory)
    }

    @MainActor func testQuitWaitsForCancellationAndDiscardsWaitingWork() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data("sample".utf8).write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        model.enqueueFinderInputs([source])
        model.enqueueFinderInputs([source])
        var replied = false
        let decision = delegate.terminationReply(confirm: { message in
            XCTAssertEqual(message, L10n.text("Cancel the current and queued tasks and quit?"))
            return true
        }, reply: { replied = true })
        XCTAssertEqual(decision, .terminateLater)
        XCTAssertTrue(model.isCancelling)
        XCTAssertFalse(model.canCancelCurrentTask)
        XCTAssertTrue(model.pendingFinderRequests.isEmpty)
        try await waitUntil { replied }
        XCTAssertFalse(model.hasUnfinishedWork)
        XCTAssertNil(model.result)
    }

    @MainActor func testQuitPreservesPausedQueueUntilConfirmed() async throws {
        let delegate = AppDelegate()
        let model = delegate.model
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        model.enqueueFinderInputs([missing])
        model.enqueueFinderInputs([missing])
        try await waitUntil { !model.busy }
        let request = try XCTUnwrap(model.pendingFinderRequests.first)
        for dismiss in [false, true] {
            if dismiss { XCTAssertTrue(model.dismissFailedFinderRequest(id: try XCTUnwrap(model.failedFinderRequests.first?.id))) }
            XCTAssertEqual(model.operationAction, .resumeQueue)
            let reply = delegate.terminationReply(confirm: { message in
                XCTAssertEqual(message, L10n.text("Cancel queued tasks and quit?"))
                XCTAssertFalse(model.acceptsNewInput)
                return false
            }, reply: { XCTFail("No active task") })
            XCTAssertEqual(reply, .terminateCancel)
            await Task.yield()
            XCTAssertTrue(model.acceptsNewInput)
            XCTAssertEqual(model.pendingFinderRequests.first?.id, request.id)
        }
        XCTAssertEqual(delegate.terminationReply(confirm: { _ in true }, reply: { XCTFail() }), .terminateNow)
        XCTAssertTrue(model.pendingFinderRequests.isEmpty)
    }
}
