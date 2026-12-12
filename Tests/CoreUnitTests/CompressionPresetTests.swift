import XCTest
import KkukCore

final class CompressionPresetTests: XCTestCase {
    private let mib: UInt64 = 1_048_576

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

    func testAmpleBudgetKeepsEveryInputBoundary() {
        let limits: [(UInt64, Int)] = [(256, 64), (1024, 128), (4096, 256), (16384, 512)]
        XCTAssertEqual(CompressionPreset.select(inputBytes: 0, memoryBudgetBytes: .max).dictionaryMiB, 64)
        for (limit, preferred) in limits {
            XCTAssertEqual(CompressionPreset.select(inputBytes: limit * mib, memoryBudgetBytes: .max).dictionaryMiB, preferred)
            XCTAssertEqual(CompressionPreset.select(inputBytes: limit * mib + 1, memoryBudgetBytes: .max).dictionaryMiB, preferred * 2)
        }
    }
}
