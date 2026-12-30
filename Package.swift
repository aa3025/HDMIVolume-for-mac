// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HDMIVolume",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "HDMIVolume", targets: ["HDMIVolume"])
    ],
    targets: [
        .executableTarget(
            name: "HDMIVolume",
            path: "Sources/HDMIVolume",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
