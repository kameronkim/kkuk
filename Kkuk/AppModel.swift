import AppKit
import Combine
import KkukCore
import KkukFinderSession

@MainActor
final class AppModel: ObservableObject {
    private struct InputSelection {
        let inputs: [URL]
        let count: Int
        let isDirectory: Bool
        let isValidated: Bool
        // A failed rescan invalidates totals but keeps previously validated URLs for retry.
        var snapshot: InputSnapshot?

        init(scanning inputs: [URL]) {
            self.inputs = inputs
            count = Set(inputs).count
            // Use only the URL hint on the main actor. The scan supplies the actual type.
            isDirectory = inputs.first?.hasDirectoryPath == true
            isValidated = false
        }

        init(_ snapshot: InputSnapshot) {
            inputs = snapshot.inputs
            count = snapshot.inputs.count
            isDirectory = snapshot.isDirectory
            isValidated = true
            self.snapshot = snapshot
        }
    }

    @Published private var selection: InputSelection?
    var selectedInput: URL? { selection?.inputs.first }
    var selectedIsDirectory: Bool { selection?.isDirectory ?? false }
    var selectedInputCount: Int { selection?.count ?? 1 }
    var snapshot: InputSnapshot? { selection?.snapshot }

    private enum OperationState {
        case idle
        case scanning(ProcessRunner)
        case compressing(ArchiveJob)
        case cancelling(continueQueue: Bool)
    }
    @Published private var operation = OperationState.idle
    var busy: Bool {
        if case .idle = operation { return false }
        return true
    }
    var scanning: Bool {
        if case .scanning = operation { return true }
        return false
    }
    var isCancelling: Bool {
        if case .cancelling = operation { return true }
        return false
    }
    enum OperationAction { case compress, cancel, resumeQueue, reveal }
    var operationAction: OperationAction {
        if busy { return .cancel }
        if !pendingFinderRequests.isEmpty { return .resumeQueue }
        return result == nil ? .compress : .reveal
    }
    var hasUnfinishedWork: Bool { busy || !pendingFinderRequests.isEmpty }

    @Published private(set) var showsScanGauge = false
    private var scanGaugeTask: DispatchWorkItem?
    private let inputSelection = InputSelectionController()
    @Published var acceptsNewInput = true
    @Published private(set) var status = ""
    @Published private(set) var feedback: ArchiveProgress?
    var progress: Double? { feedback?.fraction }
    private struct TaskFailure {
        let message: String
        let relativePath: String?
        let finderRequestID: UUID?

        init(_ cause: Error, finderRequestID: UUID? = nil) {
            message = TaskPresentation.userFacingError(cause)
            relativePath = TaskPresentation.unsupportedItemPath(cause)
            self.finderRequestID = finderRequestID
        }
    }
    @Published private var failure: TaskFailure?
    var error: String? { failure?.message }
    var errorRelativePath: String? { failure?.relativePath }
    @Published private(set) var result: ArchiveResult?
    @Published private var finderSession = FinderTaskSession()
    var pendingFinderRequests: [FinderCompressionRequest] { finderSession.pending }
    var failedFinderRequests: [FailedFinderRequest] { finderSession.failures }
    private let memoryBudget: @Sendable () -> UInt64
    let engine: URL
    var onFinderTaskStarted: (() -> Void)?
    var onTaskFinished: (() -> Void)?
    var onArchiveSucceeded: (() -> Void)?
    let completionSound = CompletionSoundPlayer()

    init(engine: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/7zz"),
         memoryBudget: @escaping @Sendable () -> UInt64 = { MemoryBudget.current() }) {
        self.engine = engine
        self.memoryBudget = memoryBudget
        inputSelection.selectionWillChange = { [weak self] in self?.objectWillChange.send() }
    }
    var selectingInput: Bool { inputSelection.isSelecting }
    var hasFinderTasks: Bool { finderSession.hasTasks }
    var canRetryFailedRequest: Bool { !busy && acceptsNewInput }
    var canFinishSession: Bool {
        finderSession.canFinish(busy: busy, acceptsInput: acceptsNewInput, hasResult: result != nil)
    }
    @discardableResult
    func retryFailedFinderRequest(id: UUID) -> Bool {
        guard canRetryFailedRequest, let request = finderSession.startRetry(id: id) else { return false }
        // Keep the failure visible until this exact request succeeds. Start with URLs,
        // never the old snapshot or preset, so source and memory are checked again.
        startFinderRequest(request)
        return true
    }
    func canDismissFailedFinderRequest(id: UUID) -> Bool {
        acceptsNewInput && finderSession.canDismiss(id: id)
    }
    @discardableResult
    func dismissFailedFinderRequest(id: UUID) -> Bool {
        guard acceptsNewInput, finderSession.dismiss(id: id) else { return false }
        // Clear only the displayed error owned by this record. Other failures and
        // errors (including manual input errors) remain untouched.
        if failure?.finderRequestID == id {
            failure = nil
            status = ""
        }
        // Exclusion never resumes waiting work or creates a successful result.
        finishCompletedWork()
        return true
    }
    // Only URLs wait in the queue. Scan and choose a memory budget at execution time.
    @discardableResult
    func enqueueFinderInputs(_ inputs: [URL]) -> Bool {
        guard acceptsNewInput, !inputs.isEmpty, inputs.allSatisfy(InputScanner.isLocalFileURL) else { return false }
        inputSelection.invalidatePendingDrop()
        let startsNewQueue = pendingFinderRequests.isEmpty
        finderSession.enqueue(inputs)
        // An existing idle queue may be paused after a dismissed error. Adding
        // another request must not substitute for the user's Continue action.
        if startsNewQueue { advanceIfReady() }
        return true
    }
    @discardableResult
    func resumeFinderQueue() -> Bool {
        guard !busy, acceptsNewInput, let request = finderSession.startNext() else { return false }
        startFinderRequest(request)
        return true
    }
    private func startFinderRequest(_ request: FinderCompressionRequest) {
        analyzeInputs(request.inputs, compressWhenReady: true)
        onFinderTaskStarted?()
    }
    func removeFinderRequest(id: UUID) {
        guard acceptsNewInput else { return }
        finderSession.removePending(id: id)
    }
    func discardFinderQueue() { finderSession.discardPending() }

    var canChooseInput: Bool { !busy && acceptsNewInput && pendingFinderRequests.isEmpty }

    @discardableResult
    func loadDroppedInput(_ providers: [NSItemProvider]) -> Bool {
        guard canChooseInput, !providers.isEmpty else { return false }
        return inputSelection.load(providers) { [weak self] url in
            guard let self else { return }
            guard let url else {
                // A failed replacement must never re-enable the previous input.
                self.selection = nil
                self.result = nil
                self.feedback = nil
                self.status = ""
                self.failure = TaskFailure(KkukError.inputMissing)
                return
            }
            self.analyze(url)
        }
    }
    @discardableResult
    func chooseInput() -> Bool {
        guard canChooseInput else { return false }
        guard let url = inputSelection.choose(), canChooseInput else { return false }
        analyze(url)
        return true
    }
    func analyze(_ input: URL) {
        guard canChooseInput else { return }
        analyzeInputs([input], compressWhenReady: false)
    }
    private func analyzeInputs(_ inputs: [URL], compressWhenReady: Bool) {
        guard !busy, acceptsNewInput, !inputs.isEmpty else { return }
        inputSelection.invalidatePendingDrop()
        let scanRunner = ProcessRunner()
        operation = .scanning(scanRunner)
        selection = InputSelection(scanning: inputs)
        showsScanGauge = false
        scanGaugeTask?.cancel()
        let gaugeTask = DispatchWorkItem { [weak self] in
            guard let self, self.scanning else { return }
            self.showsScanGauge = true
        }
        scanGaugeTask = gaugeTask
        // Six frames at 60 Hz; delay only the gauge, never the input metadata.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: gaugeTask)
        failure = nil; result = nil
        status = ""; feedback = nil
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let scanned = try InputScanner.scanInputs(inputs) { try scanRunner.checkCancellation() }
                DispatchQueue.main.async {
                    guard !self.isCancelling else { self.fail(KkukError.cancelled); return }
                    self.scanGaugeTask?.cancel(); self.scanGaugeTask = nil
                    self.showsScanGauge = false
                    self.selection = InputSelection(scanned)
                    self.operation = .idle
                    self.status = L10n.text("Ready to compress")
                    if compressWhenReady { self.start(inputs: scanned.inputs, freshSnapshot: scanned) }
                    else { self.advanceIfReady() }
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }
    var canStart: Bool { acceptsNewInput && !busy && !selectingInput && selection?.isValidated == true }
    func start() {
        guard canStart, let inputs = selection?.inputs else { return }
        start(inputs: inputs)
    }
    private func start(inputs: [URL], freshSnapshot: InputSnapshot? = nil) {
        guard !busy else { return }
        inputSelection.invalidatePendingDrop()
        let job = ArchiveJob(engine: engine)
        operation = .compressing(job)
        failure = nil; result = nil; feedback = nil
        status = L10n.text("Preparing compression")
        let memoryBudget = self.memoryBudget
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try job.runner.checkCancellation()
                // Automatic Finder jobs just scanned; manual starts need fresh metadata.
                let current = try freshSnapshot ?? InputScanner.scanInputs(inputs) { try job.runner.checkCancellation() }
                let budget = memoryBudget()
                let preset = CompressionPreset.select(inputBytes: current.totalBytes, memoryBudgetBytes: budget)
                if freshSnapshot == nil {
                    DispatchQueue.main.async { self.selection = InputSelection(current) }
                }
                guard preset.estimatedMemoryBytes <= budget else { throw KkukError.insufficientMemory }
                let result = try job.executeBesideInput(snapshot: current, preset: preset, onProgress: { event in
                    DispatchQueue.main.async {
                        guard case .compressing(let currentJob) = self.operation, currentJob === job else { return }
                        if self.feedback != event { self.feedback = event }
                        let status = TaskPresentation.status(for: event)
                        if self.status != status { self.status = status }
                    }
                })
                DispatchQueue.main.async {
                    self.finderSession.succeed()
                    self.result = result; self.operation = .idle; self.feedback = nil
                    self.status = L10n.text("Compression and verification complete")
                    self.onTaskFinished?()
                    self.advanceIfReady()
                }
            } catch {
                DispatchQueue.main.async { self.fail(error) }
            }
        }
    }
    // Only a Finder failure pauses automatic processing. Explicit Continue bypasses this check.
    func advanceIfReady() {
        guard acceptsNewInput, !busy, failure?.finderRequestID == nil else { return }
        if !resumeFinderQueue() { finishCompletedWork() }
    }
    private func finishCompletedWork() {
        guard canFinishSession else { return }
        completionSound.play()
        onArchiveSucceeded?()
    }
    var canCancelCurrentTask: Bool { acceptsNewInput && busy && !isCancelling }
    func cancelCurrentTask() {
        guard canCancelCurrentTask else { return }
        cancel(continueQueue: true)
    }
    // Application termination waits for cleanup and never opts into continuing the queue.
    func cancel(continueQueue: Bool = false) {
        let runner: ProcessRunner
        switch operation {
        case .scanning(let scan): runner = scan
        case .compressing(let job): runner = job.runner
        case .idle, .cancelling: return
        }
        operation = .cancelling(continueQueue: continueQueue)
        status = L10n.text("Canceling")
        runner.cancel()
    }
    private static func requiresFinderReselection(_ failure: Error) -> Bool {
        // A retry reuses the original URLs. Only changes below a selected folder keep them valid.
        switch failure {
        case KkukError.differentInputLocations, KkukError.systemRoot:
            return true
        case KkukError.unsupportedFileName(let path):
            return !path.unicodeScalars.contains("/")
        default:
            return false
        }
    }
    private func fail(_ cause: Error) {
        scanGaugeTask?.cancel(); scanGaugeTask = nil
        showsScanGauge = false
        selection?.snapshot = nil
        feedback = nil
        let shouldAdvance: Bool
        // A worker error can already be waiting on the main queue when cancellation is accepted.
        if case .cancelling(let resume) = operation {
            shouldAdvance = resume
            failure = nil
            status = L10n.text("Canceled")
            finderSession.fail(reason: nil)
        } else {
            shouldAdvance = true
            failure = TaskFailure(cause, finderRequestID: finderSession.active?.id)
            status = L10n.text("Could not compress.")
            finderSession.fail(reason: failure?.message, relativePath: failure?.relativePath,
                               requiresReselection: Self.requiresFinderReselection(cause))
        }
        operation = .idle
        onTaskFinished?()
        // ArchiveJob has already cleaned its temporary directory before reaching here.
        if shouldAdvance { advanceIfReady() }
    }
    func reveal() {
        if let result { NSWorkspace.shared.activateFileViewerSelecting([result.url]) }
    }
}
