import AppKit
import WinShotStartup
import WinShotCoreBridge

@_cdecl("winshot_open_features")
public func openFeatures(_ context: UnsafeMutableRawPointer) -> UnsafeMutableRawPointer {
    RustCore.checkABI()
    let address = UInt(bitPattern: context)
    let result = MainActor.assumeIsolated {
        let startup = Unmanaged<StartupContext>.fromOpaque(UnsafeMutableRawPointer(bitPattern: address)!).takeUnretainedValue()
        let arguments = ProcessInfo.processInfo.arguments
        let store: LocalStore
        if arguments.contains("--benchmark-no-hotkeys"), let index = arguments.firstIndex(of: "--ready-file"),
           arguments.indices.contains(index + 1) {
            let directory = URL(fileURLWithPath: arguments[index + 1]).deletingLastPathComponent()
                .appendingPathComponent("benchmark-settings", isDirectory: true)
            store = LocalStore(directory: directory)
        } else {
            store = LocalStore()
        }
        return UInt(bitPattern: Unmanaged.passRetained(WinShotApp(startup: startup, store: store)).toOpaque())
    }
    return UnsafeMutableRawPointer(bitPattern: result)!
}

@_cdecl("winshot_run_benchmark")
public func runBenchmark(_ path: UnsafePointer<CChar>?) -> Int32 {
    RustCore.checkABI()
    do {
        if let path {
            let project = Project(source: TextRecognition.fixture(), marks: [
                Mark(fields: ["type": "arrow", "points": [[20, 25], [135, 65]]]),
                Mark(fields: ["type": "rectangle", "rect": [150, 30, 100, 50]])
            ])
            try project.write(to: URL(fileURLWithPath: String(cString: path)))
        } else {
            let json = try JSONSerialization.data(withJSONObject: MediaBenchmark.measure(), options: [.prettyPrinted, .sortedKeys])
            print(String(decoding: json, as: UTF8.self))
        }
        return 0
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        return 1
    }
}

@_cdecl("winshot_write_visual_proof")
public func writeVisualProof(_ path: UnsafePointer<CChar>) -> Int32 {
    MainActor.assumeIsolated {
        do {
            RustCore.checkABI()
            _ = NSApplication.shared
            try VisualProof.write(to: URL(fileURLWithPath: String(cString: path), isDirectory: true))
            return 0
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            return 1
        }
    }
}

@_cdecl("winshot_import_windows_settings")
public func importWindowsSettings(_ path: UnsafePointer<CChar>) -> Int32 {
    do {
        let store = LocalStore()
        let current = store.load("settings.json", fallback: Settings())
        let data = try Data(contentsOf: URL(fileURLWithPath: String(cString: path)))
        let imported = try Settings.importingWindowsSnapshot(data: data, preservingSaveFolder: current.saveFolder)
        try store.write(imported, as: "settings.json")
        return 0
    } catch {
        FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
        return 1
    }
}
