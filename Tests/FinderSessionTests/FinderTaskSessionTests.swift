import Foundation
import XCTest
@testable import FinderSessionUnderTest

final class FinderTaskSessionTests: XCTestCase {
    private let input = URL(fileURLWithPath: "/test/source")

    private func failRequest(_ session: inout FinderTaskSession, reason: String = "Failed") throws -> FinderCompressionRequest {
        session.enqueue([input])
        let request = try XCTUnwrap(session.startNext())
        session.fail(reason: reason)
        return request
    }

    func testDismissLastFailureThenStartNewRequest() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session)
        XCTAssertTrue(session.dismiss(id: failed.id))
        session.enqueue([input])
        let next = try XCTUnwrap(session.startNext())
        XCTAssertNotEqual(next.id, failed.id)
        XCTAssertTrue(session.failures.isEmpty)
        XCTAssertEqual(session.active?.id, next.id)
    }

    func testDismissDoesNotActivateExistingWaitingWork() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session)
        session.enqueue([input])
        let waiting = try XCTUnwrap(session.pending.first)
        XCTAssertTrue(session.dismiss(id: failed.id))
        XCTAssertNil(session.active)
        XCTAssertEqual(session.pending.map(\.id), [waiting.id])
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        XCTAssertEqual(session.startNext()?.id, waiting.id)
    }

    func testRetrySuccessRemovesOnlyTheExactRequestEvenForIdenticalInputs() throws {
        var session = FinderTaskSession()
        let a = try failRequest(&session), b = try failRequest(&session)
        XCTAssertEqual(a.inputs, b.inputs)
        XCTAssertNotEqual(a.id, b.id)
        XCTAssertEqual(session.startRetry(id: a.id)?.id, a.id)
        session.succeed()
        XCTAssertEqual(session.failures.map(\.id), [b.id])
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        XCTAssertEqual(session.startRetry(id: b.id)?.id, b.id)
        session.succeed()
        XCTAssertTrue(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
    }

    func testDismissOnlySelectedFailureAndIgnoreStaleIDs() throws {
        var session = FinderTaskSession()
        let a = try failRequest(&session), b = try failRequest(&session)
        XCTAssertTrue(session.dismiss(id: a.id))
        XCTAssertEqual(session.failures.map(\.id), [b.id])
        XCTAssertFalse(session.dismiss(id: a.id))
        XCTAssertFalse(session.dismiss(id: UUID()))
        XCTAssertNil(session.startRetry(id: a.id))
        XCTAssertEqual(session.failures.map(\.id), [b.id])
    }

    func testNoSuccessfulResultNeverFinishesIncludingAfterLastDismissal() throws {
        var session = FinderTaskSession()
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: false))
        let failed = try failRequest(&session)
        XCTAssertTrue(session.dismiss(id: failed.id))
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: false))
        XCTAssertTrue(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        XCTAssertFalse(session.canFinish(busy: true, acceptsInput: true, hasResult: true))
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: false, hasResult: true))
    }

    func testActiveRetryCannotBeDismissedOrReplaced() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session)
        session.enqueue([input])
        let waitingID = try XCTUnwrap(session.pending.first?.id)
        XCTAssertEqual(session.startRetry(id: failed.id)?.id, failed.id)
        XCTAssertFalse(session.canDismiss(id: failed.id))
        XCTAssertFalse(session.dismiss(id: failed.id))
        XCTAssertNil(session.startNext())
        XCTAssertNil(session.startRetry(id: failed.id))
        XCTAssertEqual(session.pending.map(\.id), [waitingID])
        XCTAssertEqual(session.active?.id, failed.id)
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
    }

    func testCancelingRetryKeepsItsFailureAndReleasesActiveRequest() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session, reason: "Original failure")
        XCTAssertNotNil(session.startRetry(id: failed.id))
        session.fail(reason: nil)
        XCTAssertNil(session.active)
        XCTAssertEqual(session.failures.map(\.id), [failed.id])
        XCTAssertEqual(session.failures.first?.reason, "Original failure")
    }

    func testRepeatedRetryFailureUpdatesSameRecord() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session, reason: "First failure")
        XCTAssertNotNil(session.startRetry(id: failed.id))
        session.fail(reason: "New failure")
        XCTAssertEqual(session.failures.map(\.id), [failed.id])
        XCTAssertEqual(session.failures.first?.reason, "New failure")
        XCTAssertNil(session.active)
    }

    func testRemovingPendingRequestsDoesNotRemoveFailuresOrActiveWork() throws {
        var session = FinderTaskSession()
        let failed = try failRequest(&session)
        session.enqueue([input]); session.enqueue([input]); session.enqueue([input])
        let active = try XCTUnwrap(session.startNext())
        let waitingID = try XCTUnwrap(session.pending.first?.id)
        session.removePending(id: waitingID)
        XCTAssertEqual(session.pending.count, 1)
        session.discardPending()
        XCTAssertTrue(session.pending.isEmpty)
        XCTAssertEqual(session.active?.id, active.id)
        XCTAssertEqual(session.failures.map(\.id), [failed.id])
    }
}
