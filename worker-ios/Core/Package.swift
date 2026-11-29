// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "WorkerCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v13)
    ],
    products: [
        .library(name: "WorkerCore", targets: ["WorkerCore"])
    ],
    targets: [
        // 从参考工程提取的 Mach-O / ZIP 核心，仅保留可审计的 C 源码。
        .target(
            name: "FairPlayedCore",
            path: "Sources/FairPlayedCore",
            publicHeadersPath: "include",
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "WorkerCore",
            dependencies: ["FairPlayedCore"],
            path: "Sources/WorkerCore"
        ),
        .testTarget(
            name: "WorkerCoreTests",
            dependencies: ["WorkerCore"],
            path: "Tests/WorkerCoreTests"
        )
    ]
)
