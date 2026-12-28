// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Parachute",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ParachuteCore", targets: ["ParachuteCore"]),
        .executable(name: "Parachute", targets: ["ParachuteApp"]),
        .executable(name: "cua-e2e-test", targets: ["CUAE2ETest"])
    ],
    targets: [
        .target(
            name: "CONNXRuntime",
            path: "Sources/CONNXRuntime",
            publicHeadersPath: "include"
        ),
        .target(
            name: "ParachuteCore",
            dependencies: ["CONNXRuntime"],
            path: "Sources/ParachuteCore",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "ParachuteApp",
            dependencies: ["ParachuteCore"],
            path: "Sources/ParachuteApp",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .executableTarget(
            name: "CUAE2ETest",
            dependencies: ["ParachuteCore"],
            path: "Sources/CUAE2ETest",
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
