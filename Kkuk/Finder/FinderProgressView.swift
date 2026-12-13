import SwiftUI

struct FinderProgressView: View {
    @ObservedObject var model: AppModel
    let close: () -> Void
    let resize: (Bool) -> Void

    static func height(hasError: Bool) -> CGFloat { hasError ? 92 : 64 }

    private var status: String {
        if model.scanning && !model.isCancelling { return L10n.text("Checking input…") }
        if let result = model.result {
            return TaskPresentation.change(from: result.originalBytes, to: result.archiveBytes)
        }
        return model.status
    }

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: model.selectedInputCount > 1 ? "doc.on.doc.fill" : (model.selectedIsDirectory ? "folder.fill" : "doc.fill"))
                .font(.system(size: 24)).foregroundStyle(KkukTheme.secondary)
                .frame(width: 28).padding(.top, 13)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(verbatim: model.selectedInputCount > 1 ? L10n.format("%d items", model.selectedInputCount) : (model.selectedInput?.lastPathComponent ?? L10n.text("Kkuk")))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if model.hasFinderTasks {
                        FinderQueueButton(model: model)
                    }
                    Button(action: close) { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(KkukTheme.secondary)
                        .help(L10n.text(model.hasUnfinishedWork ? "Cancel and Quit" : "Close"))
                        .accessibilityLabel(L10n.text(model.hasUnfinishedWork ? "Cancel and Quit" : "Close"))
                }
                OperationDivider(busy: model.busy && (!model.scanning || model.showsScanGauge), progress: model.progress)
                    .frame(height: 2)
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(status).font(.system(size: 11)).monospacedDigit().lineLimit(1)
                        if let error = model.error {
                            HStack(alignment: .top, spacing: 6) {
                                Text(error).font(.system(size: 10)).lineLimit(2)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let path = model.errorRelativePath {
                                    ErrorDetailsButton(relativePath: path).font(.system(size: 10))
                                }
                            }
                        }
                    }.foregroundStyle(KkukTheme.secondary)
                    Spacer(minLength: 0)
                    switch model.operationAction {
                    case .cancel:
                        if let progress = model.progress, !model.isCancelling {
                            Text("\(Int(min(max(progress, 0), 1) * 100))%")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(KkukTheme.secondary)
                        }
                        Button(L10n.text("Cancel current task"), action: model.cancelCurrentTask)
                            .buttonStyle(.plain).font(.system(size: 10))
                            .disabled(!model.canCancelCurrentTask)
                    case .resumeQueue:
                        Button(L10n.text("Continue queue")) { model.resumeFinderQueue() }
                            .buttonStyle(.plain).font(.system(size: 10))
                    case .reveal:
                        Button(L10n.text("Show in Finder"), action: model.reveal)
                            .buttonStyle(.plain).font(.system(size: 10))
                    case .compress:
                        EmptyView()
                    }
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .frame(width: 440, height: Self.height(hasError: model.error != nil), alignment: .center)
        .foregroundStyle(KkukTheme.text).background(KkukTheme.background)
        .preferredColorScheme(.dark)
        .onChange(of: model.error) { _, error in resize(error != nil) }
    }
}
