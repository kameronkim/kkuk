import XCTest
@testable import KkukCore

final class CompressionPresetTests: XCTestCase {
    private let mib: UInt64 = 1_048_576

    func testLargerDictionaryRequiresLongerInputAndEnoughMemoryForTheNextStep() {
        for size in [64, 128, 256, 512] {
            let preset = CompressionPreset(dictionaryMiB: size)
            let next = CompressionPreset(dictionaryMiB: size * 2)
            let window = UInt64(size) * mib
            let budget = next.estimatedMemoryBytes
            XCTAssertNil(preset.largerDictionary(inputBytes: window, memoryBudgetBytes: .max))
            XCTAssertNil(preset.largerDictionary(inputBytes: .max, memoryBudgetBytes: budget - 1))
            XCTAssertEqual(preset.largerDictionary(inputBytes: window + 1, memoryBudgetBytes: budget), next)
            XCTAssertEqual(preset.largerDictionary(inputBytes: .max, memoryBudgetBytes: .max), next)
        }
        for size in [16, 32, 1024] {
            let preset = CompressionPreset(dictionaryMiB: size)
            XCTAssertNil(preset.largerDictionary(inputBytes: .max, memoryBudgetBytes: .max))
        }
    }

    func testBudgetThresholdsChooseLargestFittingDictionary() {
        let levels: [(Int, UInt64)] = [(16, 320), (32, 512), (64, 896), (128, 1664),
                                       (256, 3200), (512, 6272), (1024, 12416)]
        for (index, level) in levels.enumerated() {
            let (dictionary, required) = level
            let threshold = required * mib
            for budget in [threshold, threshold + 1] {
                let choice = CompressionPreset.select(inputBytes: .max, memoryBudgetBytes: budget)
                XCTAssertEqual(choice.dictionaryMiB, dictionary)
                XCTAssertEqual(choice.estimatedMemoryBytes, threshold)
            }
            let lower = CompressionPreset.select(inputBytes: .max, memoryBudgetBytes: threshold - 1)
            if index > 0 {
                XCTAssertEqual(lower.dictionaryMiB, levels[index - 1].0)
                XCTAssertLessThan(lower.estimatedMemoryBytes, threshold)
            } else {
                XCTAssertEqual(lower.dictionaryMiB, 16)
                XCTAssertGreaterThan(lower.estimatedMemoryBytes, threshold - 1)
            }
        }
    }

    func testLargeInputFallsBackToASmallerDictionaryWithinBudget() {
        let input = 20 * 1024 * mib
        let budget = 4 * 1024 * mib
        XCTAssertEqual(CompressionPreset.select(inputBytes: input, memoryBudgetBytes: 32 * 1024 * mib).dictionaryMiB, 1024)
        let limited = CompressionPreset.select(inputBytes: input, memoryBudgetBytes: budget)
        XCTAssertEqual(limited.dictionaryMiB, 256)
        XCTAssertLessThanOrEqual(limited.estimatedMemoryBytes, budget)
    }

    func testAmpleBudgetKeepsEveryInputBoundary() {
        let limits: [(UInt64, Int)] = [(256, 64), (1024, 128), (4096, 256), (16384, 512)]
        XCTAssertEqual(CompressionPreset.select(inputBytes: 0, memoryBudgetBytes: .max).dictionaryMiB, 64)
        for (limit, preferred) in limits {
            XCTAssertEqual(CompressionPreset.select(inputBytes: limit * mib, memoryBudgetBytes: .max).dictionaryMiB, preferred)
            XCTAssertEqual(CompressionPreset.select(inputBytes: limit * mib + 1, memoryBudgetBytes: .max).dictionaryMiB, preferred * 2)
        }
    }
}
