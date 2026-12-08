// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Velune",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "VeluneSync", targets: ["VeluneSync"]),
        .library(name: "VeluneConfiguration", targets: ["VeluneConfiguration"])
    ],
    targets: [
        .target(name: "VeluneSync"),
        .target(name: "VeluneConfiguration"),
        .testTarget(name: "VeluneConfigurationTests", dependencies: ["VeluneConfiguration"]),
        .testTarget(name: "VeluneSyncTests", dependencies: ["VeluneSync"])
    ]
)
