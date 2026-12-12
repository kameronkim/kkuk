import Foundation

// The benchmark and the app must send the same options to 7zz.
enum CompressionMethod: String, Sendable {
    case lzma2
    case lzma2LC4 = "lzma2-lc4"
    case ppmd16

    func arguments(for preset: CompressionPreset) -> [String] {
        switch self {
        case .lzma2, .lzma2LC4:
            let method = self == .lzma2 ? "lzma2" : "lzma2:lc=4"
            return ["-m0=\(method)", "-mx=9", "-md=\(preset.dictionaryMiB)m", "-mfb=273"]
        case .ppmd16:
            return ["-m0=PPMd:o=16:mem=64m", "-mx=9"]
        }
    }

    func requiredBudget(for preset: CompressionPreset) -> UInt64 {
        // Reserve the existing 64 MiB preset budget for the fixed PPMd model.
        // This conservative gate keeps optional trials out of low-memory mode.
        self == .ppmd16 ? CompressionPreset(dictionaryMiB: 64).estimatedMemoryBytes : preset.estimatedMemoryBytes
    }
}

// Names admit extra trials. Only verified archive sizes decide the winner.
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
}

struct CompressionTrial: Equatable {
    struct DeferredFiles: Equatable {
        var paths: [String] = []
        var bytes: UInt64 = 0
    }

    let method: CompressionMethod
    let preset: CompressionPreset
    // When present, add the text block first and use the main method for the remainder.
    var deferredFiles: DeferredFiles?
    var requiredBudget: UInt64 { method.requiredBudget(for: preset) }

    static func alternatives(for snapshot: InputSnapshot, preset: CompressionPreset,
                             memoryBudgetBytes: UInt64) -> [CompressionTrial] {
        guard preset.dictionaryMiB >= 64 else { return [] }
        var deferred = DeferredFiles()
        var hasText = false
        var hasRawData = false
        for entry in snapshot.entries where entry.size > 0 && !entry.isDirectory && entry.linkTarget == nil {
            let kind = FileKind(entry.path)
            if kind == .other { hasRawData = true }
            // Finder's Icon followed by CR cannot be written to a line-delimited list.
            // Keep it in the common selection, along with links and empty entries.
            guard !entry.path.utf8.contains(13), !entry.path.utf8.contains(10) else { continue }
            if kind == .text {
                hasText = true
            } else {
                deferred.paths.append(entry.path)
                deferred.bytes += entry.size
            }
        }

        var trials: [CompressionTrial] = []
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
        if hasText && !deferred.paths.isEmpty {
            trials.append(CompressionTrial(method: .lzma2, preset: preset, deferredFiles: deferred))
        }
        return trials
    }
}
