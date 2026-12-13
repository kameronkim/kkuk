import Foundation
import Darwin

// Classification only admits extra trials. Verified archive sizes decide the winner.
private enum FileKind {
    case text, compressed, other

    init(_ path: String) {
        let name = (path as NSString).lastPathComponent.lowercased()
        switch (name as NSString).pathExtension {
        case "7z", "zip", "gz", "bz2", "xz", "zst", "rar", "png", "jpg", "jpeg", "heic",
             "webp", "avif", "mp3", "aac", "m4a", "mp4", "mov", "mkv", "webm":
            self = .compressed
        case "csv", "tsv", "json", "jsonl", "xml", "html", "css", "sql", "swift", "c", "cpp",
             "h", "hpp", "m", "mm", "cs", "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs",
             "kt", "java", "sh", "gd", "lua", "php", "yaml", "yml", "toml", "strings",
             "txt", "md", "markdown", "rst", "log", "tex", "ini", "srt", "plist":
            self = .text
        default:
            let textNames = ["readme", "license", "makefile", "dockerfile", ".gitignore", ".gitattributes", "coderesources"]
            self = textNames.contains(name) ? .text : .other
        }
    }

    // A failed probe leaves the normal binary trials available. Never follow links
    // or read a replacement file if the source changed after scanning.
    static func looksLikeText(_ entry: InputEntry, in parent: PinnedDestinationDirectory) -> Bool {
        let fd = openat(parent.descriptor, entry.path, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == entry.deviceID, info.st_ino == entry.fileID else { return false }

        // A text header may precede binary data. Check the middle of larger files too.
        let limit = 4096
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        func textSample(at offset: off_t) -> Bool {
            let count = pread(fd, &bytes, limit + 1, offset)
            guard count > 0 else { return false }
            // Skip incomplete UTF-8 scalars at either edge of the sample.
            var start = 0
            if offset > 0 {
                while start < min(3, count) && bytes[start] & 0xC0 == 0x80 { start += 1 }
            }
            var end = min(count, limit)
            while end > start && end < count && bytes[end] & 0xC0 == 0x80 { end -= 1 }
            let sample = bytes[start..<end]
            return !sample.isEmpty && sample.allSatisfy { $0 >= 32 || $0 == 9 || $0 == 10 || $0 == 13 }
                && String(bytes: sample, encoding: .utf8) != nil
        }
        return textSample(at: 0) && (info.st_size <= limit || textSample(at: info.st_size / 2))
    }
}

struct CompressionTrial: Equatable {
    struct DeferredFiles: Equatable {
        var paths: [String] = []
        var bytes: UInt64 = 0

        mutating func append(_ entry: InputEntry) {
            paths.append(entry.path)
            bytes += entry.size
        }
    }

    let method: CompressionMethod
    let preset: CompressionPreset
    // When present, add the text block first and use the main method for the remainder.
    var deferredFiles: DeferredFiles?
    var requiredBudget: UInt64 { method.requiredBudget(for: preset) }

    static func alternatives(for snapshot: InputSnapshot, in parent: PinnedDestinationDirectory,
                             preset: CompressionPreset, memoryBudgetBytes: UInt64,
                             checkCancellation: () throws -> Void = {}) throws -> [CompressionTrial] {
        guard preset.dictionaryMiB >= 64 else { return [] }
        var byName = DeferredFiles()
        var byContent: DeferredFiles?
        var hasNamedText = false
        var hasRawData = false
        for entry in snapshot.entries where entry.size > 0 && !entry.isDirectory && entry.linkTarget == nil {
            try checkCancellation()
            let kind = FileKind(entry.path)
            if kind == .other { hasRawData = true }
            // Finder's Icon followed by CR cannot be written to a line-delimited list.
            // Keep it in the common selection, along with links and empty entries.
            guard ArchiveFileName.fitsList(entry.path) else { continue }
            if kind == .text {
                hasNamedText = true
                continue
            }
            // Keep the original split. Only fork it when sampling changes a file's group.
            if kind == .other && FileKind.looksLikeText(entry, in: parent) {
                if byContent == nil { byContent = byName }
            } else {
                byContent?.append(entry)
            }
            byName.append(entry)
        }

        var trials: [CompressionTrial] = []
        let hasText = hasNamedText || byContent != nil
        if hasText {
            trials.append(CompressionTrial(method: .ppmd16, preset: preset))
        }
        let includeLC4 = hasRawData || hasText
        if includeLC4 {
            trials.append(CompressionTrial(method: .lzma2LC4, preset: preset))
        }
        if let larger = preset.largerTrial(inputBytes: snapshot.totalBytes, memoryBudgetBytes: memoryBudgetBytes) {
            trials.append(CompressionTrial(method: .lzma2, preset: larger))
            if includeLC4 {
                trials.append(CompressionTrial(method: .lzma2LC4, preset: larger))
            }
        }
        func appendMixed(_ deferred: DeferredFiles) {
            guard !deferred.paths.isEmpty else { return }
            trials.append(CompressionTrial(method: .lzma2, preset: preset, deferredFiles: deferred))
            // Only the second pass uses LZMA2. Text compressed by PPMd cannot extend its match window.
            if let larger = preset.largerTrial(inputBytes: deferred.bytes, memoryBudgetBytes: memoryBudgetBytes) {
                trials.append(CompressionTrial(method: .lzma2, preset: larger, deferredFiles: deferred))
            }
        }
        if hasNamedText { appendMixed(byName) }
        if let byContent { appendMixed(byContent) }
        return trials
    }
}
