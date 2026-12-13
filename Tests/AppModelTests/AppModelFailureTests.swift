import Foundation
import XCTest
import KkukTestSupport
import KkukCore
@testable import Kkuk

final class AppModelFailureTests: XCTestCase {
    func fixture() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor func testFailureSurvivesContinueAndBlocksCompletionUntilItsRetrySucceeds() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("A.txt"), b = root.appendingPathComponent("B.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        XCTAssertTrue(model.enqueueFinderInputs([a]))
        XCTAssertTrue(model.enqueueFinderInputs([b]))
        try await waitUntil { !model.busy && model.error != nil }
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.request.inputs, [a])
        XCTAssertFalse(failure.reason.isEmpty)
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
        XCTAssertTrue(model.resumeFinderQueue())
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.failedFinderRequests.first?.id, failure.id)
        XCTAssertEqual(model.failedFinderRequests.first?.reason, failure.reason)
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        let newData = Data("A recreated after the failure".utf8)
        try newData.write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: failure.id))
        try await waitUntil { !model.busy && model.failedFinderRequests.isEmpty }
        XCTAssertEqual(model.result?.originalBytes, UInt64(newData.count))
        XCTAssertTrue(model.canFinishSession)
        XCTAssertEqual(completions, 1)
        XCTAssertEqual(try Data(contentsOf: a), newData)
    }

    @MainActor func testRepeatedFailureUpdatesReasonWithoutDuplicatingRequest() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("missing.txt"), b = root.appendingPathComponent("queued.txt")
        try Data("B".utf8).write(to: b)
        let model = AppModel(engine: root.appendingPathComponent("missing-engine"))
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        let first = try XCTUnwrap(model.failedFinderRequests.first)
        try Data("now present".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: first.id))
        try await waitUntil { !model.busy && model.error != nil }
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
        let model = AppModel(engine: try requireEngineURL())
        var completions = 0
        model.onArchiveSucceeded = { completions += 1 }
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([b])
        try await waitUntil { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        try Data("retry".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        model.cancelCurrentTask()
        try await waitUntil { !model.busy && model.pendingFinderRequests.isEmpty && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [id])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertEqual(completions, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.appendingPathExtension("7z").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.appendingPathExtension("7z").path))
    }

    @MainActor func testIdenticalInputsRemainDistinctRequestsAndOnlySelectedFailureIsRetried() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let a = root.appendingPathComponent("same.txt")
        let model = AppModel(engine: try requireEngineURL())
        model.enqueueFinderInputs([a]); model.enqueueFinderInputs([a])
        try await waitUntil { !model.busy && model.error != nil }
        XCTAssertTrue(model.resumeFinderQueue())
        try await waitUntil { !model.busy && model.failedFinderRequests.count == 2 }
        let ids = model.failedFinderRequests.map(\.id)
        XCTAssertNotEqual(ids[0], ids[1])
        try Data("fixed".utf8).write(to: a)
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[0]))
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertEqual(model.failedFinderRequests.map(\.id), [ids[1]])
        XCTAssertFalse(model.canFinishSession)
        XCTAssertFalse(model.retryFailedFinderRequest(id: ids[0]))
        XCTAssertTrue(model.retryFailedFinderRequest(id: ids[1]))
        try await waitUntil { !model.busy && model.failedFinderRequests.isEmpty }
        XCTAssertTrue(model.canFinishSession)
    }
}
