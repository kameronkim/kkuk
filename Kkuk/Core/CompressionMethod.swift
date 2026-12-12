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
