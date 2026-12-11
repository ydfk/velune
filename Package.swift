// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Velune",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "VeluneSync", targets: ["VeluneSync"]),
        .library(name: "VeluneConfiguration", targets: ["VeluneConfiguration"]),
        .library(name: "VeluneTunnel", targets: ["VeluneTunnel"])
    ],
    targets: [
        .target(name: "VeluneSync"),
        .target(name: "VeluneConfiguration", dependencies: ["VeluneSync"]),
        .target(name: "VeluneTunnel"),
        .testTarget(name: "VeluneTunnelTests", dependencies: ["VeluneTunnel"]),
        .testTarget(name: "VeluneConfigurationTests", dependencies: ["VeluneConfiguration", "VeluneSync"], resources: [.process("Fixtures")]),
        .testTarget(name: "VeluneSyncTests", dependencies: ["VeluneSync"])
    ]
)
