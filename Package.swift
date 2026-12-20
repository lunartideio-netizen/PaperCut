// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PaperCut",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "PaperCutCore", targets: ["PaperCutCore"]),
        .executable(name: "PaperCut", targets: ["PaperCut"])
    ],
    targets: [
        .target(
            name: "PaperCutCore",
            path: "Sources/PaperCutCore"
        ),
        .executableTarget(
            name: "PaperCut",
            dependencies: ["PaperCutCore"],
            path: "Sources/PaperCut"
        ),
        .testTarget(
            name: "PaperCutTests",
            dependencies: ["PaperCutCore"],
            path: "Tests/PaperCutTests"
        )
    ]
)
