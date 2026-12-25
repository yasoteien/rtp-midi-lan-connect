// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "RTPMIDILANSetup",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "RTPMIDILANSetup",
            targets: ["RTPMIDILANSetup"]
        )
    ],
    targets: [
        .executableTarget(
            name: "RTPMIDILANSetup"
        ),
        .testTarget(
            name: "RTPMIDILANSetupTests",
            dependencies: ["RTPMIDILANSetup"]
        )
    ]
)
