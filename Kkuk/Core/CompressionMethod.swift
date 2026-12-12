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

extension CompressionMethod {
    // A name only admits a trial. The verified archive sizes decide the winner.
    static func alternatives(for snapshot: InputSnapshot, preset: CompressionPreset) -> [CompressionMethod] {
        guard preset.dictionaryMiB >= 64 else { return [] }
        var hasRawData = false
        for entry in snapshot.entries where entry.size > 0 && !entry.isDirectory && entry.linkTarget == nil {
            let name = (entry.path as NSString).lastPathComponent.lowercased()
            switch (name as NSString).pathExtension {
            case "7z", "zip", "gz", "bz2", "xz", "zst", "rar", "png", "jpg", "jpeg", "heic",
                 "webp", "avif", "mp3", "aac", "m4a", "mp4", "mov", "mkv", "webm":
                continue
            case "csv", "tsv", "json", "jsonl", "xml", "html", "css", "sql", "swift", "c", "cpp",
                 "h", "hpp", "m", "mm", "cs", "js", "jsx", "ts", "tsx", "py", "rb", "go", "rs",
                 "kt", "java", "sh", "gd", "lua", "php", "yaml", "yml", "toml", "strings",
                 "txt", "md", "markdown", "rst", "log", "tex", "ini", "srt":
                return [.ppmd16, .lzma2LC4]
            default:
                if ["readme", "license", "makefile", "dockerfile"].contains(name) {
                    return [.ppmd16, .lzma2LC4]
                }
                hasRawData = true
            }
        }
        return hasRawData ? [.lzma2LC4] : []
    }
}

struct CompressionTrial: Equatable {
    let method: CompressionMethod
    let preset: CompressionPreset
    var requiredBudget: UInt64 { method.requiredBudget(for: preset) }

    static func alternatives(for snapshot: InputSnapshot, preset: CompressionPreset,
                             memoryBudgetBytes: UInt64) -> [CompressionTrial] {
        let methods = CompressionMethod.alternatives(for: snapshot, preset: preset)
        var trials = methods.map { CompressionTrial(method: $0, preset: preset) }
        if let larger = preset.largerTrial(inputBytes: snapshot.totalBytes, memoryBudgetBytes: memoryBudgetBytes) {
            trials.append(CompressionTrial(method: .lzma2, preset: larger))
            if methods.contains(.lzma2LC4) {
                trials.append(CompressionTrial(method: .lzma2LC4, preset: larger))
            }
        }
        return trials
    }
}
