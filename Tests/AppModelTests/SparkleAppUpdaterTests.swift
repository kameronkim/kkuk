import AppKit
import CryptoKit
import Sparkle
import XCTest
@testable import Kkuk

private final class AppcastObserver: NSObject {
    private(set) var item: SUAppcastItem?
    @objc func receive(_ notification: Notification) {
        item = notification.userInfo?["SUUpdaterAppcastItemNotificationKey"] as? SUAppcastItem
    }
}

final class SparkleAppUpdaterTests: XCTestCase {
    @MainActor func testFailedSignatureDiscardsOfferButCancelledDownloadKeepsIt() {
        let driver = AppInstallDriver(hostBundle: .main, delegate: nil)
        let validation = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.validationError.rawValue))
        let badFeed = NSError(domain: SUSparkleErrorDomain, code: Int(SUError.appcastParseError.rawValue),
                              userInfo: [NSUnderlyingErrorKey: validation])
        XCTAssertEqual(driver.finish(error: badFeed), .discard)
        XCTAssertEqual(driver.finish(error: validation), .discard)
        XCTAssertEqual(driver.finish(error: CocoaError(.userCancelled) as NSError), .keep)
        XCTAssertEqual(driver.finish(error: URLError(.notConnectedToInternet) as NSError), .keep)
    }

    @MainActor func testSignedFeedProbeAndInstallApproval() throws {
        _ = NSApplication.shared
        let id = "com.kkuk.probe." + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(id, isDirectory: true)
        let app = root.appendingPathComponent("Fixture.app")
        let contents = app.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            UserDefaults.standard.removePersistentDomain(forName: id)
        }

        let server = Process(), portPipe = Pipe()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.currentDirectoryURL = root
        server.arguments = ["-I", "-c", """
        from http.server import BaseHTTPRequestHandler, HTTPServer
        from pathlib import Path
        class Feed(BaseHTTPRequestHandler):
            def do_GET(self):
                with open('requests', 'a') as log: print(self.path, file=log)
                if self.path != '/appcast.xml': return self.send_error(404)
                body = Path('appcast.xml').read_bytes()
                self.send_response(200)
                self.send_header('Cache-Control', 'no-store')
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)
        server = HTTPServer(('127.0.0.1', 0), Feed)
        print(server.server_port, flush=True)
        server.serve_forever()
        """]
        server.standardOutput = portPipe
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        let output = String(decoding: portPipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try XCTUnwrap(UInt16(output.trimmingCharacters(in: .whitespacesAndNewlines)))
        let address = "http://127.0.0.1:\(port)"
        let key = Curve25519.Signing.PrivateKey()
        let info: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundleName": "Kkuk Fixture", "CFBundlePackageType": "APPL",
            "CFBundleVersion": "6", "CFBundleShortVersionString": "0.4.2", "SUFeedURL": address + "/appcast.xml",
            "SUEnableAutomaticChecks": false, "SUAutomaticallyUpdate": false, "SURequireSignedFeed": true,
            "SUVerifyUpdateBeforeExtraction": true, "SUPublicEDKey": key.publicKey.rawRepresentation.base64EncodedString()
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: contents.appendingPathComponent("Info.plist"))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: id))
        defaults.set(address + "/untrusted.xml", forKey: "SUFeedURL")
        let bundle = try XCTUnwrap(Bundle(url: app))
        let engine = SparkleAppUpdater(bundle: bundle)
        let observer = AppcastObserver()
        NotificationCenter.default.addObserver(observer, selector: #selector(AppcastObserver.receive(_:)),
            name: Notification.Name("SUUpdaterDidFindValidUpdateNotification"), object: nil)
        defer { NotificationCenter.default.removeObserver(observer) }

        func probe(_ expected: AppUpdateResult, build: Int = 7, archive: String = "Kkuk.zip",
                   minimumSystem: String = "10.15", signed: Bool = true, line: UInt = #line) throws {
            let signature = try key.signature(for: Data(archive.utf8)).base64EncodedString()
            var xml = """
            <rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
            <channel><item><enclosure url="\(address)/\(archive)" length="42" type="application/zip" sparkle:edSignature="\(signature)"/>
            <sparkle:version>\(build)</sparkle:version><sparkle:shortVersionString>0.5.0</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>\(minimumSystem)</sparkle:minimumSystemVersion>
            </item></channel></rss>
            """
            if signed {
                let bytes = Data(xml.utf8)
                let sig = try key.signature(for: bytes).base64EncodedString()
                xml += "<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(bytes.count)\n-->"
            }
            try Data(xml.utf8).write(to: root.appendingPathComponent("appcast.xml"))
            let done = expectation(description: "Read local update feed")
            engine.check { result in
                XCTAssertEqual(result, expected, line: line)
                done.fulfill()
            }
            wait(for: [done], timeout: 12)
        }

        let release = AppRelease(version: "0.5.0", build: "7", downloadable: true)
        try probe(.available(release))
        let item = try XCTUnwrap(observer.item)
        let driver = AppInstallDriver(hostBundle: bundle, delegate: nil)
        driver.requested = try XCTUnwrap(SignedUpdate(item: item))
        var idle = true
        driver.isIdle = { idle }
        XCTAssertTrue(driver.accept(item))
        driver.showReady { XCTAssertEqual($0, .install) }
        idle = false
        driver.showReady { XCTAssertEqual($0, .skip) }
        XCTAssertFalse(driver.accept(item))
        idle = true

        // A new signed archive with the same build and version still needs fresh consent.
        try probe(.available(release), archive: "Replacement.zip")
        XCTAssertFalse(driver.accept(try XCTUnwrap(observer.item)))
        XCTAssertEqual(driver.finish(error: nil), .recheck)
        try probe(.current, build: 6)
        try probe(.incompatible, minimumSystem: "99.0")
        try probe(.unavailable, signed: false)
        var action: AppInstallOfferAction?
        try engine.install(release, offerKey: engine.cacheKey) { action = $0 }
        XCTAssertEqual(action, .recheck)
        let requests = try String(contentsOf: root.appendingPathComponent("requests"), encoding: .utf8)
        XCTAssertEqual(requests.split(separator: "\n"), Array(repeating: "/appcast.xml", count: 5))
    }
}
