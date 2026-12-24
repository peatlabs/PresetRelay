// swift-tools-version:5.9
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "PresetRelayHost",
    platforms: [.macOS(.v12)],
    products: [
        .library(name: "PresetRelayHost", targets: ["PresetRelayHost"]),
        .library(name: "PresetRelayHostAudioUnit", targets: ["PresetRelayHostAudioUnit"]),
        .library(name: "PresetRelayHostProcess", targets: ["PresetRelayHostProcess"]),
        .executable(name: "presetrelay-worker", targets: ["presetrelay-worker"]),
        .executable(name: "presetrelay-scan", targets: ["presetrelay-scan"]),
    ],
    targets: [
        .target(name: "PresetRelayHost"),
        .target(name: "PresetRelayHostAudioUnit", dependencies: ["PresetRelayHost"]),
        .target(name: "PresetRelayWorker", dependencies: ["PresetRelayHost", "PresetRelayHostAudioUnit"]),
        .executableTarget(name: "presetrelay-worker", dependencies: ["PresetRelayWorker"]),
        .target(name: "PresetRelayHostProcess", dependencies: ["PresetRelayHost"]),
        .executableTarget(name: "presetrelay-scan", dependencies: ["PresetRelayHost", "PresetRelayHostProcess"]),
        .testTarget(name: "PresetRelayHostTests", dependencies: ["PresetRelayHost"]),
        .testTarget(
            name: "PresetRelayHostProcessTests", dependencies: ["PresetRelayHostProcess", "PresetRelayHostAudioUnit"]),
    ]
)
