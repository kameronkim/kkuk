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

    private func title(at index: Int) -> String {
        let method = result.trials[index].method
        if index == 0 && result.trials.count > 1 && method == .lzma2 {
            return L10n.text("LZMA2 (default)")
        }
        return method == .mixed ? "PPMd 16 + LZMA2" : TaskPresentation.methodName(method)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(L10n.text("Result details")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Label(L10n.text("Verified"), systemImage: "checkmark.shield")
                    .foregroundStyle(KkukTheme.secondary)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text(L10n.text("Method"))
                    Text(L10n.text("Dictionary")).gridColumnAlignment(.trailing)
                    Text(L10n.text("Size")).gridColumnAlignment(.trailing)
                }
                .font(.system(size: 11)).foregroundStyle(KkukTheme.secondary)
                ForEach(result.trials.indices, id: \.self) { index in
                    let trial = result.trials[index]
                    let chosen = index == result.selectedIndex
                    GridRow {
                        HStack(spacing: 5) {
                            Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold))
                                .opacity(chosen ? 1 : 0).accessibilityHidden(true)
                            Text(title(at: index))
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Text(trial.dictionaryMiB.map { "\($0) MiB" } ?? "—")
                        Text(TaskPresentation.exactBytes(trial.archiveBytes))
                    }
                    .fontWeight(chosen ? .semibold : .regular)
                    .foregroundStyle(chosen ? KkukTheme.accent : KkukTheme.text)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            if let baseline = result.trials.first, baseline.archiveBytes > result.archiveBytes {
                Rectangle().fill(KkukTheme.line).frame(height: 1)
                HStack {
                    Text(L10n.text("Compared with default")).foregroundStyle(KkukTheme.secondary)
                    Spacer()
                    Text(TaskPresentation.change(from: baseline.archiveBytes, to: result.archiveBytes, exact: true))
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 12)).monospacedDigit()
        .padding(16).frame(width: 400)
        .foregroundStyle(KkukTheme.text).background(KkukTheme.background)
        .preferredColorScheme(.dark)
    }
}
