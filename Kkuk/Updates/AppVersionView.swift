import SwiftUI

struct AppVersionView: View {
    let version: String
    let release: AppRelease?
    let canInstall: Bool
    let installing: Bool
    let install: (AppRelease) -> Void

    static func notesURL(_ version: String) -> URL? {
        guard version.wholeMatch(of: #/[0-9]+\.[0-9]+\.[0-9]+/#) != nil else { return nil }
        return KkukTheme.githubURL.appending(path: "releases/tag/v" + version)
    }

    var body: some View {
        HStack(spacing: 7) {
            if !version.isEmpty { versionLink(version, color: KkukTheme.secondary) }
            if let release {
                Text("→").foregroundStyle(KkukTheme.secondary).accessibilityHidden(true).fixedSize()
                versionLink(release.version, color: KkukTheme.accent)
                if release.downloadable {
                    Button { install(release) } label: {
                        Text(L10n.text(installing ? "Updating…" : "Update"))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 10).frame(minHeight: 24)
                            .foregroundStyle(KkukTheme.accent)
                            .background(KkukTheme.accent.opacity(0.07))
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(KkukTheme.accent.opacity(0.48)))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                    .disabled(!canInstall)
                    .padding(.leading, 4)
                }
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .lineLimit(1)
    }

    @ViewBuilder private func versionLink(_ value: String, color: Color) -> some View {
        if let url = Self.notesURL(value) {
            Link(destination: url) {
                Text(verbatim: value).foregroundStyle(color).frame(minHeight: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.format("Release notes for Kkuk %@", value))
            .accessibilityLabel(L10n.format("Release notes for Kkuk %@", value))
        } else {
            Text(verbatim: String(value.prefix(16))).foregroundStyle(color)
        }
    }
}
