import Foundation
import XCTest
import KkukCore

// Progress callbacks cannot throw. Report setup failures at the test's call site.
func writeFixture(_ data: Data, to url: URL, file: StaticString = #filePath, line: UInt = #line) {
    XCTAssertNoThrow(try data.write(to: url), file: file, line: line)
}

private func quote(_ path: String) -> String {
    "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

func recordingEngine(_ engine: URL, in root: URL, duplicateListing: Bool = false,
                     traceFiles: Bool = false, failUpdate: Bool = false) throws -> URL {
    let wrapper = root.appendingPathComponent("record-commands")
    let command = quote(engine.path) + " \"$@\""
    // Have the real engine name each encoded file. Disable progress so terminal
    // control characters cannot obscure the per-file log.
    let trace = """
    if [ "$1" = a ]; then
        for arg do
            shift
            case "$arg" in
                -bb0) arg=-bb1 ;;
                -bsp1) arg=-bsp0 ;;
            esac
            set -- "$@" "$arg"
        done
        exec \(command) >> "$0.files"
    fi
    """
    let script = """
    #!/bin/sh
    set -eu
    \(failUpdate ? "if [ -f \"$0.commands\" ]; then echo \"$1\" >> \"$0.commands\"; exit 2; fi" : "")
    echo "$1" >> "$0.commands"
    \(traceFiles ? trace : "")
    \(duplicateListing ? "if [ \"$1\" = l ]; then \(command); fi" : "")
    exec \(command)
    """
    try script.write(to: wrapper, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
    return wrapper
}

func recordedCommands(_ wrapper: URL) throws -> [String] {
    try String(contentsOf: wrapper.appendingPathExtension("commands"), encoding: .utf8)
        .split(separator: "\n").map(String.init)
}
