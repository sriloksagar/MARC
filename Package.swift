// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MARC",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "MARCCore", targets: ["MARCCore"]),
        .executable(name: "marc", targets: ["MARCCLI"]),
        .executable(name: "MARCApp", targets: ["MARCApp"])
    ],
    targets: [
        .target(
            name: "MARCCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Accelerate"),
                .linkedFramework("IOKit"),
                .linkedFramework("IOBluetooth"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "MARCCLI",
            dependencies: ["MARCCore"]
        ),
        .executableTarget(
            name: "MARCApp",
            dependencies: ["MARCCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "MARCCoreTests",
            dependencies: ["MARCCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
