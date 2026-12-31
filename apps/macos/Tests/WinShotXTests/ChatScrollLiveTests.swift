import AppKit
import ScreenCaptureKit
import XCTest
@testable import WinShotX

/// Real foreign windows, system wheel delivery and the production capture loop.
/// WINSHOT_TEST_LIVE_SCROLL=1 swift test --filter ChatScrollLiveTests
@MainActor
final class ChatScrollLiveTests: Round18LiveCase {
    private let box = CGRect(x: 410, y: 260, width: 720, height: 500)

    private func prepare() throws {
        let environment = ProcessInfo.processInfo.environment
        try XCTSkipUnless(environment["WINSHOT_TEST_LIVE_SCROLL"] == "1" || environment["WINSHOT_TEST_CHAT_SCROLL"] == "1")
        print("Wheel preflight", AXIsProcessTrusted(), CGPreflightPostEventAccess(), CGPreflightScreenCaptureAccess())
        try XCTSkipUnless(AXIsProcessTrusted() && CGPreflightPostEventAccess() && CGPreflightScreenCaptureAccess())
        let app = NSApplication.shared, policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        let original = try XCTUnwrap(CGEvent(source: nil)).location
        addTeardownBlock { @MainActor in
            CGWarpMouseCursorPosition(original)
            app.setActivationPolicy(policy)
        }
    }

    func testAppKitFourDirections() async throws {
        try prepare()
        let fixture = try await foreignWindows([(box, .white)], level: .normal)
        for across in [false, true] {
            try fixture.clear(0)
            func move(_ p: Int) throws {
                try fixture.exactPane(across: across, to: p)
            }
            try move(0)
            try await exercise(fixture, across: across, end: across ? 720 : 380, move: move,
                               position: { try fixture.position(across: across) })
        }
    }

    func testPointerExitPauseAndManualWheelTakeover() async throws {
        try prepare()
        let fixture = try await foreignWindows([(box, .white)], level: .normal)
        try fixture.exactPane(across: false, to: 0)
        let windows = try await ScreenCapture.shareable().windows
        let window = try XCTUnwrap(windows.first { $0.windowID == fixture.ids[0] })
        let capture = try ScrollingCapture(window: window, viewport: window.frame, direction: .down)
        let task = Task { try await capture.run() }
        defer { capture.cancel() }
        try await wait("controls") { capture.panel != nil }
        capture.start()
        capture.cycleSpeed()
        XCTAssertEqual(capture.speed, .slow)
        let height = Int(box.height * CGFloat(SCContentFilter(desktopIndependentWindow: window).pointPixelScale))
        let start = CGPoint(x: window.frame.midX, y: window.frame.midY)
        CGWarpMouseCursorPosition(start)
        capture.toggleAuto()
        try await wait("first step") { capture.preview.extent > height }
        CGWarpMouseCursorPosition(CGPoint(x: window.frame.midX, y: window.frame.maxY + 8))
        try await wait("pointer exit") { capture.hint == .moveCursorHere }
        let held = try fixture.position(across: false)
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(try fixture.position(across: false), held)
        capture.togglePause()
        CGWarpMouseCursorPosition(start)
        try await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(try fixture.position(across: false), held)
        capture.cycleSpeed()
        XCTAssertEqual(capture.speed, .medium)
        capture.togglePause()
        try await wait("resume") { ((try? fixture.position(across: false)) ?? 0) > (held ?? 0) }
        // This untagged wheel stays within the test process.
        let wheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                         wheel1: 3, wheel2: 0, wheel3: 0))
        NSApp.sendEvent(try XCTUnwrap(NSEvent(cgEvent: wheel)))
        XCTAssertFalse(capture.automatic, "Manual input should stop auto-scroll on the same event")
        XCTAssertNotEqual(capture.previewCaption.stringValue, "Reached end · Done")
        capture.cancel()
        _ = try await task.value
    }

    private func html(across: Bool) -> String {
        """
        <!doctype html><style>
        *{margin:0;box-sizing:border-box}::-webkit-scrollbar{display:none}
        body{font:16px system-ui;color:white;background:#182233}
        header,footer,main{position:absolute;width:100%}
        header{height:48px;padding:14px}footer{bottom:0;height:190px;padding:24px;background:#293447}
        main{outline:none;top:48px;bottom:190px;overflow:auto;background:#fff;color:#132135;overscroll-behavior:none}
        article{will-change:transform;width:\(across ? 1440 : 720)px;height:\(across ? 262 : 982)px;overflow:hidden}
        p{overflow:hidden;white-space:nowrap;height:42px;line-height:42px;margin:0 12px 7px;padding-left:10px;background:#cce1f6}
        p:nth-child(even){margin-left:65px;background:#ddd}span{display:inline-block;width:145px}
        </style><header>WinShot · Chat</header><main id="pane"><article></article></main>
        <footer>Ask anything…<br><br>＋ Attach</footer>
        <script>document.querySelector("article").innerHTML = Array.from({length:21},(_,i)=>
          '<p>'+Array.from({length:9},(_,j)=>'<span>Row '+i+' · '+((i*719+j*371+7)*131%99991)+'</span>').join('')+'</p>').join('')
        </script>
        """
    }

    func testWebKitChatFourDirectionsAndFastReversal() async throws {
        try prepare()
        let fixture = try await foreignWindows([(box, .white)], level: .normal)
        for across in [false, true] {
            try fixture.clear(0)
            try fixture.loadHTML(html(across: across))
            let key = across ? "scrollLeft" : "scrollTop"
            try await wait("chat layout") { (try? fixture.javascript("document.querySelectorAll('p').length")) == "21" }
            try await exercise(fixture, across: across, end: 720, chat: true,
                               move: { try fixture.javascript("pane.\(key)=\($0)") },
                               position: { Int(try fixture.javascript("pane.\(key)")) })
        }
    }

    func testFloatingWebKitComposer() async throws {
        try prepare()
        let fixture = try await foreignWindows([(box, .white)], level: .normal)
        // Same 190pt exclusion as the docked composer, but content remains
        // in motion below it and on both sides. Only the end sample may
        // contribute this band to the expected image.
        try fixture.loadHTML(html(across: false) + """
        <style>
        main{bottom:0}article{height:1172px}
        footer{left:130px;right:130px;width:auto;height:150px;bottom:10px;border-radius:22px;pointer-events:none}
        footer:before{content:"";position:absolute;top:-30px;left:0;right:0;height:30px;
                      background:linear-gradient(transparent,rgba(30,40,60,.16))}
        </style>
        """)
        try await wait("floating chat layout") { (try? fixture.javascript("document.querySelector('article')?.offsetHeight")) == "1172" }
        try await exercise(fixture, across: false, end: 720, chat: true,
                           move: { try fixture.javascript("pane.scrollTop=\($0)") },
                           position: { Int(try fixture.javascript("pane.scrollTop")) })
    }

    // Optional local Electron distribution. Keep all profile data in the test
    // folder, disable the system credential store and load only our own HTML.
    func testIsolatedElectronChat() async throws {
        let binary = ProcessInfo.processInfo.environment["WINSHOT_TEST_ELECTRON"]
        try XCTSkipUnless(binary != nil, "Set WINSHOT_TEST_ELECTRON to the standalone Electron executable.")
        try prepare()
        let directory = try folder()
        let script = directory.appendingPathComponent("main.js")
        try """
        const {app, BrowserWindow} = require('electron');
        const fs = require('node:fs');
        let w;
        app.whenReady().then(async () => {
          w = new BrowserWindow({x:410,y:320,width:720,height:500,frame:false,show:false,hasShadow:false,
                                 roundedCorners:false,webPreferences:{sandbox:true}});
          await w.loadFile(__dirname+'/chat.html');
          w.showInactive();
          fs.writeFileSync(__dirname+'/ready', process.versions.chrome);
          require('node:readline').createInterface({input:process.stdin}).on('line',async line=>{
            const value=await w.webContents.executeJavaScript(line.slice(5));
            console.log('ok '+value);
          }).on('close',()=>app.quit());
        });
        setTimeout(()=>app.quit(),60000);
        """.write(to: script, atomically: true, encoding: .utf8)
        // Rasterize text once. Chromium's tiled text can otherwise change
        // antialiasing by one level at the same offset after a reversal.
        let document = html(across: false) + """
        <script>
        function render(wide) {
          const article=document.querySelector('article'), c=document.createElement('canvas');
          c.width=wide?1440:720; c.height=wide?262:982;
          article.style.width=c.width+'px'; article.style.height=c.height+'px';
          const g=c.getContext('2d',{alpha:false}); g.fillStyle='#fff'; g.fillRect(0,0,c.width,c.height); g.font='16px system-ui';
          for(let i=0;i<21;i++){
            const x=i%2?65:12;
            g.fillStyle=i%2?'#ddd':'#cce1f6';
            g.beginPath();g.roundRect(x,i*49,c.width-x-12,42,12);g.fill();
            g.fillStyle='#132135';
            for(let j=0;j<(wide?9:4);j++)
              g.fillText('Row '+i+' · '+((i*719+j*371+7)*131%99991), x+12+j*145,i*49+26);
          }
          // Use a fixed palette for the source, before display. This avoids
          // dithering of some antialiased colors when the GPU retiles.
          const pixels=g.getImageData(0,0,c.width,c.height);
          for(let i=0;i<pixels.data.length;i+=4)
            for(let k=0;k<3;k++) pixels.data[i+k]=Math.round(pixels.data[i+k]/17)*17;
          g.putImageData(pixels,0,0);
          article.replaceChildren(c);
        }
        </script>
        """
        try document.write(to: directory.appendingPathComponent("chat.html"), atomically: true, encoding: .utf8)
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(binary))
        process.arguments = ["--user-data-dir=\(directory.path)/profile", "--use-mock-keychain", "--password-store=basic",
                             "--force-color-profile=srgb", "--disable-background-networking", script.path]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        defer {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.waitUntilExit() }
        }
        let ready = directory.appendingPathComponent("ready")
        try await wait("isolated Electron") { FileManager.default.fileExists(atPath: ready.path) }
        print("Chromium", try String(contentsOf: ready, encoding: .utf8))
        try await Task.sleep(for: .milliseconds(350))
        let windows = try await ScreenCapture.shareable().windows
        let window = try XCTUnwrap(windows.first {
            $0.owningApplication?.processID == process.processIdentifier && $0.frame.size == box.size
        })
        let fixture = ForeignWindows(ids: [window.windowID], input: input.fileHandleForWriting,
                                     output: output.fileHandleForReading)
        for across in [false, true] {
            try fixture.javascript("render(\(across))")
            let key = across ? "scrollLeft" : "scrollTop"
            try await exercise(fixture, across: across, end: 720, chat: true, electron: true,
                               move: { try fixture.javascript("pane.\(key)=\($0)") },
                               position: { Int(try fixture.javascript("pane.\(key)")) })
        }
    }

    private func exercise(_ fixture: ForeignWindows, across: Bool, end: Int, chat: Bool = false, electron: Bool = false,
                          move: (Int) throws -> Void, position: () throws -> Int?) async throws {
        let windows = try await ScreenCapture.shareable().windows
        let window = try XCTUnwrap(windows.first { $0.windowID == fixture.ids[0] })
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = Int(filter.pointPixelScale)
        let modes: [ScrollDirection?] = across ? [.horizontal, .left] : [.down, .up, nil]
        for direction in modes {
            let stream = ScrollStream(filter, window: window.frame, viewport: window.frame)
            // Independent stationary samples, never taken from the capture under test.
            var reference: [(Int, CGImage)] = []
            for p in [0, end/4, end/2, 3*end/4, end] {
                try move(p)
                try await Task.sleep(for: .milliseconds(170))
                XCTAssertEqual(try position(), p)
                reference.append((p * scale, try await stream.image(latest: true)))
            }
            await stream.stop()
            let reverse = direction == .up || direction == .left
            try move(reverse ? end : 0)
            try await Task.sleep(for: .milliseconds(180))
            let capture = try ScrollingCapture(window: window, viewport: window.frame, direction: direction)
            let task = Task { try await capture.run() }
            defer { capture.cancel() }
            try await wait("HUD") { capture.panel != nil }
            try await click("Start capture")
            try await wait("first frame") { capture.preview.extent > 0 }
            try await Task.sleep(for: .milliseconds(250))
            if let direction {
                let button = try XCTUnwrap(capture.buttons["auto"])
                let hud = try XCTUnwrap(button.window)
                let rect = ScrollGeometry.global(fromAppKit: hud.convertToScreen(button.convert(button.bounds, to: nil)))
                let point = CGPoint(x: rect.midX.rounded(), y: rect.midY.rounded())
                XCTAssertFalse(window.frame.contains(point))
                CGWarpMouseCursorPosition(point)
                button.performClick(nil)
                XCTAssertTrue(capture.automatic)
                try await wait("auto stop \(direction)", seconds: 12) { !capture.automatic }
                print("Wheel", electron ? "Electron" : chat ? "WebKit" : "AppKit", direction, try position() as Any, capture.status.stringValue)
                XCTAssertEqual(CGEvent(source: nil)?.location, point)
                if let path = ProcessInfo.processInfo.environment["WINSHOT_PROOF_DIR"], direction == .down {
                    for (id, panel) in [("hud",capture.panel),("preview",capture.previewPanel),("dim",capture.dim?.panels.first)] {
                        let view = try XCTUnwrap(panel?.contentView)
                        try VisualProof.bitmap(view, scale: 1).write(to: URL(fileURLWithPath: path + "/"+id+".png"))
                    }
                }
                XCTAssertFalse(hud.isKeyWindow)
                XCTAssertEqual(capture.previewCaption.stringValue, "Reached end · Done")
            } else {
                for p in [1,2,3,2,1,2,3,4,5,6,5,6] {
                    try move(end * p / 6)
                    try await Task.sleep(for: .milliseconds(45))
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            XCTAssertEqual(try position(), reverse ? 0 : end)
            XCTAssertFalse(capture.usingScreenshotFallback)
            XCTAssertEqual(capture.buttons["done"]?.title, "Done · Enter")
            capture.done()
            let result = try await task.value
            let output = try XCTUnwrap(result)
            XCTAssertEqual(capture.dimensions.stringValue, "\(output.width) × \(output.height) px")
            try compare(output, reference, across: across, sticky: chat ? scale : 0)
        }
    }

    private func compare(_ output: CGImage, _ samples: [(Int, CGImage)], across: Bool, sticky: Int) throws {
        let frame = samples[0].1, extra = samples.last!.0
        let width = frame.width + (across ? extra : 0), height = frame.height + (across ? 0 : extra)
        XCTAssertEqual([output.width, output.height], [width, height])
        guard output.width == width && output.height == height else { return }
        let data = try XCTUnwrap(output.dataProvider?.data) as Data
        var checked = 0
        for (offset, source) in samples {
            let expected = try XCTUnwrap(source.dataProvider?.data) as Data
            let top = across || offset == 0 ? 0 : 48 * sticky
            let bottom = across || offset == extra ? source.height : source.height - 190 * sticky
            // Horizontal chat has full-width fixed top and bottom bars.
            for y in top..<bottom {
                let fixed = across && sticky > 0 && (y < 48 * sticky || y >= source.height - 190 * sticky)
                let x = fixed ? 0 : (across ? offset : 0)
                let row = across ? y : y + offset
                let start = row * output.bytesPerRow + 4*x
                let pos = y * source.bytesPerRow
                let count = 4 * source.width
                guard data[start..<start+count] == expected[pos..<pos+count] else {
                    let byte = (0..<count).first { data[start+$0] != expected[pos+$0] }!
                    let diffs = (0..<count).filter { data[start+$0] != expected[pos+$0] }
                    let delta = diffs.map { abs(Int(data[start+$0]) - Int(expected[pos+$0])) }.max()!
                    print("Difference",data[start+byte],expected[pos+byte],diffs.count,delta)
                    return XCTFail("Pixel mismatch at \(x+byte/4),\(row), viewport offset \(offset)")
                }
                if fixed {
                    let fill = expected[(pos+count-4)..<(pos+count)]
                    for col in source.width..<width where data[start+col*4..<start+col*4+4] != fill {
                        return XCTFail("Repeated horizontal chrome at \(col),\(row)")
                    }
                }
                checked += source.width
            }
        }
        print("Exact pixels compared including overlaps", checked)
    }
}
