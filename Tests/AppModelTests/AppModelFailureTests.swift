import Foundation
import XCTest
import KkukCore
@testable import Kkuk

private final class RetryBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var budget: UInt64 = 1_073_741_824
    private var reads: [UInt64] = []
    func current() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        reads.append(budget)
        return budget
    }
    func change(to value: UInt64) { lock.lock(); budget = value; lock.unlock() }
    var values: [UInt64] { lock.lock(); defer { lock.unlock() }; return reads }
}

final class AppModelFailureTests: XCTestCase {
    private func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func engine() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["KKUK_7ZZ_PATH"],
              FileManager.default.isExecutableFile(atPath: path) else { throw NSError(domain: "KkukTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Set KKUK_7ZZ_PATH to 7zz 26.03; run bash Scripts/test.sh app-model."]) }
        return URL(fileURLWithPath: path)
    }
    @MainActor private func until(_ predicate: @escaping @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !predicate() {
            if Date() > deadline { XCTFail("Model did not reach the expected state"); throw NSError(domain: "RetryTest", code: 1) }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    @MainActor func testFailureSurvivesContinueAndBlocksCompletionUntilItsRetrySucceeds() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt"), b = root.appendingPathComponent("B.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        XCTAssertTrue(model.enqueueFinderInputs([a]))
        XCTAssertTrue(model.enqueueFinderInputs([b]))
        try await until { !model.busy && model.error != nil }
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.request.inputs, [a])
        XCTAssertFalse(failure.reason.isEmpty)
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
        XCTAssertTrue(model.resumeFinderQueue())
        try await until { !model.busy && model.result != nil }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.failedFinderRequests.first?.id, failure.id)
        XCTAssertEqual(model.failedFinderRequests.first?.reason, failure.reason)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        let newData = Data("A recreated after the failure".utf8)
        try newData.write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: failure.id))
        try await until { !model.busy && model.failedFinderRequests.isEmpty }
        XCTAssertEqual(model.result?.originalBytes, UInt64(newData.count))
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: a), newData)
    }

    @MainActor func testManualStartRechecksBudgetAfterPreview() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("manual.txt")
        try Data("manual".utf8).write(to: input)
        let budget = RetryBudget()
        let model = AppModel(engine: try engine(), memoryBudget: { budget.current() })
        model.analyze(input)
        try await until { !model.busy }
        XCTAssertEqual(model.preset?.dictionaryMiB, 64)
        budget.change(to: 512 * 1_048_576)
        model.start()
        try await until { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.result)
        XCTAssertEqual(model.preset?.dictionaryMiB, 32)
    }

    @MainActor func testQueuedBudgetDropBlocksEngineAndRetryUsesRecoveredBudget() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        let data = Data("preserve".utf8)
        try data.write(to: first)
        try data.write(to: second)
        let budget = RetryBudget()
        let model = AppModel(engine: try engine(), memoryBudget: { budget.current() })
        let minimum: UInt64 = 320 * 1_048_576
        model.onTaskFinished = { budget.change(to: minimum - 1) }
        XCTAssertTrue(model.enqueueFinderInputs([first]))
        XCTAssertTrue(model.enqueueFinderInputs([second]))
        let queued = try XCTUnwrap(model.pendingFinderRequests.first)
        try await until { !model.busy }
        model.onTaskFinished = nil
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.id, queued.id)
        XCTAssertEqual(model.error, TaskPresentation.userFacingError(KkukError.insufficientMemory))
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["first.txt", "first.txt.7z", "second.txt"])
        budget.change(to: minimum)
        XCTAssertTrue(model.retryFailedFinderRequest(id: failure.id))
        try await until { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertEqual(model.result?.url.lastPathComponent, "second.txt.7z")
        XCTAssertEqual(model.preset?.dictionaryMiB, 16)
        XCTAssertEqual(try Data(contentsOf: second), data)
    }

    @MainActor func testRetryRescansChangedSourceAndRecalculatesMemory() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("old".utf8).write(to: source)
        let missingEngine = root.appendingPathComponent("engine")
        let budget = RetryBudget()
        let model = AppModel(engine: missingEngine, memoryBudget: { budget.current() })
        XCTAssertTrue(model.enqueueFinderInputs([source]))
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        XCTAssertEqual(budget.values, [1_073_741_824, 1_073_741_824])
        let changed = Data(String(repeating: "fresh source", count: 1000).utf8)
        try changed.write(to: source)
        try FileManager.default.createSymbolicLink(at: missingEngine, withDestinationURL: try engine())
        budget.change(to: 2_147_483_648)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        try await until { !model.busy && model.result != nil }
        XCTAssertEqual(budget.values, [1_073_741_824, 1_073_741_824, 2_147_483_648, 2_147_483_648])
        XCTAssertEqual(model.snapshot?.totalBytes, UInt64(changed.count))
        XCTAssertEqual(model.result?.originalBytes, UInt64(changed.count))
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
    }

    @MainActor func testRepeatedFailureUpdatesReasonWithoutDuplicatingRequest() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("queued.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: root.appendingPathComponent("missing-engine"))
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        let first = try XCTUnwrap(model.failedFinderRequests.first)
        try Data("now present".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: first.id))
        try await until { !model.busy && model.error != nil }
        XCTAssertEqual(model.failedFinderRequests.count, 1)
        XCTAssertEqual(model.failedFinderRequests.first?.id, first.id)
        XCTAssertNotEqual(model.failedFinderRequests.first?.reason, first.reason)
        XCTAssertEqual(model.failedFinderRequests.first?.reason, model.error)
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
    }

    @MainActor func testCancelingRetryKeepsFailureAndContinuesQueuedWork() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("queued.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        try Data("retry".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        model.cancelCurrentTask()
        try await until { !model.busy && model.pendingFinderRequests.isEmpty && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.appendingPathExtension("7z").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
    }

    @MainActor func testIdenticalInputsRemainDistinctRequestsAndOnlySelectedFailureIsRetried() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("same.txt")
        let model = AppModel(engine: try engine())
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([a])
        try await until { !model.busy && model.error != nil }
        XCTAssertTrue(model.resumeFinderQueue())
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        XCTAssertNotEqual(ids[0], ids[1])
        try Data("fixed".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[0]))
        try await until { !model.busy && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[1]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertFalse(model.retryFailedFinderRequest(id: ids[0]))
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[1]))
        try await until { !model.busy && model.failedFinderRequests.isEmpty }
        XCTAssertTrue(model.canFinishSession)
    }

    @MainActor func testRetryIsRejectedWhileBusyOrShuttingDown() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("missing.txt")
        let model = AppModel(engine: try engine())
        model.enqueueFinderInputs([source])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        model.acceptsNewInput = false
        XCTAssertFalse(model.retryFailedFinderRequest(id: id))
        XCTAssertEqual(model.failedFinderRequests.count, 1)
        model.acceptsNewInput = true
        try Data("fixed".utf8).write(to: source)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        XCTAssertFalse(model.retryFailedFinderRequest(id: id))
        try await until { !model.busy && model.failedFinderRequests.isEmpty }
    }

    @MainActor func testAllSuccessfulRequestsStillFinishOnceAndNewSessionHasNoHistory() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt"), b = root.appendingPathComponent("B.txt")
        try Data("A".utf8).write(to: a); try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.pendingFinderRequests.isEmpty }
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        let newSession = AppModel(engine: try engine())
        XCTAssertTrue(newSession.failedFinderRequests.isEmpty)
        XCTAssertFalse(newSession.canFinishSession)
    }

    @MainActor func testMovedOrRenamedSourceNewSuccessCanDismissOriginalFailure() async throws {
        for moveToAnotherFolder in [false, true] {
            let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
            let original = root.appendingPathComponent("original.txt")
            let payload = Data("keep the relocated source".utf8)
            try payload.write(to: original)
            let engineLink = root.appendingPathComponent("engine")
            let model = AppModel(engine: engineLink)
            var completions = 0
            model.onArchiveSucceeded = { completions += 1 }
            model.enqueueFinderInputs([original])
            try await until { !model.busy && model.error != nil }
            let oldID = try XCTUnwrap(model.failedFinderRequests.first?.id)
            let destinationFolder = moveToAnotherFolder ? root.appendingPathComponent("moved") : root
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            let relocated = destinationFolder.appendingPathComponent(moveToAnotherFolder ? "original.txt" : "renamed.txt")
            try FileManager.default.moveItem(at: original, to: relocated)
            try FileManager.default.createSymbolicLink(at: engineLink, withDestinationURL: try engine())
            XCTAssertTrue(model.retryFailedFinderRequest(id: oldID))
            try await until { !model.busy && model.error != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            XCTAssertEqual(model.failedFinderRequests.first?.request.inputs, [original])
            XCTAssertEqual(model.failedFinderRequests.first?.id, oldID)
            XCTAssertTrue(model.enqueueFinderInputs([relocated]))
            XCTAssertNotEqual(model.pendingFinderRequests.first?.id, oldID)
            XCTAssertTrue(model.resumeFinderQueue())
            try await until { !model.busy && model.result != nil }
            XCTAssertEqual(model.failedFinderRequests.map(\.id), [oldID])
            XCTAssertFalse(model.canFinishSession)
            XCTAssertEqual(completions, 0)
            let result = try XCTUnwrap(model.result)
            let archiveBefore = try Data(contentsOf: result.url)
            XCTAssertFalse(model.dismissFailedFinderRequest(id: UUID()))
            XCTAssertTrue(model.dismissFailedFinderRequest(id: oldID))
            XCTAssertTrue(model.failedFinderRequests.isEmpty)
            XCTAssertTrue(model.canFinishSession)
            XCTAssertEqual(completions, 1)
            XCTAssertFalse(model.dismissFailedFinderRequest(id: oldID))
            XCTAssertEqual(completions, 1)
            XCTAssertEqual(try Data(contentsOf: relocated), payload)
            XCTAssertEqual(try Data(contentsOf: result.url), archiveBefore)
        }
    }

    @MainActor func testDismissOnlySelectedFailureAndNoSuccessDoesNotFinish() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("same.txt")
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([source]); model.enqueueFinderInputs([source])
        try await until { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        let payload = Data("source must stay".utf8), archivePayload = Data("existing result must stay".utf8)
        let existing = root.appendingPathComponent("existing.7z")
        try payload.write(to: source); try archivePayload.write(to: existing)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[1]])
        XCTAssertFalse(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertNil(model.result)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: source), payload)
        XCTAssertEqual(try Data(contentsOf: existing), archivePayload)
    }

    @MainActor func testDismissLastFailurePreservesPausedQueueUntilManualContinue() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("queued.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        let queuedID = try XCTUnwrap(model.pendingFinderRequests.first?.id)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertEqual(model.pendingFinderRequests.map(\.id), [queuedID])
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
        XCTAssertTrue(model.resumeFinderQueue())
        try await until { !model.busy && model.result != nil }
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
    }

    @MainActor func testDismissLastFailureDuringOtherWorkWaitsForItsSuccess() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("working.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        XCTAssertTrue(model.resumeFinderQueue())
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        try await until { !model.busy && model.result != nil }
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
    }

    @MainActor func testDismissIsRejectedDuringRetryScanEngineRunAndShutdown() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt"), engineURL = root.appendingPathComponent("engine")
        let payload = Data("source must stay".utf8)
        try payload.write(to: source)
        let model = AppModel(engine: engineURL)
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([source])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        let marker = root.appendingPathComponent("engine-started")
        let quotedMarker = "'" + marker.path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        try Data(("#!/bin/sh\nprintf started > " + quotedMarker + "\nexec /bin/sleep 30\n").utf8).write(to: engineURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engineURL.path)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        XCTAssertTrue(model.scanning)
        XCTAssertFalse(model.canDismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.dismissFailedFinderRequest(id: id))
        try await until { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertTrue(model.busy)
        XCTAssertFalse(model.scanning)
        XCTAssertFalse(model.dismissFailedFinderRequest(id: id))
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        model.cancelCurrentTask()
        try await until { !model.busy }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        model.acceptsNewInput = false
        XCTAssertFalse(model.canDismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.dismissFailedFinderRequest(id: id))
        model.acceptsNewInput = true
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: source), payload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.appendingPathExtension("7z").path))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".kkuk-") })
    }

    @MainActor func testDismissOtherFailureWhileRetryingKeepsActiveFailureUntilSuccess() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt"), b = root.appendingPathComponent("B.txt")
        try Data("A".utf8).write(to: a); try Data("B".utf8).write(to: b)
        let engineLink = root.appendingPathComponent("engine")
        let model = AppModel(engine: engineLink)
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        try FileManager.default.createSymbolicLink(at: engineLink, withDestinationURL: try engine())
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[0]))
        XCTAssertFalse(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        try await until { !model.busy && model.result != nil }
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: b), Data("B".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
    }
    @MainActor func testExcludedFailureAllowsFreshFinderRequestToStart() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let missing = root.appendingPathComponent("missing.txt"), next = root.appendingPathComponent("next.txt")
        let bytes = Data("keep source".utf8), oldArchive = root.appendingPathComponent("existing.7z")
        try bytes.write(to: next); try bytes.write(to: oldArchive)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([missing])
        try await until { !model.busy && model.error != nil }
        XCTAssertTrue(model.dismissFailedFinderRequest(id: try XCTUnwrap(model.failedFinderRequests.first?.id)))
        XCTAssertNil(model.error)
        XCTAssertTrue(model.status.isEmpty)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(model.enqueueFinderInputs([next]))
        XCTAssertTrue(model.busy)
        guard model.busy else { return }
        try await until { !model.busy && model.result != nil }
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: next), bytes)
        XCTAssertEqual(try Data(contentsOf: oldArchive), bytes)
    }
    @MainActor func testExcludedFailureDoesNotResumeExistingQueueWhenNewRequestArrives() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("B.txt"), c = root.appendingPathComponent("C.txt")
        try Data("B".utf8).write(to: b); try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try engine())
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        let waitingID = try XCTUnwrap(model.pendingFinderRequests.first?.id)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: try XCTUnwrap(model.failedFinderRequests.first?.id)))
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        model.enqueueFinderInputs([c])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.pendingFinderRequests.count, 2)
        XCTAssertEqual(model.pendingFinderRequests.first?.id, waitingID)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.appendingPathExtension("7z").path))
        XCTAssertTrue(model.resumeFinderQueue())
        try await until { !model.busy && model.result != nil }
        XCTAssertTrue(model.pendingFinderRequests.isEmpty)
        XCTAssertEqual(try Data(contentsOf: b), Data("B".utf8))
        XCTAssertEqual(try Data(contentsOf: c), Data("C".utf8))
    }
    @MainActor func testExcludingOtherFailurePreservesCurrentErrorAndPause() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B"), c = root.appendingPathComponent("C")
        try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try engine())
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id), currentError = model.error
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertEqual(model.error, currentError)
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[1]])
        model.enqueueFinderInputs([c])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        XCTAssertTrue(model.resumeFinderQueue())
        try await until { !model.busy && model.result != nil }
    }
    @MainActor func testExcludingCurrentErrorPreservesEarlierUnresolvedFailure() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B"), c = root.appendingPathComponent("C")
        try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try engine())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await until { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await until { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        model.enqueueFinderInputs([c])
        XCTAssertTrue(model.busy)
        guard model.busy else { return }
        try await until { !model.busy && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: c), Data("C".utf8))
    }
    @MainActor func testExcludingFinderFailurePreservesLaterManualError() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(engine: try engine())
        model.enqueueFinderInputs([root.appendingPathComponent("missing-finder")])
        try await until { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        model.analyze(root.appendingPathComponent("missing-manual"))
        try await until { !model.busy && model.error != nil }
        let error = model.error, status = model.status
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertEqual(model.error, error)
        XCTAssertEqual(model.status, status)
        XCTAssertFalse(model.canFinishSession)
    }

}
