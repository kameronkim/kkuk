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

    // Different file groups can share one label. Keep the first row's position and break ties by trial order.
    var displayedIndices: [Int] {
        var rows: [Int] = []
        for (index, trial) in result.trials.enumerated() {
            if let row = rows.firstIndex(where: {
                let other = result.trials[$0]
                return other.method == trial.method && other.dictionaryMiB == trial.dictionaryMiB
            }) {
                if trial.archiveBytes < result.trials[rows[row]].archiveBytes { rows[row] = index }
            } else {
                rows.append(index)
            }
        }
        return rows
    }

    private func title(at index: Int) -> String {
        switch result.trials[index].method {
        case .lzma2:
            return index == 0 && result.trials.count > 1 ? L10n.text("LZMA2 (default)") : "LZMA2"
        case .lzma2LC4: return "LZMA2 · lc=4"
        case .ppmd16: return "PPMd 16"
        case .mixed: return "PPMd 16 + LZMA2"
        }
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
                ForEach(displayedIndices, id: \.self) { index in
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
