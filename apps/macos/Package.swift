// swift-tools-version: 5.10
import Foundation
import PackageDescription

let rustArchive = Context.environment["WINSHOT_FFI_ARCHIVE"]
let rustInclude = rustArchive.map {
    URL(fileURLWithPath: $0).deletingLastPathComponent().path
}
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
        .target(
            name: "WinShotCoreBridge",
            cSettings: rustInclude.map { [.define("WINSHOT_LINK_RUST"), .unsafeFlags(["-I", $0, "-Werror=incompatible-function-pointer-types"])] } ?? [],
            linkerSettings: [.linkedLibrary("archive")] + (rustArchive.map { [.unsafeFlags(["-Xlinker", $0])] } ?? [])
        ),
        .executableTarget(name: "WinShotShell", dependencies: [startup],
                          swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
                          linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]),
        .target(
            name: "WinShotX",
            dependencies: ["WinShotCoreBridge", startup],
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]
        ),
        .testTarget(name: "WinShotXTests", dependencies: ["WinShotX", startup])
    ]
)
