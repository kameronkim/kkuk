import SwiftUI
import KkukCore

struct CompressionDetailsButton: View {
    let result: ArchiveResult
    @State private var showingDetails = false

    var body: some View {
        Button { showingDetails.toggle() } label: {
            HStack(spacing: 4) {
                Text(L10n.text("Result details"))
                Image(systemName: "chevron.down").font(.system(size: 9))
            }
            .font(.system(size: 12))
            .foregroundStyle(KkukTheme.accent)
        }
        .buttonStyle(.plain)
        .fixedSize()
        .popover(isPresented: $showingDetails) {
            CompressionDetailsView(result: result)
        }
        .onChange(of: result.url) { _, _ in showingDetails = false }
    }
}

struct CompressionDetailsView: View {
    let result: ArchiveResult

    var methodName: String {
        if let order = result.method.order {
            return result.hasBinaryGroup ? "PPMd \(order) + LZMA2" : "PPMd \(order)"
        }
        if case .delta(let distance) = result.method { return "LZMA2 · Delta \(distance)" }
        let properties = result.method.lzma2Properties
        return properties.isEmpty ? "LZMA2" : "LZMA2 · " + properties.joined(separator: " ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(L10n.text("Result details")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Label(L10n.text("Verified"), systemImage: "checkmark.shield")
                    .foregroundStyle(KkukTheme.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                row("Method", methodName)
                if let model = result.method.modelMiB {
                    row("Model limit", "\(model) MiB")
                }
                if let dictionary = result.dictionaryMiB {
                    row("Dictionary limit", "\(dictionary) MiB")
                }
                row("Original size", TaskPresentation.exactBytes(result.originalBytes))
                row("Archive size", TaskPresentation.exactBytes(result.archiveBytes))
            }
        }
        .font(.system(size: 12)).monospacedDigit()
        .padding(16).frame(width: 310)
        .foregroundStyle(KkukTheme.text).background(KkukTheme.background)
        .preferredColorScheme(.dark)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(L10n.text(label)).foregroundStyle(KkukTheme.secondary)
            Text(verbatim: value).frame(maxWidth: .infinity, alignment: .trailing)
        }
        .accessibilityElement(children: .combine)
    }
}
