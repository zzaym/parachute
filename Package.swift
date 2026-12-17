// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PIIRedactor",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "PIIShieldCore", targets: ["PIIShieldCore"]),
        .executable(name: "PIIShield", targets: ["PIIShieldApp"]),
        .executable(name: "cua-e2e-test", targets: ["CUAE2ETest"])
    ],
    targets: [
        .target(
            name: "CONNXRuntime",
            path: "Sources/CONNXRuntime",
            publicHeadersPath: "include"
        ),
        .target(
            name: "PIIShieldCore",
            dependencies: ["CONNXRuntime"],
            path: "Sources/PIIShieldCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "PIIShieldApp",
            dependencies: ["PIIShieldCore"],
            path: "Sources/PIIShieldApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "CUAE2ETest",
            dependencies: ["PIIShieldCore"],
            path: "Sources/CUAE2ETest",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
