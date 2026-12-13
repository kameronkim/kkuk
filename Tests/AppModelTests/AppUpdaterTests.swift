import AppKit
import XCTest
@testable import Kkuk

final class AppUpdaterTests: XCTestCase {
    @MainActor func testUpdateRequiresSignedFeedAndAppControlledChecks() async {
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

@MainActor
private final class UpdateProbe: AppUpdateEngine {
    var cacheKey = "kkuk.offer"
    var isIdle: (() -> Bool)?
    var canRelaunch: (() -> Bool)?
    var checks = 0
    var requests: [AppRelease] = []
    var reply: ((AppUpdateResult) -> Void)?
    var finish: ((AppInstallOfferAction) -> Void)?
    func check(_ completed: @escaping (AppUpdateResult) -> Void) {
        checks += 1
        reply = completed
    }
    func install(_ release: AppRelease, offerKey: String, completed: @escaping (AppInstallOfferAction) -> Void) throws {
        XCTAssertEqual(offerKey, cacheKey)
        requests.append(release)
        finish = completed
    }
}

extension AppUpdaterTests {
    @MainActor func testOnlyDirectLaunchProbesAndConcurrentManualCheckSharesTheRequest() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = UpdateProbe()
        let updater = AppUpdater(model: AppModel(), engine: probe, preferences: defaults, version: "0.5.0", build: "7")
        var alerts: [AppUpdateResult] = []
        updater.onManualResult = { alerts.append($0) }
        updater.checkOnLaunch(isDirect: false)
        XCTAssertEqual(probe.checks, 0)
        updater.checkOnLaunch(isDirect: true)
        probe.reply?(.unavailable)
        XCTAssertTrue(alerts.isEmpty)
        updater.checkForUpdates()
        probe.reply?(.unavailable)
        XCTAssertEqual(alerts, [.unavailable])
        updater.checkOnLaunch(isDirect: true)
        updater.checkForUpdates()
        updater.checkForUpdates()
        XCTAssertEqual(probe.checks, 3)
        probe.reply?(.current)
        XCTAssertEqual(alerts, [.unavailable, .current])
        XCTAssertTrue(probe.requests.isEmpty)
    }

    @MainActor func testSharedManualCheckReportsOnceAfterInputScan() async throws {
        let probe = UpdateProbe()
        probe.cacheKey = UUID().uuidString
        let model = AppModel()
        let updater = AppUpdater(model: model, engine: probe, preferences: .standard, version: "0.5.0", build: "7")
        var alerts: [AppUpdateResult] = []
        updater.onManualResult = { alerts.append($0) }
        updater.checkOnLaunch(isDirect: true)
        updater.checkForUpdates()
        XCTAssertEqual(probe.checks, 1)
        model.analyze(URL(fileURLWithPath: #filePath))
        XCTAssertTrue(model.busy)
        probe.reply?(.current)
        XCTAssertFalse(updater.checking)
        XCTAssertTrue(alerts.isEmpty)
        let deadline = Date().addingTimeInterval(5)
        while alerts.isEmpty && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.error)
        XCTAssertEqual(alerts, [.current])
        updater.showPendingResult()
        XCTAssertEqual(alerts, [.current])
    }

    @MainActor func testManualResultWaitsForWindowAndIdleSession() async {
        let probe = UpdateProbe()
        probe.cacheKey = UUID().uuidString
        let model = AppModel()
        let updater = AppUpdater(model: model, engine: probe, preferences: .standard, version: "0.5.0", build: "7")
        var visible = true
        updater.addMenuItem(to: NSMenu()) { visible }
        var alerts: [AppUpdateResult] = []
        updater.onManualResult = { alerts.append($0) }
        updater.checkForUpdates()
        visible = false
        probe.reply?(.incompatible)
        XCTAssertTrue(alerts.isEmpty)
        model.acceptsNewInput = false
        visible = true
        updater.showPendingResult()
        XCTAssertTrue(alerts.isEmpty)
        model.acceptsNewInput = true
        updater.showPendingResult()
        updater.showPendingResult()
        XCTAssertEqual(alerts, [.incompatible])
        XCTAssertFalse(updater.canInstall)
    }

    @MainActor func testCachedOfferCannotInstallAndExpiresAfterOneDayOrBuildChange() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = UpdateProbe()
        let release = AppRelease(version: "0.5.1", build: "8", downloadable: true)
        func launch(_ build: String = "7") -> AppUpdater {
            let app = AppUpdater(model: AppModel(), engine: probe, preferences: defaults, version: "0.5.0", build: build)
            app.checkOnLaunch(isDirect: true)
            return app
        }
        let first = launch()
        probe.reply?(.available(release))
        XCTAssertTrue(first.canInstall)
        let reopened = launch()
        XCTAssertEqual(reopened.release, release)
        XCTAssertTrue(reopened.checking)
        XCTAssertFalse(reopened.canInstall)
        reopened.install(release)
        XCTAssertTrue(probe.requests.isEmpty)
        probe.reply?(.available(release))
        XCTAssertTrue(reopened.canInstall)
        let changedBuild = launch("8")
        XCTAssertNil(changedBuild.release)
        let data = try XCTUnwrap(defaults.data(forKey: probe.cacheKey))
        var entry = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        entry["checked"] = Date().addingTimeInterval(-86401)
        defaults.set(try PropertyListSerialization.data(fromPropertyList: entry, format: .binary, options: 0), forKey: probe.cacheKey)
        let expired = launch()
        XCTAssertNil(expired.release)
        XCTAssertEqual(probe.checks, 4)
        probe.reply?(.current)
        XCTAssertNil(defaults.object(forKey: probe.cacheKey))
    }

    @MainActor func testUpdateRequiresExplicitCurrentOfferAndRechecksIfReplaced() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = UpdateProbe()
        let model = AppModel()
        let updater = AppUpdater(model: model, engine: probe, preferences: defaults, version: "0.5.0", build: "7")
        let release = AppRelease(version: "0.5.1", build: "8", downloadable: true)
        let changed = AppRelease(version: "0.5.2", build: "9", downloadable: true)
        updater.checkOnLaunch(isDirect: true)
        probe.reply?(.available(release))
        updater.install(changed)
        XCTAssertTrue(probe.requests.isEmpty)
        updater.install(release)
        updater.install(release)
        XCTAssertTrue(updater.installing)
        XCTAssertEqual(probe.requests, [release])
        probe.finish?(.recheck)
        XCTAssertTrue(updater.checking)
        XCTAssertNil(updater.release)
        XCTAssertEqual(probe.checks, 2)
        probe.reply?(.available(changed))
        updater.install(release)
        XCTAssertEqual(probe.requests, [release])
        updater.install(changed)
        XCTAssertEqual(probe.canRelaunch?(), true)
        XCTAssertFalse(model.acceptsNewInput)
        XCTAssertFalse(model.enqueueFinderInputs([URL(fileURLWithPath: "/tmp/example")]))
        probe.finish?(.keep)
        XCTAssertTrue(model.acceptsNewInput)
        XCTAssertTrue(updater.canInstall)
        updater.install(changed)
        probe.finish?(.discard)
        XCTAssertNil(updater.release)
        XCTAssertFalse(updater.canInstall)
    }

    @MainActor func testFinderRequestDuringDownloadBlocksRestartAndKeepsQueue() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let probe = UpdateProbe()
        let model = AppModel()
        let updater = AppUpdater(model: model, engine: probe, preferences: defaults, version: "0.5.0", build: "7")
        let release = AppRelease(version: "0.5.1", build: "8", downloadable: true)
        updater.checkOnLaunch(isDirect: true)
        probe.reply?(.available(release))
        updater.install(release)
        XCTAssertTrue(updater.installing)
        XCTAssertEqual(probe.isIdle?(), true)
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertTrue(model.enqueueFinderInputs([missing]))
        XCTAssertTrue(model.enqueueFinderInputs([missing.appendingPathComponent("another")]))
        XCTAssertEqual(probe.isIdle?(), false)
        XCTAssertEqual(probe.canRelaunch?(), false)
        probe.finish?(.keep)
        let deadline = Date().addingTimeInterval(5)
        while model.busy && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(model.pendingFinderRequests.count, 1)
        XCTAssertEqual(model.failedFinderRequests.count, 1)
        XCTAssertTrue(model.acceptsNewInput)
        XCTAssertFalse(updater.canInstall)
        updater.install(release)
        XCTAssertEqual(probe.requests, [release])
    }

    @MainActor func testLocalBuildHidesUpdateMenuButKeepsVersionLinks() async {
        let updater = AppUpdater(model: AppModel(), engine: nil, preferences: .standard, version: "0.4.2", build: "6")
        let menu = NSMenu()
        updater.addMenuItem(to: menu) { true }
        updater.checkOnLaunch(isDirect: true)
        XCTAssertEqual(menu.items.count, 0)
        XCTAssertFalse(updater.checking)
        XCTAssertNil(updater.release)
        XCTAssertEqual(AppVersionView.notesURL(updater.version)?.absoluteString,
                       "https://github.com/kameronkim/kkuk/releases/tag/v0.4.2")
        for invalid in ["", "0.5", "../main", "0.5.1/foo", "0.5.1?test", "https://example.org"] {
            XCTAssertNil(AppVersionView.notesURL(invalid))
        }
    }

    @MainActor func testPendingDropBlocksRestartUntilTheProviderFinishes() async throws {
        let model = AppModel()
        let updater = AppUpdater(model: model)
        XCTAssertTrue(model.loadDroppedInput(NSItemProvider()))
        XCTAssertFalse(updater.canUpdate)
        let deadline = Date().addingTimeInterval(5)
        while model.selectingInput && Date() < deadline { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertTrue(updater.canUpdate)
    }

    @MainActor func testFinderOnlyWindowCannotStartAnInvisibleManualCheck() async throws {
        let probe = UpdateProbe()
        let updater = AppUpdater(model: AppModel(), engine: probe, preferences: .standard, version: "0.5.0", build: "7")
        let menu = NSMenu()
        var visible = false
        updater.addMenuItem(to: menu) { visible }
        let item = try XCTUnwrap(menu.items.first)
        XCTAssertFalse(updater.validateMenuItem(item))
        updater.checkForUpdates()
        XCTAssertEqual(probe.checks, 0)
        visible = true
        XCTAssertTrue(updater.validateMenuItem(item))
    }
}
