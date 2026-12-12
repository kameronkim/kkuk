// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Kkuk",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Kkuk", targets: ["Kkuk"])],
    dependencies: [.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1")],
    targets: [
        .target(name: "KkukCore", path: "Kkuk/Core"),
        .executableTarget(
            name: "Kkuk", dependencies: ["KkukCore", .product(name: "Sparkle", package: "Sparkle")],
            path: "Kkuk", exclude: ["Core", "Resources"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        .testTarget(name: "KkukAppModelTests", dependencies: ["Kkuk", "KkukCore"], path: "Tests/AppModelTests"),
        .testTarget(name: "KkukCoreUnitTests", dependencies: ["KkukCore"], path: "Tests/CoreUnitTests"),
        .testTarget(name: "KkukArchiveIntegrationTests", dependencies: ["KkukCore"], path: "Tests/ArchiveIntegrationTests")
    ]
)
