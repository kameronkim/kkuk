import Foundation
import XCTest
import KkukTestSupport
import KkukCore
@testable import Kkuk

private final class RetryBudget: @unchecked Sendable {
    private let lock = NSLock()
    private var budget: UInt64 = 1_073_741_824
    func current() -> UInt64 { lock.withLock { budget } }
    func change(to value: UInt64) { lock.withLock { budget = value } }
}

extension AppModelFailureTests {
    @MainActor func testManualStartUsesBudgetAvailableAfterScan() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("manual.txt")
        try Data("manual".utf8).write(to: input)
        let budget = RetryBudget()
        let model = AppModel(engine: try requireEngineURL(), memoryBudget: { budget.current() })
        model.analyze(input)
        try await waitUntil { !model.busy }
        XCTAssertTrue(model.canStart)
        budget.change(to: 512 * 1_048_576)
        model.start()
        try await waitUntil { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertNotNil(model.result)
        XCTAssertEqual(model.result?.selected.dictionaryMiB, 32)
    }

    @MainActor func testAcceptedCancellationOverridesLateFailureAndContinuesQueue() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.png")
        let second = root.appendingPathComponent("next.png")
        for input in [first, second] { try Data([1]).write(to: input) }
        let budget = RetryBudget()
        budget.change(to: 0)
        let checking = expectation(description: "First budget check started")
        let resume = DispatchSemaphore(value: 0)
        let model = AppModel(engine: try requireEngineURL(), memoryBudget: {
            let value = budget.current()
            if value == 0 {
                checking.fulfill()
                _ = resume.wait(timeout: .now() + 5)
            }
            return value
        })
        model.enqueueFinderInputs([first])
        model.enqueueFinderInputs([second])
        await fulfillment(of: [checking], timeout: 5)
        model.cancelCurrentTask()
        XCTAssertTrue(model.isCancelling)
        budget.change(to: 1_073_741_824)
        resume.signal()
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.hasFinderTasks)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.result?.url.lastPathComponent, "next.png.7z")
    }

    @MainActor func testQueuedBudgetDropBlocksEngineAndRetryUsesRecoveredBudget() async throws {
        let root = try fixture(); defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        let data = Data("preserve".utf8)
        try data.write(to: first)
        try data.write(to: second)
        let budget = RetryBudget()
        let model = AppModel(engine: try requireEngineURL(), memoryBudget: { budget.current() })
        let minimum: UInt64 = 320 * 1_048_576
        model.onTaskFinished = { budget.change(to: minimum - 1) }
        XCTAssertTrue(model.enqueueFinderInputs([first]))
        XCTAssertTrue(model.enqueueFinderInputs([second]))
        let queued = try XCTUnwrap(model.pendingFinderRequests.first)
        try await waitUntil { !model.busy }
        model.onTaskFinished = nil
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertEqual(failure.id, queued.id)
        XCTAssertEqual(model.error, TaskPresentation.userFacingError(KkukError.insufficientMemory))
        XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: root.path)),
                       ["first.txt", "first.txt.7z", "second.txt"])
        budget.change(to: minimum)
        XCTAssertTrue(model.retryFailedFinderRequest(id: failure.id))
        try await waitUntil { !model.busy }
        XCTAssertNil(model.error)
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
        XCTAssertEqual(model.result?.url.lastPathComponent, "second.txt.7z")
        XCTAssertEqual(model.result?.selected.dictionaryMiB, 16)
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
        try await waitUntil { !model.busy && model.error != nil }
        let id = try XCTUnwrap(model.failedFinderRequests.first?.id)
        XCTAssertEqual(model.error, TaskPresentation.userFacingError(KkukError.engineUnavailable))
        let changed = Data(String(repeating: "fresh source", count: 1000).utf8)
        try changed.write(to: source)
        try FileManager.default.createSymbolicLink(at: missingEngine, withDestinationURL: try requireEngineURL())
        budget.change(to: 512 * 1_048_576)
        XCTAssertTrue(model.retryFailedFinderRequest(id: id))
        try await waitUntil { !model.busy && model.result != nil }
        XCTAssertEqual(model.result?.selected.dictionaryMiB, 32)
        XCTAssertEqual(model.snapshot?.totalBytes, UInt64(changed.count))
        XCTAssertEqual(model.result?.originalBytes, UInt64(changed.count))
        XCTAssertTrue(model.failedFinderRequests.isEmpty)
    }
}
