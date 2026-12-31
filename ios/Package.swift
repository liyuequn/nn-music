// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "FreeMusicCore",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "FreeMusicCore",
            targets: ["FreeMusicCore"]
        ),
        .executable(
            name: "FreeMusicCLI",
            targets: ["FreeMusicCLI"]
        )
    ],
    targets: [
        .target(
            name: "FreeMusicCore",
            path: "Sources/FreeMusicCore"
        ),
        .executableTarget(
            name: "FreeMusicCLI",
            dependencies: ["FreeMusicCore"],
            path: "Sources/FreeMusicCLI"
        ),
        .testTarget(
            name: "FreeMusicCoreTests",
            dependencies: ["FreeMusicCore"],
            path: "Tests/FreeMusicCoreTests"
        )
    ]
)
