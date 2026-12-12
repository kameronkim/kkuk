import XCTest
@testable import Kkuk

final class AppUpdaterTests: XCTestCase {
    @MainActor func testUpdateRequiresSignedManualConfiguration() async {
        var info: [String: Any] = [
            "SUPublicEDKey": Data(repeating: 1, count: 32).base64EncodedString(),
            "SUFeedURL": "https://raw.githubusercontent.com/kameronkim/kkuk/main/appcast.xml",
            "SURequireSignedFeed": true, "SUVerifyUpdateBeforeExtraction": true,
            "SUEnableAutomaticChecks": false, "SUAutomaticallyUpdate": false
        ]
        XCTAssertTrue(AppUpdater.configured(info))
        for key in info.keys {
            var invalid = info
            invalid.removeValue(forKey: key)
            XCTAssertFalse(AppUpdater.configured(invalid))
        }
        info["SUPublicEDKey"] = "invalid"
        XCTAssertFalse(AppUpdater.configured(info))
    }

    @MainActor func testRelaunchBlockedDuringFinderWorkAndUntilFailureDismissed() async throws {
        let model = AppModel()
        let updater = AppUpdater(model: model)
        XCTAssertTrue(updater.canUpdate)
        model.acceptsNewInput = false
        XCTAssertFalse(updater.canUpdate)
        model.acceptsNewInput = true
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(model.enqueueFinderInputs([missing]))
        XCTAssertFalse(updater.canUpdate)
        let deadline = Date().addingTimeInterval(5)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(updater.canUpdate)
        let failure = try XCTUnwrap(model.failedFinderRequests.first)
        XCTAssertTrue(model.dismissFailedFinderRequest(id: failure.id))
        XCTAssertTrue(updater.canUpdate)
    }
}
