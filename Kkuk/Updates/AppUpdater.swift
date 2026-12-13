import AppKit
import Combine

struct AppRelease: Codable, Equatable {
    let version: String
    let build: String
    let downloadable: Bool
}

enum AppUpdateResult: Equatable {
    case available(AppRelease)
    case current, incompatible, pendingUpdate, unavailable

    var release: AppRelease? {
        if case .available(let release) = self { return release }
        return nil
    }
}

@MainActor
protocol AppUpdateEngine: AnyObject {
    var cacheKey: String { get }
    var isIdle: (() -> Bool)? { get set }
    var canRelaunch: (() -> Bool)? { get set }
    func check(_ completed: @escaping (AppUpdateResult) -> Void)
    func install(_ release: AppRelease, offerKey: String, completed: @escaping (AppInstallOfferAction) -> Void) throws
}

@MainActor
final class AppUpdater: NSObject, ObservableObject, NSMenuItemValidation {
    private struct Preview: Codable {
        let build: String
        let checked: Date
        let release: AppRelease
    }

    private let model: AppModel
    private let engine: AppUpdateEngine?
    private let preferences: UserDefaults
    let version: String
    private let build: String
    @Published private(set) var release: AppRelease?
    @Published private(set) var checking = false
    @Published private(set) var installing = false
    private var verifiedKey: String?
    private var manualRequested = false
    private var pendingResult: AppUpdateResult?
    private var resultObservation: AnyCancellable?
    private var reservedForRelaunch = false
    private var canShowResult: () -> Bool = { true }
    var onManualResult: ((AppUpdateResult) -> Void)?

    convenience init(model: AppModel) {
        let info = Bundle.main.infoDictionary ?? [:]
        self.init(model: model, engine: Self.configured(info) ? SparkleAppUpdater() : nil,
                  preferences: .standard, version: info["CFBundleShortVersionString"] as? String ?? "",
                  build: info["CFBundleVersion"] as? String ?? "")
    }

    init(model: AppModel, engine: AppUpdateEngine?, preferences: UserDefaults, version: String, build: String) {
        self.model = model
        self.engine = engine
        self.preferences = preferences
        self.version = version
        self.build = build
        super.init()
        engine?.isIdle = { [weak self] in self?.canUpdate == true }
        engine?.canRelaunch = { [weak self] in
            guard let self, self.installing, self.canUpdate else { return false }
            // A Finder request can arrive between starting the download and the final handoff.
            self.reservedForRelaunch = true
            self.model.acceptsNewInput = false
            return true
        }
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

    func addMenuItem(to menu: NSMenu, canShowResult: @escaping () -> Bool) {
        guard engine != nil else { return }
        self.canShowResult = canShowResult
        let item = menu.addItem(withTitle: L10n.text("Check for Updates…"),
                                action: #selector(checkForUpdates), keyEquivalent: "")
        item.target = self
    }

    var hasPendingManualCheck: Bool { manualRequested || pendingResult != nil }

    var canUpdate: Bool {
        model.acceptsNewInput && !model.busy && !model.hasFinderTasks && !model.selectingInput
    }

    var canInstall: Bool {
        guard let engine, !checking, !installing, release?.downloadable == true else { return false }
        return verifiedKey == engine.cacheKey && canUpdate
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        canShowResult() && canUpdate && !installing
    }

    func checkOnLaunch(isDirect: Bool) {
        guard isDirect else { return }
        check(manual: false)
    }

    @objc func checkForUpdates() {
        guard canShowResult(), canUpdate else { return }
        check(manual: true)
    }

    private func reportManualResult(_ result: AppUpdateResult) {
        pendingResult = result
        // Read the final state after a scan, input selection or queue transition.
        resultObservation = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] in
            self?.showPendingResult()
        }
        showPendingResult()
    }

    func showPendingResult() {
        guard let result = pendingResult, canUpdate, canShowResult(), let onManualResult else { return }
        clearPendingResult()
        onManualResult(result)
    }

    private func clearPendingResult() {
        pendingResult = nil
        resultObservation = nil
    }

    private func check(manual: Bool) {
        guard let engine, !installing else { return }
        manualRequested = manual || hasPendingManualCheck
        guard !checking else { return }
        clearPendingResult()
        checking = true
        let key = engine.cacheKey
        verifiedKey = nil
        // A cached version is display-only. Every direct launch still probes the signed feed.
        if !manual, let data = preferences.data(forKey: key),
           let preview = try? PropertyListDecoder().decode(Preview.self, from: data),
           preview.build == build, (0..<86400).contains(Date().timeIntervalSince(preview.checked)) {
            release = preview.release
        }
        engine.check { [weak self] result in
            guard let self else { return }
            let current = self.engine?.cacheKey == key ? result : .unavailable
            self.release = current.release
            if let release = current.release {
                self.verifiedKey = key
                let preview = Preview(build: self.build, checked: Date(), release: release)
                self.preferences.set(try? PropertyListEncoder().encode(preview), forKey: key)
            } else {
                self.preferences.removeObject(forKey: key)
            }
            let notify = self.manualRequested
            self.manualRequested = false
            self.checking = false
            if notify { self.reportManualResult(current) }
        }
    }

    func install(_ requested: AppRelease) {
        guard canInstall, requested == release, let engine, let key = verifiedKey else { return }
        clearPendingResult()
        installing = true
        do {
            try engine.install(requested, offerKey: key) { [weak self] action in
                guard let self else { return }
                if self.reservedForRelaunch {
                    self.reservedForRelaunch = false
                    self.model.acceptsNewInput = true
                }
                self.installing = false
                if action != .keep {
                    self.release = nil
                    self.verifiedKey = nil
                    self.preferences.removeObject(forKey: key)
                    if action == .recheck { self.check(manual: false) }
                }
            }
        } catch {
            installing = false
            reportManualResult(.unavailable)
        }
    }
}
