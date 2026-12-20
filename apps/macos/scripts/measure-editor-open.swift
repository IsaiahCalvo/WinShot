import AppKit

var process = Int32(CommandLine.arguments[1])!
let cold = process == 0
let bundle = URL(fileURLWithPath: CommandLine.arguments[2])
let image = URL(fileURLWithPath: CommandLine.arguments[3])
let profile = URL(fileURLWithPath: CommandLine.arguments[4])
var app = cold ? nil : NSRunningApplication(processIdentifier: process)
guard cold || app != nil else { exit(1) }
func onscreenWindows() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}
let previous = Set(onscreenWindows().compactMap { $0[kCGWindowNumber as String] as? Int })
let start = DispatchTime.now().uptimeNanoseconds
let config = NSWorkspace.OpenConfiguration()
config.activates = false
if cold {
    config.createsNewApplicationInstance = true
    config.arguments = ["--ready-file", CommandLine.arguments[5], "--editor-profile", profile.path]
    if CommandLine.arguments.contains("--benchmark-no-hotkeys") { config.arguments.append("--benchmark-no-hotkeys") }
}
var launchError: Error?
NSWorkspace.shared.open([image], withApplicationAt: bundle, configuration: config) { opened, error in
    DispatchQueue.main.async {
        launchError = error
        if cold, let opened {
            process = opened.processIdentifier
            app = opened
        }
    }
}
let deadline = Date().addingTimeInterval(5)
var seen: UInt64?
while Date() < deadline {
    RunLoop.main.run(until: Date().addingTimeInterval(0.005))
    if let launchError { throw launchError }
    if seen == nil, onscreenWindows().contains(where: { info in
        guard (info[kCGWindowOwnerPID as String] as? Int32) == process,
              let id = info[kCGWindowNumber as String] as? Int, !previous.contains(id),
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
    if app?.isTerminated == true { break }
}
print("editor_window_detected=false")
exit(1)
