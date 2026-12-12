import AppKit
import Sparkle

@MainActor
final class AppUpdater: NSObject, NSMenuItemValidation, SPUUpdaterDelegate {
    private let model: AppModel
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)

    init(model: AppModel) {
        self.model = model
    }

    static func configured(_ info: [String: Any]) -> Bool {
        guard let key = info["SUPublicEDKey"] as? String,
              Data(base64Encoded: key)?.count == 32,
              info["SUFeedURL"] as? String == "https://raw.githubusercontent.com/kameronkim/kkuk/main/appcast.xml",
              info["SURequireSignedFeed"] as? Bool == true,
              info["SUVerifyUpdateBeforeExtraction"] as? Bool == true,
              info["SUEnableAutomaticChecks"] as? Bool == false,
              info["SUAutomaticallyUpdate"] as? Bool == false else { return false }
        return true
    }

    func addMenuItem(to menu: NSMenu) {
        guard Self.configured(Bundle.main.infoDictionary ?? [:]) else { return }
        controller.startUpdater()
        let item = menu.addItem(withTitle: L10n.text("Check for Updates…"),
                                action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
    }

    var canUpdate: Bool { model.acceptsNewInput && !model.busy && !model.hasFinderTasks }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        canUpdate && controller.updater.canCheckForUpdates
    }

    @objc private func checkForUpdates() {
        guard canUpdate, controller.updater.canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }

    // A Finder request may have arrived while the update was downloading.
    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        canUpdate
    }
}
