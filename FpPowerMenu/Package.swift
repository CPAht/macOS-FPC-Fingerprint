// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "FpPowerMenu",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "FpPowerMenu", targets: ["FpPowerMenu"])
    ],
    targets: [
        .executableTarget(
            name: "FpPowerMenu",
            path: "Sources/FpPowerMenu"
        )
    ]
)
