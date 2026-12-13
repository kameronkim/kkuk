import AppKit
import KkukCore
import UniformTypeIdentifiers

/// Native selection only. AppModel decides whether the input may start a task.
@MainActor
final class InputSelectionController {
    private var pendingDrop: UUID? {
        willSet { if !choosing && (pendingDrop == nil) != (newValue == nil) { selectionWillChange?() } }
    }
    private var choosing = false {
        willSet { if pendingDrop == nil && choosing != newValue { selectionWillChange?() } }
    }
    var selectionWillChange: (() -> Void)?
    var isSelecting: Bool { choosing || pendingDrop != nil }

    func invalidatePendingDrop() { pendingDrop = nil }

    func load(_ providers: [NSItemProvider], receive: @escaping @MainActor (URL?) -> Void) -> Bool {
        guard providers.count == 1, let provider = providers.first else {
            invalidatePendingDrop()
            receive(nil)
            return false
        }
        let finish = beginDrop(receive)
        provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
            let url = error == nil ? Self.fileURL(from: item) : nil
            DispatchQueue.main.async { finish(url) }
        }
        return true
    }

    // Only the most recent request may deliver a URL or end the pending state.
    func beginDrop(_ receive: @escaping @MainActor (URL?) -> Void) -> @MainActor (URL?) -> Void {
        let request = UUID()
        pendingDrop = request
        return { [weak self] url in
            guard let self, self.pendingDrop == request else { return }
            self.pendingDrop = nil
            receive(url)
        }
    }

    nonisolated static func fileURL(from item: NSSecureCoding?) -> URL? {
        let url: URL?
        if let data = item as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
        else if let value = item as? URL { url = value }
        else { url = nil }
        guard let url, InputScanner.isLocalFileURL(url) else { return nil }
        return url
    }
    func choose() -> URL? {
        choosing = true
        defer { choosing = false }
        invalidatePendingDrop()
        let panel = NSOpenPanel()
        panel.title = L10n.text("Choose a file or folder to compress")
        panel.prompt = L10n.text("Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        return panel.runModal() == .OK ? panel.url : nil
    }
}
