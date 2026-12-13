import AppKit
import KkukCore
import SwiftUI
import UniformTypeIdentifiers

struct CompressionView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var updater: AppUpdater
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dragging = false
    @State private var targetHovered = false
    @State private var githubHovered = false
    private enum Control: Hashable { case target, operation, github }
    @FocusState private var focusedControl: Control?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 13) {
                        Text(L10n.text("Kkuk")).font(.system(size: 40, weight: .bold)).tracking(-1.2)
                            .fixedSize()
                        AppVersionView(version: updater.version, release: updater.release,
                                       canInstall: updater.canInstall, installing: updater.installing,
                                       install: updater.install)
                            .offset(y: 4)
                    }
                    Text(L10n.text("Press down. Pack smaller.")).font(.system(size: 12)).foregroundStyle(KkukTheme.secondary)
                }
                .layoutPriority(1)
                Spacer()
                Text(L10n.text("Compression priority")).font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(KkukTheme.secondary)
                    .fixedSize()
                    .padding(.top, 7)
            }.padding(.bottom, 26)
            Button(action: { model.chooseInput() }) {
                HStack(spacing: 12) {
                    Image(systemName: model.selectedInput == nil ? "plus.square.dashed" : (model.selectedIsDirectory ? "folder.fill" : "doc.fill"))
                        .font(.system(size: 20)).foregroundStyle(KkukTheme.accent).frame(width: 24)
                    VStack(alignment: .leading, spacing: 4) {
                        // Keep names verbatim. A single-line label can stop at U+2028 or U+2029.
                        // These separators are valid in archives and need no special handling.
                        Text(verbatim: model.selectedInput?.lastPathComponent ?? L10n.text("Drop a file or folder here"))
                            .font(.system(size: 14, weight: .medium)).foregroundStyle(KkukTheme.text)
                            .lineLimit(1).truncationMode(.middle)
                        if let metadata = inputMetadata {
                            Text(metadata)
                                .font(.system(size: 11)).foregroundStyle(KkukTheme.secondary)
                                .lineLimit(1)
                                .contentTransition(.opacity)
                                .animation(reduceMotion ? nil : .easeOut(duration: 0.1), value: metadata)
                        }
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(KkukTheme.secondary)
                }.padding(.horizontal, 2).frame(height: 66).frame(maxWidth: .infinity, alignment: .leading)
                    .background(!model.busy && (dragging || targetHovered) ? KkukTheme.text.opacity(0.025) : Color.clear)
                    .overlay(alignment: .top) { Rectangle().fill(dragging && !model.busy ? KkukTheme.accent : KkukTheme.line).frame(height: 1) }
                    .overlay(alignment: .bottom) { Rectangle().fill(dragging && !model.busy ? KkukTheme.accent : KkukTheme.line).frame(height: 1) }
                    .overlay { if focusedControl == .target { Rectangle().stroke(KkukTheme.accent, lineWidth: 2) } }
                    .contentShape(Rectangle())
                    .opacity(model.busy && !model.scanning ? 0.7 : 1)
            }.buttonStyle(InputRowStyle()).disabled(!model.canChooseInput)
                .focusable()
                .focused($focusedControl, equals: .target)
                .onHover { targetHovered = $0 }
                .animation(.easeOut(duration: 0.14), value: targetHovered)
                .accessibilityLabel(model.selectedInput == nil ? L10n.text("Choose a file or folder to compress") : L10n.text("Choose another file or folder"))
            compressionInfo.frame(height: 44, alignment: .topLeading).padding(.top, 18)
            Spacer(minLength: 0)
            operationArea
            footer
        }.padding(.horizontal, 28).padding(.top, 24).padding(.bottom, 18)
            .frame(width: 560, height: 400)
            .foregroundStyle(KkukTheme.text).background(KkukTheme.background)
            .preferredColorScheme(.dark)
            .onDrop(of: [UTType.fileURL.identifier], isTargeted: $dragging) { providers in
                guard providers.count == 1, let provider = providers.first else { return false }
                return model.loadDroppedInput(provider)
            }
    }
    var inputMetadata: String? {
        if let snapshot = model.snapshot {
            return snapshot.isDirectory ? L10n.format(snapshot.fileCount == 1 ? "%@ · %@ file" : "%@ · %@ files", TaskPresentation.bytes(snapshot.totalBytes), snapshot.fileCount.formatted()) : TaskPresentation.bytes(snapshot.totalBytes)
        }
        guard model.selectedInput != nil else { return L10n.text("Or click to choose.") }
        guard model.scanning else { return nil }
        return model.selectedIsDirectory ? L10n.text("Checking size and file count…") : L10n.text("Checking size…")
    }
    private var compressionInfo: some View {
        HStack(alignment: .firstTextBaseline, spacing: 16) {
            Text(L10n.text(model.result == nil ? "Method" : "Compression result"))
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(KkukTheme.secondary).frame(width: 78, alignment: .leading)
            if let result = model.result {
                VStack(alignment: .leading, spacing: 5) {
                    Text(TaskPresentation.change(from: result.originalBytes, to: result.archiveBytes))
                        .font(.system(size: 16, weight: .semibold))
                        .lineLimit(1).minimumScaleFactor(0.85)
                    Text(TaskPresentation.sizes(from: result.originalBytes, to: result.archiveBytes))
                        .font(.system(size: 11)).foregroundStyle(KkukTheme.secondary)
                        .lineLimit(1).minimumScaleFactor(0.85)
                }
                .monospacedDigit()
                .accessibilityElement(children: .combine)
                Spacer(minLength: 0)
                CompressionDetailsButton(result: result)
            } else {
                Text(L10n.text("Automatic")).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 0)
            }
        }
    }

    private var operationArea: some View {
        VStack(alignment: .leading, spacing: 0) {
            OperationDivider(busy: model.busy && (!model.scanning || model.showsScanGauge), progress: model.progress)
                .frame(height: 2).padding(.top, 20).padding(.bottom, 14)
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        if !model.status.isEmpty {
                            Text(model.status).font(.system(size: 13, weight: .semibold)).monospacedDigit()
                                .lineLimit(1).layoutPriority(1)
                        }
                        if model.hasFinderTasks { FinderQueueButton(model: model) }
                    }
                    if let error = model.error {
                        HStack(alignment: .top, spacing: 6) {
                            Text(error).font(.system(size: 11))
                                .fixedSize(horizontal: false, vertical: true).lineLimit(2)
                                .accessibilityLabel(L10n.format("Compression error: %@", error))
                            if let path = model.errorRelativePath {
                                ErrorDetailsButton(relativePath: path).font(.system(size: 11))
                            }
                        }.foregroundStyle(KkukTheme.secondary)
                    } else if let result = model.result {
                        Text(verbatim: result.url.lastPathComponent)
                            .font(.system(size: 11)).foregroundStyle(KkukTheme.secondary)
                            .lineLimit(1).truncationMode(.middle)
                    } else if let best = model.feedback?.bestBytes, let snapshot = model.snapshot, !model.isCancelling {
                        Text(TaskPresentation.sizes(from: snapshot.totalBytes, to: best))
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(KkukTheme.secondary)
                            .accessibilityLabel(L10n.format("Smallest verified size: %@", TaskPresentation.bytes(best)))
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if let progress = model.progress, !model.isCancelling {
                    Text("\(Int(progress * 100))%").font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(KkukTheme.secondary).accessibilityHidden(true)
                }
                Group {
                    switch model.operationAction {
                    case .cancel:
                        Button(L10n.text("Cancel"), action: model.cancelCurrentTask)
                            .buttonStyle(QuietActionStyle(secondary: true, focused: focusedControl == .operation))
                            .disabled(!model.canCancelCurrentTask)
                            .help(L10n.text("Cancel current task")).accessibilityLabel(L10n.text("Cancel current task"))
                    case .resumeQueue:
                        Button(L10n.text("Continue queue")) { model.resumeFinderQueue() }
                            .buttonStyle(QuietActionStyle(focused: focusedControl == .operation))
                    case .reveal:
                        Button(L10n.text("Show in Finder"), action: model.reveal)
                            .buttonStyle(QuietActionStyle(focused: focusedControl == .operation))
                    case .compress:
                        Button(L10n.text("Compress"), action: model.start)
                            .buttonStyle(QuietActionStyle(focused: focusedControl == .operation))
                            .disabled(!model.canStart).keyboardShortcut(.defaultAction)
                    }
                }.focusable().focused($focusedControl, equals: .operation).frame(width: 112, alignment: .trailing)
            }.frame(height: 54, alignment: .top)
        }
    }
    private var footer: some View {
        VStack(spacing: 10) {
            Rectangle().fill(KkukTheme.line).frame(height: 1)
            HStack {
                Button { NSWorkspace.shared.open(KkukTheme.githubURL) } label: {
                    Text("GitHub ↗")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(githubHovered || focusedControl == .github ? KkukTheme.accent : KkukTheme.secondary)
                        .frame(minHeight: 24).contentShape(Rectangle())
                        .overlay { if focusedControl == .github { Rectangle().stroke(KkukTheme.accent, lineWidth: 1).padding(-3) } }
                }.buttonStyle(InputRowStyle())
                    .focusable()
                    .focused($focusedControl, equals: .github)
                    .onHover { githubHovered = $0 }
                    .animation(.easeOut(duration: 0.14), value: githubHovered)
                    .accessibilityLabel(L10n.text("Open Kkuk on GitHub"))
                    .help(KkukTheme.githubURL.absoluteString)
                Spacer()
                Text("Kkuk · macOS").font(.system(size: 10, design: .monospaced)).foregroundStyle(KkukTheme.secondary)
            }
        }.padding(.top, 10)
    }
}
