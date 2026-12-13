import Foundation
import XCTest
import KkukTestSupport
import KkukCore
@testable import Kkuk

extension AppModelFailureTests {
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
            try await waitUntil { !model.busy && model.error != nil }
            let oldID = try XCTUnwrap(model.failedFinderRequests.first?.id)
            let destinationFolder = moveToAnotherFolder ? root.appendingPathComponent("moved") : root
            try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
            let relocated = destinationFolder.appendingPathComponent(moveToAnotherFolder ? "original.txt" : "renamed.txt")
            try FileManager.default.moveItem(at: original, to: relocated)
            try FileManager.default.createSymbolicLink(at: engineLink, withDestinationURL: try requireEngineURL())
            XCTAssertTrue(model.retryFailedFinderRequest(id: oldID))
            try await waitUntil { !model.busy && model.error != nil }
            XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
            XCTAssertEqual(model.failedFinderRequests.first?.request.inputs, [original])
            XCTAssertEqual(model.failedFinderRequests.first?.id, oldID)
            XCTAssertTrue(model.enqueueFinderInputs([relocated]))
            XCTAssertNotEqual(model.pendingFinderRequests.first?.id, oldID)
            XCTAssertTrue(model.resumeFinderQueue())
            try await waitUntil { !model.busy && model.result != nil }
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
        let model = AppModel()
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([source]); model.enqueueFinderInputs([source])
        try await waitUntil { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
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

    @MainActor func testDismissLastFailureDuringOtherWorkWaitsForItsSuccess() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("working.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        XCTAssertTrue(model.resumeFinderQueue())
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
    }

    @MainActor func testRetryAndDismissAreRejectedWhileRetryingOrShuttingDown() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt"), engineURL = root.appendingPathComponent("engine")
        let payload = Data("source must stay".utf8)
        try payload.write(to: source)
        let model = AppModel(engine: engineURL)
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([source])
        try await waitUntil { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        let marker = root.appendingPathComponent("engine-started")
        let quotedMarker = "'" + marker.path.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
        try Data(("#!/bin/sh\nprintf started > " + quotedMarker + "\nexec /bin/sleep 30\n").utf8).write(to: engineURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: engineURL.path)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        XCTAssertTrue(model.scanning)
        XCTAssertFalse(model.retryFailedFinderRequest(id: id))
        XCTAssertFalse(model.canDismissFailedFinderRequest(id: id))
        XCTAssertFalse(model.dismissFailedFinderRequest(id: id))
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path) }
        XCTAssertTrue(model.busy)
        XCTAssertFalse(model.scanning)
        XCTAssertFalse(model.dismissFailedFinderRequest(id: id))
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        model.cancelCurrentTask()
        try await waitUntil { !model.busy }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        model.acceptsNewInput = false
        XCTAssertFalse(model.retryFailedFinderRequest(id: id))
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
        try await waitUntil { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        try FileManager.default.createSymbolicLink(at: engineLink, withDestinationURL: try requireEngineURL())
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[0]))
        XCTAssertFalse(model.dismissFailedFinderRequest(id: ids[0]))
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        try await waitUntil { !model.busy && model.result != nil }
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
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([missing])
        try await waitUntil { !model.busy && model.error != nil }
        XCTAssertTrue(model.dismissFailedFinderRequest(id: try XCTUnwrap(model.failedFinderRequests.first?.id)))
        XCTAssertNil(model.error)
        XCTAssertTrue(model.status.isEmpty)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertTrue(model.enqueueFinderInputs([next]))
        XCTAssertTrue(model.busy)
        guard model.busy else { return }
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: next), bytes)
        XCTAssertEqual(try Data(contentsOf: oldArchive), bytes)
    }
    @MainActor func testExcludedFailureDoesNotResumeExistingQueueWhenNewRequestArrives() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("B.txt"), c = root.appendingPathComponent("C.txt")
        try Data("B".utf8).write(to: b); try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        let waitingID = try XCTUnwrap(model.pendingFinderRequests.first?.id)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: try XCTUnwrap(model.failedFinderRequests.first?.id)))
        XCTAssertNil(model.error)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.pendingFinderRequests.map(\.id), [waitingID])
        XCTAssertEqual(completions, 0)
        model.enqueueFinderInputs([c])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.pendingFinderRequests.count, 2)
        XCTAssertEqual(model.pendingFinderRequests.first?.id, waitingID)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: c.appendingPathExtension("7z").path))
        XCTAssertTrue(model.resumeFinderQueue())
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertTrue(model.pendingFinderRequests.isEmpty)
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: b), Data("B".utf8))
        XCTAssertEqual(try Data(contentsOf: c), Data("C".utf8))
    }
    @MainActor func testExcludingOtherFailurePreservesCurrentErrorAndPause() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B"), c = root.appendingPathComponent("C")
        try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try requireEngineURL())
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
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
        try await waitUntil { !model.busy && model.result != nil }
    }
    @MainActor func testExcludingCurrentErrorPreservesEarlierUnresolvedFailure() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A"), b = root.appendingPathComponent("B"), c = root.appendingPathComponent("C")
        try Data("C".utf8).write(to: c)
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        model.resumeFinderQueue()
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: ids[1]))
        XCTAssertNil(model.error)
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        model.enqueueFinderInputs([c])
        XCTAssertTrue(model.busy)
        guard model.busy else { return }
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[0]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertEqual(try Data(contentsOf: c), Data("C".utf8))
    }
}
