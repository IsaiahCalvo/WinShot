import AppKit

let arguments = CommandLine.arguments
if arguments.contains("--benchmark-media") {
    do {
        let metrics = try MediaBenchmark.measure()
        let json = try JSONSerialization.data(withJSONObject: metrics, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: json, as: UTF8.self))
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        exit(1)
    }
} else {
    let readyPath = arguments.firstIndex(of: "--ready-file").flatMap { index in
        arguments.indices.contains(index + 1) ? arguments[index + 1] : nil
    }
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        if Bundle.main.bundleIdentifier != "com.kalvoe.winshotx" { app.setActivationPolicy(.accessory) }
        let delegate = WinShotApp(benchmark: arguments.contains("--benchmark-no-hotkeys"), readyPath: readyPath)
        app.delegate = delegate
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
