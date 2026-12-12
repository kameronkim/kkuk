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
        let deadline = Date().addingTimeInterval(5)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.busy)
        let failureID = try XCTUnwrap(model.failedFinderRequests.first?.id)
        var changes = 0
        let observation = model.objectWillChange.sink { changes += 1 }
        XCTAssertTrue(model.enqueueFinderInputs([source]))
        XCTAssertEqual(changes, 1)
        let pendingID = try XCTUnwrap(model.pendingFinderRequests.first?.id)
        model.removeFinderRequest(id: pendingID)
        XCTAssertEqual(changes, 2)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: failureID))
        XCTAssertGreaterThan(changes, 2)
        XCTAssertFalse(model.hasFinderTasks)
        XCTAssertEqual(try Data(contentsOf: source), Data("preserve".utf8))
        withExtendedLifetime(observation) {}
    }
}
