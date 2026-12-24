// swift-tools-version:6.0
// NanoCore: the Nano Cortex Bluetooth protocol (framing, protobuf-style codec,
// message builders and parsers, device state) with no UI and no CoreBluetooth
// dependency, so it is testable headless against recorded packets.
import PackageDescription

let package = Package(
    name: "NanoCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "NanoCore", targets: ["NanoCore"]),
        // The hardware test kit's logic (docs/PEDAL-TEST-KIT.md). Only the developer tool links it, never the app.
        .library(name: "PedalTestKit", targets: ["PedalTestKit"]),
    ],
    targets: [
        .target(name: "NanoCore", resources: [.copy("Resources/format")]),
        .target(name: "PedalTestKit", dependencies: ["NanoCore"]),
        .testTarget(name: "NanoCoreTests", dependencies: ["NanoCore"]),
        .testTarget(name: "PedalTestKitTests", dependencies: ["PedalTestKit", "NanoCore"]),
    ]
)
