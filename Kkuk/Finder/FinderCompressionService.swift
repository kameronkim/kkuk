import AppKit
import KkukCore

@MainActor
final class FinderCompressionService: NSObject {
    private let model: AppModel
    private let showCurrentWindow: () -> Void
    private let rejectInput: () -> Void

    init(model: AppModel, rejectInput: @escaping () -> Void, showCurrentWindow: @escaping () -> Void) {
        self.model = model
        self.rejectInput = rejectInput
        self.showCurrentWindow = showCurrentWindow
    }

    @objc func compressWithKkuk(_ pasteboard: NSPasteboard, userData: String?,
                               error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let inputs = Self.inputs(from: pasteboard) else {
            error.pointee = L10n.text("Choose files or folders to compress.") as NSString
            rejectInput()
            return
        }
        // Return to the Services caller immediately; analysis and compression run asynchronously.
        guard model.enqueueFinderInputs(inputs) else {
            error.pointee = L10n.text("Kkuk can’t start compression right now. Try again shortly.") as NSString
            return
        }
        // Immediate starts already present their window through onFinderTaskStarted.
        if !model.pendingFinderRequests.isEmpty { showCurrentWindow() }
    }

    static func inputs(from pasteboard: NSPasteboard) -> [URL]? {
        // AppKit can synthesize a legacy path list that no longer contains the URL hosts.
        let urls: [URL]
        if let items = pasteboard.pasteboardItems, items.contains(where: { $0.types.contains(.fileURL) }) {
            urls = items.compactMap { item in
                item.string(forType: .fileURL).flatMap { URL(string: $0) }
            }
            guard urls.count == items.count else { return nil }
        } else {
            let type = NSPasteboard.PasteboardType("NSFilenamesPboardType")
            guard let paths = pasteboard.propertyList(forType: type) as? [String],
                  paths.allSatisfy({ $0.unicodeScalars.first == "/" }) else { return nil }
            urls = paths.map { URL(filePath: $0, directoryHint: .inferFromPath) }
        }
        guard !urls.isEmpty, urls.allSatisfy(InputScanner.isLocalFileURL) else { return nil }
        return urls
    }
}
