import SwiftUI

/// Details occupy a bounded popover so long paths cannot resize task rows.
struct ErrorDetailsButton: View {
    let relativePath: String
    @State private var showingDetails = false

    var body: some View {
        Button(L10n.text("Details")) { showingDetails.toggle() }
            .buttonStyle(.plain)
            .fixedSize()
            .accessibilityLabel(L10n.text("Show unsupported item"))
            .help(L10n.text("Show unsupported item"))
            .popover(isPresented: $showingDetails) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.text("Unsupported item"))
                        .font(.system(size: 12, weight: .semibold))
                    ScrollView {
                        Text(verbatim: relativePath)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 120)
                }
                .padding(14).frame(width: 300)
                .foregroundStyle(KkukTheme.text).background(KkukTheme.background)
                .preferredColorScheme(.dark)
            }
            .onChange(of: relativePath) { _, _ in showingDetails = false }
    }
}
