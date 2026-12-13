import Foundation
import Combine
import XCTest
@testable import Kkuk

final class AppModelObservationTests: XCTestCase {
    @MainActor
    func testSessionOnlyMutationsNotifyObservers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kkuk-observation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.txt")
        try Data("preserve".utf8).write(to: source)
        let model = AppModel(engine: root.appendingPathComponent("missing-engine"))
        XCTAssertTrue(model.enqueueFinderInputs([source]))
        try await waitUntil(timeout: .seconds(5)) { !model.busy }
        XCTAssertFalse(model.busy)
        let failureID = try XCTUnwrap(model.failedFinderRequests.first?.id)
        var notified = false
        let observation = model.objectWillChange.sink { notified = true }
        XCTAssertTrue(model.enqueueFinderInputs([source]))
        XCTAssertTrue(notified)
        notified = false
        let pendingID = try XCTUnwrap(model.pendingFinderRequests.first?.id)
        model.removeFinderRequest(id: pendingID)
        XCTAssertTrue(notified)
        notified = false
        XCTAssertTrue(model.dismissFailedFinderRequest(id: failureID))
        XCTAssertTrue(notified)
        XCTAssertFalse(model.hasFinderTasks)
        XCTAssertEqual(try Data(contentsOf: source), Data("preserve".utf8))
        withExtendedLifetime(observation) {}
    }
}
