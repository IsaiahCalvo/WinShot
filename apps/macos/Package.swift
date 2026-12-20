// swift-tools-version: 5.10
import Foundation
import PackageDescription

let rustArchive = Context.environment["WINSHOT_FFI_ARCHIVE"]
let package = Package(
    name: "WinShotX",
    platforms: [.macOS("15.0")],
    products: [.executable(name: "WinShotX", targets: ["WinShotX"])],
    targets: [
        .target(
            name: "WinShotCoreBridge",
            cSettings: rustArchive == nil ? [] : [.define("WINSHOT_LINK_RUST")],
            linkerSettings: [.linkedLibrary("archive")] + (rustArchive.map { [.unsafeFlags(["-Xlinker", "-force_load", "-Xlinker", $0])] } ?? [])
        ),
        .executableTarget(
            name: "WinShotX",
            dependencies: ["WinShotCoreBridge"],
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-dead_strip"], .when(configuration: .release))]
        ),
        .testTarget(name: "WinShotXTests", dependencies: ["WinShotX"])
    ]
)
