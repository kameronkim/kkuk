// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Kkuk",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Kkuk", targets: ["Kkuk"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "KkukCore", path: "Kkuk/Core"),
        .target(name: "KkukFinderSession", path: "Kkuk/Finder/Session"),
        .executableTarget(
            name: "Kkuk", dependencies: ["KkukCore", "KkukFinderSession", .product(name: "Sparkle", package: "Sparkle")],
            path: "Kkuk", exclude: ["Core", "Finder/Session", "Resources"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .target(name: "KkukTestSupport", path: "Tests/TestSupport"),
        .testTarget(name: "KkukFinderSessionTests", dependencies: ["KkukFinderSession"], path: "Tests/FinderSessionTests"),
        .testTarget(
            name: "KkukAppModelTests", dependencies: ["Kkuk", "KkukCore", "KkukFinderSession", "KkukTestSupport"],
            path: "Tests/AppModelTests"
        ),
        .testTarget(name: "KkukCoreUnitTests", dependencies: ["KkukCore"], path: "Tests/CoreUnitTests"),
        .testTarget(name: "KkukArchiveIntegrationTests", dependencies: ["KkukCore", "KkukTestSupport"], path: "Tests/ArchiveIntegrationTests")
    ]
)
