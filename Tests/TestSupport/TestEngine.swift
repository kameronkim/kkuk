import Foundation

// Validate once per test process, including direct invocations of swift test.
private let engine = Result<URL, Error> {
    let env = ProcessInfo.processInfo.environment
    let path = env["KKUK_7ZZ_PATH"] ?? env["PATH"]?.split(separator: ":")
        .map { String($0) + "/7zz" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    let unavailable = NSError(domain: "KkukTests", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "Set KKUK_7ZZ_PATH to the 7zz 26.03 executable."
    ])
    guard let path, FileManager.default.isExecutableFile(atPath: path) else { throw unavailable }
    let url = URL(fileURLWithPath: path)
    let process = Process()
    let output = Pipe()
    process.executableURL = url
    process.arguments = ["i"]
    process.standardOutput = output
    try process.run()
    let version = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    process.waitUntilExit()
    guard process.terminationStatus == 0, version.contains("7-Zip (z) 26.03 ") else { throw unavailable }
    return url
}

package func requireEngineURL() throws -> URL { try engine.get() }
