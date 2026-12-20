import AppKit
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let model = AppModel()
    private let completionSound = CompletionSoundPlayer()
    private lazy var appUpdater = AppUpdater(model: model)
    private var window: NSWindow?
    private var progressWindow: NSWindow?
    private enum TerminationState {
        case idle, confirming, cancelling, requested
    }
    private var terminationState: TerminationState = .idle
    private var appIcon: NSImage?
    private var finderService: FinderCompressionService?
    func applicationDidFinishLaunching(_ notification: Notification) {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            appIcon = icon
            NSApplication.shared.applicationIconImage = icon
        }
        let menu = NSMenu()
        let item = NSMenuItem(); menu.addItem(item)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: L10n.text("About Kkuk"), action: #selector(about), keyEquivalent: "")
        appUpdater.addMenuItem(to: appMenu) { [weak self] in
            guard let window = self?.window else { return false }
            return window.isVisible && !window.isMiniaturized && window.attachedSheet == nil
        }
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.text("Quit Kkuk"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.submenu = appMenu
        let fileItem = NSMenuItem(); menu.addItem(fileItem)
        let fileMenu = NSMenu(title: L10n.text("File"))
        fileMenu.addItem(withTitle: L10n.text("Choose File or Folder…"), action: #selector(openInput), keyEquivalent: "o")
        fileItem.submenu = fileMenu
        NSApplication.shared.mainMenu = menu
        model.onFinderTaskStarted = { [weak self] in self?.showServiceWindow() }
        let service = FinderCompressionService(
            model: model,
            rejectInput: { [weak self] in self?.finishRejectedService() },
            showCurrentWindow: { [weak self] in self?.showCurrentWindow() }
        )
        finderService = service
        NSApplication.shared.servicesProvider = service
        // Services launch in the background; show their progress window only after receiving input.
        let direct = (notification.userInfo?[NSApplication.launchIsDefaultUserInfoKey] as? Bool) ?? true
        if direct { showMainWindow() }
        appUpdater.onManualResult = { [weak self] result in self?.showUpdateResult(result) }
        appUpdater.checkOnLaunch(isDirect: direct)
    }
    private func present(_ window: NSWindow) {
        window.deminiaturize(nil)
        window.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        // Leave controls unfocused until the user navigates with the keyboard.
        window.makeFirstResponder(nil)
    }
    func showMainWindow() {
        model.onArchiveSucceeded = { [weak self] in self?.completionSound.play() }
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 400),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.title = L10n.text("Kkuk")
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(KkukTheme.background)
            window.contentView = NSHostingView(rootView: CompressionView(model: model, updater: appUpdater))
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        progressWindow?.orderOut(nil)
        if let window { present(window) }
    }
    private func showCurrentWindow() {
        if let progressWindow, progressWindow.isVisible || progressWindow.isMiniaturized { present(progressWindow) }
        else if let window { present(window) }
    }
    private func showServiceWindow() {
        model.onArchiveSucceeded = { [weak self] in self?.finishSuccessfulService() }
        if progressWindow == nil {
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 440, height: FinderProgressView.height(hasError: false)),
                                 styleMask: [.titled, .closable, .miniaturizable],
                                 backing: .buffered, defer: false)
            panel.title = L10n.text("Kkuk")
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.backgroundColor = NSColor(KkukTheme.background)
            let hostingView = NSHostingView(rootView: FinderProgressView(model: model, close: { [weak self] in self?.closeProgressWindow() }, resize: { [weak self] hasError in self?.resizeProgressWindow(hasError: hasError) }))
            hostingView.sizingOptions = []
            panel.contentView = hostingView
            panel.isReleasedWhenClosed = false
            panel.delegate = self
            panel.center()
            progressWindow = panel
        }
        window?.orderOut(nil)
        if let progressWindow { present(progressWindow) }
    }
    private func resizeProgressWindow(hasError: Bool) {
        guard let progressWindow else { return }
        var frame = progressWindow.frame
        let height = progressWindow.frameRect(forContentRect: NSRect(x: 0, y: 0, width: 440, height: FinderProgressView.height(hasError: hasError))).height
        frame.origin.y = frame.maxY - height
        frame.size.height = height
        progressWindow.setFrame(frame, display: true)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if model.busy || !model.acceptsNewInput || progressWindow?.isVisible == true || progressWindow?.isMiniaturized == true {
            showCurrentWindow()
        }
        else { showMainWindow() }
        return false
    }
    @objc func openInput() {
        guard model.canChooseInput else { showCurrentWindow(); return }
        if model.chooseInput() { showMainWindow() }
    }
    func windowDidBecomeKey(_ notification: Notification) { appUpdater.showPendingResult() }
    func windowDidDeminiaturize(_ notification: Notification) { appUpdater.showPendingResult() }
    func applicationDidUnhide(_ notification: Notification) { appUpdater.showPendingResult() }
    func windowDidEndSheet(_ notification: Notification) {
        // AppKit may still report the old sheet as attached during this notification.
        DispatchQueue.main.async { [weak self] in self?.appUpdater.showPendingResult() }
    }
    private func showUpdateResult(_ result: AppUpdateResult) {
        guard let window else { return }
        let alert = NSAlert()
        switch result {
        case .available(let release):
            alert.messageText = L10n.format("Kkuk %@ is available.", release.version)
            alert.informativeText = L10n.format("Current version %@", appUpdater.version)
            if release.downloadable {
                alert.addButton(withTitle: L10n.text("Update"))
                alert.addButton(withTitle: L10n.text("Cancel"))
            }
        case .current:
            alert.messageText = L10n.text("Kkuk is up to date.")
        case .incompatible:
            alert.messageText = L10n.text("No updates are available for this Mac.")
        case .pendingUpdate:
            alert.messageText = L10n.text("A previous update is pending.")
            alert.addButton(withTitle: L10n.text("Check Again"))
            alert.addButton(withTitle: L10n.text("Cancel"))
        case .unavailable:
            alert.messageText = L10n.text("Couldn’t check for updates.")
        }
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            if let release = result.release, release.downloadable { self?.appUpdater.install(release) }
            else if result == .pendingUpdate { self?.appUpdater.checkForUpdates() }
        }
    }
    @objc func about() {
        NSApplication.shared.orderFrontStandardAboutPanel(options: [
            .applicationName: L10n.text("Kkuk"), .applicationVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
            .applicationIcon: NSApplication.shared.applicationIconImage as Any,
            .credits: NSAttributedString(string: L10n.text("Press down. Pack smaller.") + "\n7-Zip 26.03 © Igor Pavlov\nhttps://7-zip.org\n" + L10n.text("Licenses are included in the app’s Resources/Licenses folder."))
        ])
    }
    func finishRejectedService() {
        // Return the Services error before ending a windowless background launch.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.window == nil, self.progressWindow == nil,
                  !self.model.busy, self.model.acceptsNewInput, self.terminationState == .idle else { return }
            self.closeProgressWindow()
        }
    }
    private func finishSuccessfulService() {
        completionSound.play()
        guard model.canFinishSession, terminationState == .idle else { return }
        // Keep accepting Finder requests during playback. A new scan clears the old result.
        completionSound.whenFinished { [weak self] in
            guard let self, self.terminationState == .idle, self.model.canFinishSession,
                  !self.model.selectingInput else { return }
            // Finder hides the main window, including any update sheet awaiting a response.
            if self.appUpdater.hasPendingManualCheck || self.window?.attachedSheet != nil {
                self.showMainWindow()
                self.appUpdater.showPendingResult()
            } else {
                self.closeProgressWindow()
            }
        }
    }
    func closeProgressWindow() {
        guard terminationState == .idle else { return }
        NSApplication.shared.terminate(nil)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        terminationReply(confirm: confirmQuit) { sender.reply(toApplicationShouldTerminate: true) }
    }
    private func confirmQuit(_ message: String) -> Bool {
        let alert = NSAlert()
        if let appIcon { alert.icon = appIcon.copy() as? NSImage }
        alert.messageText = message
        if model.busy {
            alert.informativeText = L10n.text("The original will be kept. Temporary archives will be removed before quitting.")
        }
        alert.addButton(withTitle: L10n.text("Keep Working"))
        alert.addButton(withTitle: L10n.text("Cancel and Quit"))
        return alert.runModal() == .alertSecondButtonReturn
    }
    func terminationReply(confirm: (String) -> Bool, reply: @escaping () -> Void) -> NSApplication.TerminateReply {
        switch terminationState {
        case .cancelling: return .terminateLater
        case .confirming: return .terminateCancel
        case .requested: return .terminateNow
        case .idle: break
        }
        let wasBusy = model.busy
        let hasQueue = !model.pendingFinderRequests.isEmpty
        model.acceptsNewInput = false
        if model.hasUnfinishedWork {
            terminationState = .confirming
            let message = wasBusy
                ? L10n.text(hasQueue ? "Cancel the current and queued tasks and quit?" : "Cancel the current task and quit?")
                : L10n.text("Cancel queued tasks and quit?")
            guard confirm(message) else {
                terminationState = .idle
                model.acceptsNewInput = true
                // Work can finish during runModal. Preserve a queue already paused before the alert.
                if wasBusy, !model.busy {
                    DispatchQueue.main.async { self.model.advanceIfReady() }
                }
                return .terminateCancel
            }
        }
        terminationState = .requested
        model.discardFinderQueue()
        if model.busy {
            terminationState = .cancelling
            model.onTaskFinished = { [weak self, weak model] in
                model?.onTaskFinished = nil
                self?.terminationState = .requested
                reply()
            }
            model.cancel()
            return .terminateLater
        }
        return .terminateNow
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === progressWindow { closeProgressWindow() }
        else { NSApplication.shared.terminate(nil) }
        return false
    }
}
