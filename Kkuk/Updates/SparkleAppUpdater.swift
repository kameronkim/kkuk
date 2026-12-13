import AppKit
import CryptoKit
import Sparkle

enum AppInstallOfferAction {
    case keep, discard, recheck
}

// Keep the exact archive behind a displayed version in memory, never in the preview cache.
struct SignedUpdate: Equatable {
    let release: AppRelease
    let url: URL
    let signature: String

    init?(item: SUAppcastItem) {
        guard item.signingValidationStatus == .succeeded, !item.isInformationOnlyUpdate,
              let url = item.fileURL,
              let enclosure = item.propertiesDictionary["enclosure"] as? [String: Any],
              let signature = enclosure["sparkle:edSignature"] as? String,
              Data(base64Encoded: signature)?.count == 64 else { return nil }
        release = AppRelease(version: item.displayVersionString, build: item.versionString, downloadable: true)
        self.url = url
        self.signature = signature
    }
}

@MainActor
final class AppInstallDriver: SPUStandardUserDriver {
    var requested: SignedUpdate?
    var isIdle: (() -> Bool)?
    private(set) var accepted = false
    private(set) var action: AppInstallOfferAction = .keep

    func validate(_ item: SUAppcastItem) throws {
        guard let found = SignedUpdate(item: item) else {
            action = .discard
            throw NSError(domain: "Kkuk.AppUpdate", code: 1, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("The update signature could not be verified.")
            ])
        }
        guard requested == found else {
            action = .recheck
            throw NSError(domain: "Kkuk.AppUpdate", code: 2, userInfo: [
                NSLocalizedDescriptionKey: L10n.text("The update changed. Checking again.")
            ])
        }
    }

    func accept(_ item: SUAppcastItem) -> Bool {
        accepted = action == .keep && isIdle?() == true && (try? validate(item)) != nil
        return accepted
    }

    // The user already chose this specific release in Kkuk. Keep Sparkle's progress and error UI.
    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        super.dismissUpdateInstallation()
        reply(accept(appcastItem) ? .install : .dismiss)
    }

    override func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // At this stage .skip cancels installation. Dismissing would still install on quit.
        reply(accepted && isIdle?() == true ? .install : .skip)
    }

    func finish(error: NSError?) -> AppInstallOfferAction {
        defer { accepted = false; requested = nil; action = .keep }
        guard action == .keep, let error, error.domain == SUSparkleErrorDomain else { return action }
        if error.code == SUError.noUpdateError.rawValue { return .recheck }
        // Sparkle wraps invalid feed signatures in an appcast parse error.
        let cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
        if error.code == SUError.validationError.rawValue ||
            (error.code == SUError.appcastParseError.rawValue && cause?.domain == SUSparkleErrorDomain &&
             cause?.code == Int(SUError.validationError.rawValue)) { return .discard }
        return .keep
    }
}

@MainActor
final class SparkleAppUpdater: NSObject, AppUpdateEngine, SPUUpdaterDelegate {
    private let bundle: Bundle
    private let feed: String
    let cacheKey: String
    private lazy var driver = AppInstallDriver(hostBundle: bundle, delegate: nil)
    private lazy var updater = makeUpdater()
    private var started = false
    private var checking: ((AppUpdateResult) -> Void)?
    private var installing: ((AppInstallOfferAction) -> Void)?
    private var result: AppUpdateResult = .unavailable
    private var freshItem: SUAppcastItem?
    private var offer: SignedUpdate?
    var isIdle: (() -> Bool)? {
        get { driver.isIdle }
        set { driver.isIdle = newValue }
    }
    var canRelaunch: (() -> Bool)?

    init(bundle: Bundle = .main) {
        self.bundle = bundle
        feed = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? ""
        let identifier = SHA256.hash(data: Data((feed + "|" + key).utf8))
        cacheKey = "appUpdate." + Data(identifier).base64EncodedString()
    }

    private func makeUpdater() -> SPUUpdater {
        SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
    }

    // Use the packaged feed even if a previous Sparkle version stored an override in defaults.
    func feedURLString(for updater: SPUUpdater) -> String? { feed }

    func check(_ completed: @escaping (AppUpdateResult) -> Void) {
        guard checking == nil, installing == nil, !updater.sessionInProgress else {
            completed(.unavailable)
            return
        }
        offer = nil
        if !started {
            do { try updater.start() } catch { completed(.unavailable); return }
            started = true
        }
        result = .unavailable
        checking = completed
        updater.checkForUpdateInformation()
    }

    func install(_ release: AppRelease, offerKey: String,
                 completed: @escaping (AppInstallOfferAction) -> Void) throws {
        guard checking == nil, installing == nil, !updater.sessionInProgress else {
            throw CocoaError(.featureUnsupported)
        }
        guard offerKey == cacheKey, let offer, offer.release == release else {
            completed(.recheck)
            return
        }
        guard updater.canCheckForUpdates, isIdle?() == true else { completed(.keep); return }
        driver.requested = offer
        installing = completed
        updater.checkForUpdates()
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updater === self.updater else { throw CocoaError(.userCancelled) }
        if updateCheck == .updateInformation, checking != nil { return }
        if updateCheck == .updates, installing != nil { return }
        throw CocoaError(.userCancelled)
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        if updateCheck == .updates { try driver.validate(item) }
        // This delegate call is skipped when resuming an earlier download.
        freshItem = item
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        guard checking != nil else { return }
        guard item === freshItem else { result = .pendingUpdate; return }
        if let signed = SignedUpdate(item: item) {
            offer = signed
            result = .available(signed.release)
        } else if item.signingValidationStatus == .succeeded && item.isInformationOnlyUpdate {
            result = .available(AppRelease(version: item.displayVersionString, build: item.versionString, downloadable: false))
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        updater === self.updater && driver.accepted && installing != nil && canRelaunch?() == true
    }

    private static func checkResult(for error: NSError) -> AppUpdateResult {
        guard error.domain == SUSparkleErrorDomain, error.code == SUError.noUpdateError.rawValue,
              let reason = error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber else { return .unavailable }
        switch SPUNoUpdateFoundReason(rawValue: reason.int32Value) {
        case .onLatestVersion, .onNewerThanLatestVersion: return .current
        case .systemIsTooOld, .systemIsTooNew, .hardwareDoesNotSupportARM64: return .incompatible
        default: return .unavailable
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        guard updater === self.updater else { return }
        freshItem = nil
        if updateCheck == .updates {
            let completed = installing
            installing = nil
            let action = driver.finish(error: error as NSError?)
            if action != .keep { offer = nil }
            completed?(action)
        } else if updateCheck == .updateInformation {
            let completed = checking
            checking = nil
            if let error = error as NSError? {
                offer = nil
                result = Self.checkResult(for: error)
            } else if case .pendingUpdate = result {
                // A retry must obtain its own signed offer instead of using an in-memory deferred item.
                self.updater = makeUpdater()
                started = false
            }
            completed?(result)
        }
    }
}
