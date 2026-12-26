import Foundation
import Darwin

public final class ArchiveJob: Sendable {
    public let runner = ProcessRunner()
    public let engine: URL
    public init(engine: URL) { self.engine = engine }
    public func cancel() { runner.cancel() }

    public func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                                   progress: (ArchiveStage, Double?) -> Void = { _, _ in }) throws -> ArchiveResult {
        try executeBesideInput(snapshot: snapshot, preset: preset, onProgress: { event in
            let value = event.stage == .compressing || event.stage == .finished ? event.fraction : nil
            progress(event.stage, value)
        })
    }

    public func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                                   memoryBudget: () -> UInt64 = MemoryBudget.current,
                                   onProgress: (ArchiveProgress) -> Void) throws -> ArchiveResult {
        try execute(snapshot: snapshot, preset: preset, method: nil, memoryBudget: memoryBudget, onProgress: onProgress)
    }

    enum Step { case compression, rescan }

    // Only the benchmark supplies a fixed method. Every job creates one archive.
    func execute(snapshot: InputSnapshot, preset: CompressionPreset, method: CompressionMethod?,
                 memoryBudget: () -> UInt64 = MemoryBudget.current,
                 onProgress: (ArchiveProgress) -> Void,
                 onStep: (Step?) -> Void = { _ in }) throws -> ArchiveResult {
        try runner.checkCancellation()
        let parent = try PinnedDestinationDirectory(snapshot.input.deletingLastPathComponent())
        let nameLimit = try ArchiveFileAccess.nameLimit(directoryDescriptor: parent.descriptor)
        var destination = ArchiveDestination(snapshot: snapshot, nameLimit: nameLimit)
        var finalURL = try destination.next()
        guard FileManager.default.isExecutableFile(atPath: engine.path) else { throw KkukError.engineUnavailable }

        let plan: CompressionPlan
        let budget: UInt64
        if let method {
            plan = CompressionPlan(method: method, preset: preset)
            budget = memoryBudget()
        } else {
            let profile = preset.dictionaryMiB < 64
                ? CompressionInputProfile(method: .lzma2)
                : try CompressionInputProfile.analyze(snapshot, in: parent, checkCancellation: runner.checkCancellation)
            try runner.checkCancellation()
            budget = memoryBudget()
            plan = CompressionPlan.select(profile: profile, preset: preset, inputBytes: snapshot.totalBytes,
                                          budget: budget) { extra in
                Self.hasSpace(in: parent.descriptor, for: snapshot.totalBytes, plus: extra)
            }
        }
        guard plan.requiredBudget <= budget else { throw KkukError.insufficientMemory }

        let temporaryName = ".kkuk-\(UUID().uuidString)"
        let temporary = parent.url.appendingPathComponent(temporaryName, isDirectory: true)
        guard mkdirat(parent.descriptor, temporaryName, 0o700) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let temporaryDescriptor = openat(parent.descriptor, temporaryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard temporaryDescriptor >= 0 else {
            let code = errno
            _ = unlinkat(parent.descriptor, temporaryName, AT_REMOVEDIR)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }
        defer { parent.removeTemporary(temporaryDescriptor, name: temporaryName); close(temporaryDescriptor) }
        try ArchiveFileAccess.restrictAccess(descriptor: temporaryDescriptor, directory: true)
        try parent.verify()
        let selection = try ArchiveSelection(snapshot: snapshot, temporary: temporary, descriptor: temporaryDescriptor)
        let archive = temporary.appendingPathComponent("result.7z")

        var fraction = 0.0
        func report(_ stage: ArchiveStage) {
            onProgress(ArchiveProgress(stage: stage, fraction: fraction))
        }
        func encode(updating: Bool, start: Double, end: Double) throws {
            try runner.checkCancellation()
            try parent.verify()
            let arguments = try selection.arguments(for: plan, archive: archive, updating: updating)
            var parser = CompressionProgressParser()
            onStep(.compression)
            defer { onStep(nil) }
            try runner.run(executable: engine, arguments: arguments, directory: parent.url) { chunk in
                // Only the exclusive rename below completes the job.
                if let progress = parser.consume(chunk) {
                    let value = min(0.99, start + progress * (end - start))
                    guard value > fraction else { return }
                    fraction = value
                    report(.compressing)
                }
            }
        }

        report(.compressing)
        if let group = plan.binaryGroup {
            let boundary = 1 - Double(group.bytes) / Double(snapshot.totalBytes)
            try encode(updating: false, start: 0, end: boundary)
            try runner.checkCancellation()
            // 7-Zip writes a replacement while the first archive still exists.
            let partial = try ArchiveCandidate(directory: temporaryDescriptor, name: archive.lastPathComponent)
            guard Self.hasSpace(in: temporaryDescriptor, for: group.bytes, plus: partial.size) else {
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try encode(updating: true, start: boundary, end: 1)
        } else {
            try encode(updating: false, start: 0, end: 1)
        }

        let candidate = try ArchiveCandidate(directory: temporaryDescriptor, name: archive.lastPathComponent)
        try verify(candidate, archive: archive, directory: temporaryDescriptor,
                   parent: parent, expectedPaths: snapshot.archivePaths, progress: report)
        try runner.checkCancellation()
        try parent.verify()
        onStep(.rescan)
        let current = try InputScanner.scanInputs(snapshot.inputs) { try self.runner.checkCancellation() }
        onStep(nil)
        guard current.entries == snapshot.entries else { throw KkukError.sourceChanged }

        while true {
            try runner.checkCancellation()
            // Exclusive rename commits atomically without overwriting even a dangling symlink.
            try parent.verify()
            try candidate.verifyUnchanged(in: temporaryDescriptor)
            if renameatx_np(temporaryDescriptor, candidate.name, parent.descriptor, finalURL.lastPathComponent, UInt32(RENAME_EXCL)) == 0 { break }
            let code = errno
            guard code == EEXIST else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            finalURL = try destination.next()
        }
        onProgress(ArchiveProgress(stage: .finished, fraction: 1))
        return ArchiveResult(url: finalURL, originalBytes: snapshot.totalBytes, archiveBytes: candidate.size, plan: plan)
    }

    private static func hasSpace(in directory: Int32, for bytes: UInt64, plus extra: UInt64) -> Bool {
        var volume = statfs()
        guard fstatfs(directory, &volume) == 0, volume.f_bsize > 0, bytes <= .max - extra else { return false }
        return volume.f_bavail > (bytes + extra) / UInt64(volume.f_bsize)
    }

    private func verify(_ candidate: ArchiveCandidate, archive: URL, directory: Int32,
                        parent: PinnedDestinationDirectory, expectedPaths: Set<String>,
                        progress: (ArchiveStage) -> Void) throws {
        progress(.verifying)
        try parent.verify()
        try runner.run(executable: engine, arguments: ["t", "-spd", "-sccUTF-8", "-bsp0", "--", archive.path])
        progress(.checkingContents)
        try parent.verify()
        var pathParser = ArchivePathParser()
        try runner.run(executable: engine, arguments: ["l", "-slt", "-ba", "-spd", "-sccUTF-8", "--", archive.path],
                       output: { pathParser.consume($0) })
        let actualPaths = pathParser.finish()
        guard !pathParser.hasDuplicates, actualPaths == expectedPaths else {
            let missing = Array(expectedPaths.subtracting(actualPaths).sorted().prefix(3))
            let extra = Array(actualPaths.subtracting(expectedPaths).sorted().prefix(3))
            throw KkukError.archiveContentsMismatch(missing: missing, extra: extra)
        }
        try parent.verify()
        try candidate.verifyUnchanged(in: directory)
    }
}
