// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WinShotStartup",
    platforms: [.macOS("15.0")],
    products: [.library(name: "WinShotStartup", type: .dynamic, targets: ["WinShotStartup"])],
    targets: [
        .target(name: "WinShotStartup", swiftSettings: [.unsafeFlags(["-Osize", "-Xfrontend", "-disable-reflection-metadata"], .when(configuration: .release))])
    ]
)
