import AppKit

let process = Int32(CommandLine.arguments[1])!
let bundle = URL(fileURLWithPath: CommandLine.arguments[2])
let image = URL(fileURLWithPath: CommandLine.arguments[3])
let profile = URL(fileURLWithPath: CommandLine.arguments[4])
guard let app = NSRunningApplication(processIdentifier: process) else { exit(1) }
let start = DispatchTime.now().uptimeNanoseconds
let config = NSWorkspace.OpenConfiguration()
config.activates = false
var launchError: Error?
NSWorkspace.shared.open([image], withApplicationAt: bundle, configuration: config) { _, error in
    launchError = error
}
let deadline = Date().addingTimeInterval(5)
var seen: UInt64?
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    if let launchError { throw launchError }
    let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    if seen == nil, list.contains(where: { info in
        guard (info[kCGWindowOwnerPID as String] as? Int32) == process,
              let bounds = info[kCGWindowBounds as String] as? [String: CGFloat] else { return false }
        return (bounds["Width"] ?? 0) >= 680 && (bounds["Height"] ?? 0) >= 380
            && (info[kCGWindowLayer as String] as? Int) == 0 && info[kCGWindowIsOnscreen as String] as? Bool == true
    }) {
        seen = DispatchTime.now().uptimeNanoseconds
    }
    if let seen, let data = try? Data(contentsOf: profile),
       var timings = try JSONSerialization.jsonObject(with: data) as? [String: UInt64] {
        timings["request"] = start
        timings["onscreen"] = seen
        let output = try JSONSerialization.data(withJSONObject: timings)
        print(String(decoding: output, as: UTF8.self))
        exit(0)
    }
    if app.isTerminated { break }
}
print("editor_window_detected=false")
exit(1)
