// swift-tools-version: 5.10
import Foundation
import PackageDescription

let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent()
let rustArchive = repository.appendingPathComponent("target/release/libwinshot_ffi.a").path
let startup: Target.Dependency = .product(name: "WinShotStartup", package: "Startup")
let package = Package(
    name: "WinShotX",
    platforms: [.macOS("15.0")],
    products: [
        .executable(name: "WinShotX", targets: ["WinShotShell"]),
        .library(name: "WinShotFeatures", type: .dynamic, targets: ["WinShotX"])
    ],
    dependencies: [.package(path: "Startup")],
    targets: [
        .systemLibrary(name: "WinShotCore"),
        .target(
            name: "WinShotCoreBridge",
            dependencies: ["WinShotCore"],
            linkerSettings: [.unsafeFlags(["-Xlinker", rustArchive])]
        ),
        .target(name: "WinShotLegacyArchive", linkerSettings: [.linkedLibrary("archive")]),
        .executableTarget(name: "WinShotShell", dependencies: [startup],
                          swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]),
        .target(
            name: "WinShotX",
            dependencies: ["WinShotCoreBridge", "WinShotLegacyArchive", startup],
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]
        ),
        .testTarget(name: "WinShotXTests", dependencies: ["WinShotX", "WinShotCoreBridge", startup])
    ]
)
