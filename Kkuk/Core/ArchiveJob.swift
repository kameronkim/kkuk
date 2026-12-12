import Foundation
import Darwin

public final class ArchiveJob: Sendable {
    public let runner = ProcessRunner()
    public let engine: URL
    public init(engine: URL) { self.engine = engine }
    public func cancel() { runner.cancel() }
    private static func numberedDestination(_ destination: URL, number: Int, nameLimit: Int) throws -> URL {
        let suffix = (number == 1 ? "" : " (\(number))") + "." + destination.pathExtension
        let budget = nameLimit - suffix.utf8.count
        guard budget > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
        let base = destination.deletingPathExtension().lastPathComponent
        var stem = ""
        var bytes = 0
        var units = 0
        // Honor both byte and UTF-16 limits conservatively across destination filesystems.
        // Keep whole characters, including composed characters and emoji, where possible.
        for character in base {
            let part = String(character)
            guard bytes + part.utf8.count <= budget, units + part.utf16.count <= budget else { break }
            stem += part
            bytes += part.utf8.count
            units += part.utf16.count
        }
        // One unusually long composed character may exceed the entire budget.
        // A scalar prefix still forms valid Unicode and guarantees progress on collisions.
        if stem.isEmpty {
            for scalar in base.unicodeScalars {
                let part = String(scalar)
                guard bytes + part.utf8.count <= budget, units + part.utf16.count <= budget else { break }
                stem += part
                bytes += part.utf8.count
                units += part.utf16.count
            }
        }
        if stem != base {
            while stem.count > 1 && (stem.hasSuffix(".") || stem.hasSuffix(" ")) { stem.removeLast() }
        }
        guard !stem.isEmpty else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG)) }
        return destination.deletingLastPathComponent().appendingPathComponent(stem + suffix)
    }
    public func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                                   progress: (ArchiveStage, Double?) -> Void = { _, _ in }) throws -> ArchiveResult {
        try executeBesideInput(snapshot: snapshot, preset: preset, method: nil, progress: progress)
    }

    public func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                                   onProgress: (ArchiveProgress) -> Void) throws -> ArchiveResult {
        try execute(snapshot: snapshot, preset: preset, method: nil, onProgress: onProgress)
    }

    // Benchmark trials use a fixed method and time exactly one archive.
    func executeBesideInput(snapshot: InputSnapshot, preset: CompressionPreset,
                            method: CompressionMethod?, progress: (ArchiveStage, Double?) -> Void = { _, _ in },
                            onRescanStart: () -> Void = {}, onRescanEnd: () -> Void = {}) throws -> ArchiveResult {
        try execute(snapshot: snapshot, preset: preset, method: method, onProgress: { event in
            // Preserve the original stage callback used by the benchmark and existing clients.
            let value = event.stage == .compressing || event.stage == .finished ? event.fraction : nil
            progress(event.stage, value)
        }, onRescanStart: onRescanStart, onRescanEnd: onRescanEnd)
    }

    func execute(snapshot: InputSnapshot, preset: CompressionPreset, method: CompressionMethod?,
                 memoryBudget: () -> UInt64 = MemoryBudget.current,
                 onProgress: (ArchiveProgress) -> Void,
                 onRescanStart: () -> Void = {}, onRescanEnd: () -> Void = {}) throws -> ArchiveResult {
        let parentURL = snapshot.input.deletingLastPathComponent()
        let base = snapshot.inputs.count == 1 ? snapshot.input.lastPathComponent : parentURL.lastPathComponent
        let destination = parentURL.appendingPathComponent((base.isEmpty ? "Archive" : base) + ".7z")
        let fm = FileManager.default
        let parent = try PinnedDestinationDirectory(destination.deletingLastPathComponent())
        let nameLimit = try ArchiveFileAccess.nameLimit(directoryDescriptor: parent.descriptor)
        let initialDestination = try Self.numberedDestination(destination, number: 1, nameLimit: nameLimit)
        guard fm.isExecutableFile(atPath: engine.path) else { throw KkukError.engineUnavailable }
        let primary = CompressionTrial(method: method ?? .lzma2, preset: preset)
        let budget = memoryBudget()
        guard primary.requiredBudget <= budget else {
            throw KkukError.insufficientMemory
        }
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
        let alternatives = method == nil
            ? CompressionTrial.alternatives(for: snapshot, preset: preset, memoryBudgetBytes: budget) : []
        var count = 1 + alternatives.count
        var attempt = 0
        var trials: [ArchiveTrialResult] = []
        var selectedIndex = 0
        let expectedPaths = snapshot.archivePaths

        func checkSource() throws {
            try runner.checkCancellation()
            try parent.verify()
            onRescanStart()
            let current = try InputScanner.scanInputs(snapshot.inputs) { try self.runner.checkCancellation() }
            onRescanEnd()
            guard current.entries == snapshot.entries else { throw KkukError.sourceChanged }
        }

        func trial(_ settings: CompressionTrial, name: String) throws -> ArchiveCandidate {
            attempt += 1
            let bestBytes = trials.isEmpty ? nil : trials[selectedIndex].archiveBytes
            var fraction = Double(attempt - 1) / Double(count)
            func report(_ stage: ArchiveStage) {
                onProgress(ArchiveProgress(stage: stage, fraction: fraction, attempt: attempt, total: count,
                                           method: settings.archiveMethod, dictionaryMiB: settings.dictionaryMiB,
                                           bestBytes: bestBytes))
            }
            let archive = temporary.appendingPathComponent(name)
            let passes = settings.deferredFiles == nil ? 1.0 : 2.0
            func add(updating partial: ArchiveCandidate? = nil) throws -> ArchiveCandidate {
                let start = partial == nil ? 0.0 : 1.0
                return try compress(settings, archive: archive, selection: selection, parent: parent, updating: partial) {
                    // Hold the last fraction through verification. Only publication reaches 100%.
                    fraction = min(0.99, (Double(attempt - 1) + (start + $0) / passes) / Double(count))
                    report(.compressing)
                }
            }
            let candidate: ArchiveCandidate
            if let deferred = settings.deferredFiles {
                let partial = try add()
                try checkSource()
                // 7zz rewrites the partial archive to a separate file on update.
                guard settings.requiredBudget <= memoryBudget() else { throw KkukError.insufficientMemory }
                guard partial.hasSpaceForTrial(in: temporaryDescriptor, adding: deferred.bytes) else {
                    throw CocoaError(.fileWriteOutOfSpace)
                }
                candidate = try add(updating: partial)
            } else {
                candidate = try add()
            }
            try verify(candidate, archive: archive, directory: temporaryDescriptor,
                       parent: parent, expectedPaths: expectedPaths, progress: report)
            return candidate
        }

        // A failed baseline is a failed job. Only a verified, strictly smaller
        // optional trial may replace it. Never update the current best in place.
        var best = try trial(primary, name: "result.7z")
        try checkSource()
        trials.append(primary.result(bytes: best.size))
        for (index, alternative) in alternatives.enumerated() {
            try runner.checkCancellation()
            guard best.hasSpaceForTrial(in: temporaryDescriptor) else { break }
            guard alternative.requiredBudget <= memoryBudget() else {
                count -= 1
                continue
            }
            let name = "candidate-\(index).7z"
            var discard = name
            do {
                let candidate = try trial(alternative, name: name)
                trials.append(alternative.result(bytes: candidate.size))
                if candidate.size < best.size {
                    selectedIndex = trials.count - 1
                    discard = best.name
                    best = candidate
                }
            } catch KkukError.engineFailed, KkukError.archiveContentsMismatch,
                    KkukError.insufficientMemory, CocoaError.fileWriteOutOfSpace {
                // Discard an incomplete optional archive. Cancellation, source
                // changes and unsafe destination errors still abort the job.
            } catch let error as NSError where error.domain == NSPOSIXErrorDomain &&
                (error.code == Int(ENOSPC) || error.code == Int(EDQUOT)) {
                // Creating a pass-specific path list can fail before 7zz starts.
            }
            if unlinkat(temporaryDescriptor, discard, 0) != 0 && errno != ENOENT {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            try checkSource()
        }

        var finalURL = initialDestination
        var number = 1
        while true {
            try runner.checkCancellation()
            // Exclusive rename commits atomically without overwriting even a dangling symlink.
            try parent.verify()
            try best.verifyUnchanged(in: temporaryDescriptor)
            if renameatx_np(temporaryDescriptor, best.name, parent.descriptor, finalURL.lastPathComponent, UInt32(RENAME_EXCL)) == 0 { break }
            let code = errno
            guard code == EEXIST else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
            }
            number += 1
            // Always shorten the original base again, reserving space for the full suffix.
            finalURL = try Self.numberedDestination(destination, number: number, nameLimit: nameLimit)
        }
        let result = ArchiveResult(url: finalURL, originalBytes: snapshot.totalBytes,
                                   trials: trials, selectedIndex: selectedIndex)
        onProgress(ArchiveProgress(stage: .finished, fraction: 1, attempt: attempt, total: attempt,
                                   method: result.selected.method, dictionaryMiB: result.selected.dictionaryMiB,
                                   bestBytes: result.archiveBytes))
        return result
    }

    private func compress(_ trial: CompressionTrial, archive: URL, selection: ArchiveSelection,
                          parent: PinnedDestinationDirectory, updating partial: ArchiveCandidate?,
                          progress: (Double) -> Void) throws -> ArchiveCandidate {
        try runner.checkCancellation()
        let args = try selection.arguments(for: trial, archive: archive, updating: partial != nil)
        progress(0)
        try parent.verify()
        try partial?.verifyUnchanged(in: selection.descriptor)
        var parser = CompressionProgressParser()
        var last = 0.0
        try runner.run(executable: engine, arguments: args, directory: parent.url) { chunk in
            if let value = parser.consume(chunk), value > last {
                last = value
                progress(value)
            }
        }
        return try ArchiveCandidate(directory: selection.descriptor, name: archive.lastPathComponent)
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
