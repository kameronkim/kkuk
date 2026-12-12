import Foundation
import XCTest
@testable import FinderSessionUnderTest

final class FinderSessionTransitionTests: XCTestCase {
    func testOnlyMatchingSuccessResolvesFailure() {
        var session = FinderTaskSession()
        let a = FinderCompressionRequest(inputs: [URL(fileURLWithPath: "/tmp/a")])
        let b = FinderCompressionRequest(inputs: [URL(fileURLWithPath: "/tmp/b")])
        session.enqueue(a.inputs)
        let failed = session.startNext()!
        session.fail(reason: "first")
        session.enqueue(b.inputs)
        XCTAssertNotNil(session.startNext())
        session.succeed()
        XCTAssertEqual(session.failures.map(\.id), [failed.id])
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        XCTAssertNotNil(session.startRetry(id: failed.id))
        XCTAssertFalse(session.dismiss(id: failed.id))
        session.fail(reason: "updated")
        XCTAssertEqual(session.failures.count, 1)
        XCTAssertEqual(session.failures.first?.reason, "updated")
        XCTAssertNotNil(session.startRetry(id: failed.id)); session.succeed()
        XCTAssertTrue(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
    }
    func testDismissAndCompletionGuards() {
        var session = FinderTaskSession()
        let a = FinderCompressionRequest(inputs: [URL(fileURLWithPath: "/tmp/a")])
        session.enqueue(a.inputs)
        let failed = session.startNext()!
        session.fail(reason: "failure")
        session.enqueue(a.inputs)
        XCTAssertTrue(session.dismiss(id: failed.id))
        XCTAssertFalse(session.dismiss(id: failed.id))
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        XCTAssertNotNil(session.startNext())
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
        session.fail(reason: nil) // Cancellation never creates a failure record.
        XCTAssertFalse(session.canFinish(busy: true, acceptsInput: true, hasResult: true))
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: false, hasResult: true))
        XCTAssertFalse(session.canFinish(busy: false, acceptsInput: true, hasResult: false))
        XCTAssertTrue(session.canFinish(busy: false, acceptsInput: true, hasResult: true))
    }
    func testActiveRequestCannotBeReplacedOrDequeueMoreWork() {
        var session = FinderTaskSession()
        let input = URL(fileURLWithPath: "/tmp/a")
        session.enqueue([input])
        let failed = session.startNext()!
        session.fail(reason: "retry me")
        session.enqueue([input])
        let waitingID = session.pending.first!.id
        XCTAssertNil(session.startRetry(id: UUID()))
        XCTAssertNil(session.active)
        XCTAssertNotNil(session.startRetry(id: failed.id))
        XCTAssertEqual(session.active?.id, failed.id)
        XCTAssertNil(session.startNext())
        XCTAssertNil(session.startRetry(id: failed.id))
        XCTAssertEqual(session.pending.map(\.id), [waitingID])
        session.succeed()
        XCTAssertEqual(session.startNext()?.id, waitingID)
        XCTAssertTrue(session.pending.isEmpty)
        XCTAssertEqual(session.active?.id, waitingID)
        XCTAssertNil(session.startNext())
    }

}
