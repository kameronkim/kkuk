// Shared by the app and the fixed-method benchmark runs.
public enum CompressionMethod: Equatable, Sendable {
    case lzma2, lzma2LC4, lzma2Text, lzma2FourByte, lzma2Font
    case delta(Int)
    case ppmd6, ppmd10, ppmd10Large, ppmd16

    static let deltaDistances = 1...32

    public var modelMiB: Int? {
        switch self {
        case .ppmd6, .ppmd10, .ppmd16: return 64
        case .ppmd10Large: return 256
        default: return nil
        }
    }

    public var order: Int? {
        switch self {
        case .ppmd6: return 6
        case .ppmd10, .ppmd10Large: return 10
        case .ppmd16: return 16
        default: return nil
        }
    }

    // Use the same parameters for 7-Zip and the result details.
    public var lzma2Properties: [String] {
        switch self {
        case .lzma2LC4: return ["lc=4"]
        case .lzma2Text: return ["pb=0"]
        case .lzma2FourByte: return ["lc=2", "lp=2", "pb=2"]
        case .lzma2Font: return ["lc=4", "pb=1"]
        default: return []
        }
    }

    func arguments(for preset: CompressionPreset) -> [String] {
        if let order, let modelMiB {
            return ["-m0=PPMd:o=\(order):mem=\(modelMiB)m", "-mx=9"]
        }

        let method = (["-m0=lzma2"] + lzma2Properties).joined(separator: ":")
        var options = [method]
        if case .delta(let distance) = self { options.append("-mf=Delta:\(distance)") }
        return options + ["-mx=9", "-md=\(preset.dictionaryMiB)m", "-mfb=273"]
    }

    var modelBudgetBytes: UInt64? {
        // Keep the existing PPMd headroom and add the larger model's extra memory.
        modelMiB.map { CompressionPreset(dictionaryMiB: 64).estimatedMemoryBytes + UInt64($0 - 64) * 1_048_576 }
    }
}

struct CompressionPlan: Sendable {
    let method: CompressionMethod
    let preset: CompressionPreset

    // The first group is encoded with PPMd. The update adds only absent entries.
    struct BinaryGroup: Sendable {
        let paths: [String]
        let bytes: UInt64
        let textBytes: UInt64

        // Small PPMd blocks have a reduced model. Shorter contexts leave
        // more room for recurring phrases before the model resets.
        var textMethod: CompressionMethod { textBytes <= 256 * 1024 ? .ppmd10 : .ppmd16 }
    }
    var binaryGroup: BinaryGroup?

    var dictionaryMiB: Int? { binaryGroup != nil || method.modelMiB == nil ? preset.dictionaryMiB : nil }
    var requiredBudget: UInt64 {
        max(method.modelBudgetBytes ?? 0, dictionaryMiB == nil ? 0 : preset.estimatedMemoryBytes)
    }

    static func select(profile: CompressionInputProfile, preset: CompressionPreset,
                       inputBytes: UInt64, budget: UInt64,
                       canStage: (UInt64) -> Bool) -> CompressionPlan {
        let preset = preset.fitted(to: budget)
        guard preset.dictionaryMiB >= 64 else {
            return CompressionPlan(method: .lzma2, preset: preset)
        }

        let singlePreset = preset.largerDictionary(inputBytes: inputBytes, memoryBudgetBytes: budget) ?? preset

        // Only shrink when the smaller dictionary still covers the observed spacing.
        if singlePreset.dictionaryMiB == 512, profile.fitsSmallerDictionary {
            return CompressionPlan(method: .lzma2, preset: CompressionPreset(dictionaryMiB: 256))
        }

        if let distance = profile.sharedDistance, distance <= UInt64(singlePreset.dictionaryMiB) * 1_048_576 {
            return CompressionPlan(method: .lzma2, preset: singlePreset)
        }

        if let group = profile.binaryGroup, canStage(inputBytes - group.bytes) {
            let binary = preset.largerDictionary(inputBytes: group.bytes, memoryBudgetBytes: budget) ?? preset
            return CompressionPlan(method: group.textMethod, preset: binary, binaryGroup: group)
        }

        let method = profile.method
        if method == .ppmd10Large, let required = method.modelBudgetBytes, required > budget {
            return CompressionPlan(method: .ppmd10, preset: preset)
        }
        return CompressionPlan(method: method, preset: method.modelMiB == nil ? singlePreset : preset)
    }
}
