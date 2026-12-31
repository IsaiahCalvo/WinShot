import AppKit
import ScreenCaptureKit
import WinShotCoreBridge
import XCTest
@testable import WinShotX

@MainActor
final class ScrollRoundThreeTests: Round18LiveCase {
    func testPartialCoverDoesNotRedirectWheelEvents() {
        let viewport = CGRect(x: 100, y: 100, width: 600, height: 400)
        let (left, right) = viewport.divided(atDistance: 300, from: .minXEdge)
        let windows: [(CGWindowID, CGRect)] = [(2, left), (1, viewport)]
        XCTAssertEqual(ScrollingCapture.visibleFrame(of: 1, covering: viewport, in: windows, isolated: true), viewport)
        XCTAssertFalse(ScrollingCapture.canScroll(1, at: CGPoint(x: 150, y: 130), in: viewport, windows: windows))
        XCTAssertTrue(ScrollingCapture.canScroll(1, at: CGPoint(x: 450, y: 130), in: viewport, windows: windows))
        XCTAssertNil(ScrollingCapture.visibleFrame(of: 1, covering: viewport, in: [(3, right)] + windows, isolated: true))
        XCTAssertNil(ScrollingCapture.visibleFrame(of: 9, covering: viewport, in: windows, isolated: true))
    }

    func testOnlyLoadingPagesGetAnExtendedSettleWindow() {
        XCTAssertEqual(ScrollPolling.quietTime(loading: false), 48)
        XCTAssertGreaterThanOrEqual(ScrollPolling.quietTime(loading: true), 200)
        XCTAssertLessThan(ScrollPolling.quietTime(loading: true), ScrollPolling.settleTimeoutMilliseconds)
    }

    // A second, opaque window covers part of the scrolling pane. All motion
    // stays inside the fixture's WKWebView, even if the user moves the mouse.
    func testPartiallyCoveredWebKitPanes() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        _ = NSApplication.shared
        let frame = CGRect(x: 110, y: 120, width: 960, height: 640)
        let cover = CGRect(x: 302, y: 250, width: 160, height: 180)
        let windows = try await foreignWindows([(frame, .white), (cover, .purple)])
        try windows.loadHTML("""
        <!doctype html><style>
        *{box-sizing:border-box}body{margin:0;font:16px -apple-system;background:#282b34;color:white}
        aside{width:220px;line-height:44px;padding-left:14px}header,footer,section{position:absolute;left:220px;right:0}
        header,footer{height:60px;padding:18px;background:#363a42}header{top:0}footer{bottom:0}
        section{top:60px;bottom:60px;overflow:auto}::-webkit-scrollbar{display:none}
        .mail section{background:#f9f6ee;color:#252525}.mail article{background:white;margin:auto;width:420px}
        .messages article{background:white;color:#222}.messages p{background:#eee;border-radius:20px;margin-right:150px}
        .messages p:nth-child(even){background:#1677ed;color:white;margin:0 0 0 150px}
        p,pre{height:80px;margin:0;padding:12px;line-height:26px;overflow:hidden}
        pre{background:#171920;overflow-x:auto}span{display:inline-block;width:160px}
        @keyframes blink{50%{opacity:0}}i{animation:blink 0.6s steps(1) infinite}
        </style><aside></aside><header></header><section><article></article></section><footer></footer>
        <script>
        const el=s=>document.querySelector(s), pane=el('section');
        let tokens=0;
        setInterval(()=>{
          if (['Grok','Claude Code'].includes(document.body.className))
            el('footer').textContent='Generating code · '+(++tokens)+' tokens';
        },150);
        function load(mode,wide){
          document.body.className=mode;
          el('aside').innerHTML=Array.from({length:14},(_,i)=>(mode=='messages'?'Contact ':'Thread ')+(i+1)).join('<br>');
          el('header').textContent=mode=='mail'?'Archive     Delete     Move to     Relay':mode=='messages'?'Alex Morgan':mode;
          el('footer').innerHTML=mode=='mail'?'[ Reply ]    [ Forward ]':(mode=='messages'?'iMessage':'Ask a question')+' <i>|</i>';
          el('article').style.width=wide?'1920px':'';
          el('article').innerHTML=Array.from({length:24},(_,i)=>{
            const id=(i+37)*71893%99991;
            const code=Array.from({length:12},(_,j)=>'<span>'+((id+37*j)*8191%999983)+' '+(j+1)+'</span>').join('');
            if(wide||((mode=='T3 Code'||mode=='Grok'||mode=='Claude Code')&&i%3==0))
              return '<pre>const result'+i+' =<br>'+code+'</pre>';
            return '<p>Update '+id+' &nbsp; · &nbsp; '+(i+1)+'<br>Review the changes in section '+(id%173)+'.</p>'
          }).join('');
          pane.scrollTo(0,0);
        }
        </script>
        """)
        try await wait("local WebKit page") { (try? windows.javascript("typeof load")) == "function" }
        let content = try await ScreenCapture.shareable()
        let target = try XCTUnwrap(content.windows.first { $0.windowID == windows.ids[0] })
        let viewport = CGRect(x: target.frame.minX + 220, y: target.frame.minY + 60, width: 740, height: 520)
        let filter = SCContentFilter(desktopIndependentWindow: target)
        let stream = ScrollStream(filter, window: target.frame, viewport: viewport)
        let scale = Int(filter.pointPixelScale)
        _ = try ScrollingCapture(window: target, viewport: viewport, direction: .down)
        for name in ["T3 Code", "messages", "mail", "Grok", "Claude Code"] {
            for across in [false, true] where !across || (name != "messages" && name != "mail") {
                try windows.javascript("load('\(name)',\(across))")
                let last = across ? 1180 : 1400
                var points = Array(stride(from: 0, to: last, by: 140)) + [last]
                if name == "messages" { points.reverse() }
                else { points += points.dropLast().reversed() }
                var frames = [CGImage]()
                for p in points {
                    let code = across ? "pane.scrollLeft=\(p);pane.scrollLeft" : "pane.scrollTop=\(p);pane.scrollTop"
                    XCTAssertEqual(try windows.javascript(code), String(p))
                    try await Task.sleep(for: .milliseconds(100))
                    frames.append(try await stream.image(latest: true))
                }
                let stitch = try RustScroll(first: frames[0], horizontal: across)
                for i in 1..<frames.count {
                    let delta = (points[i] - points[i-1]) * scale
                    XCTAssertEqual(try stitch.track(frames[i]), .moved(delta), "\(name) at \(points[i])")
                }
                let image = try stitch.finish()
                XCTAssertEqual(image.width, (across ? 1920 : 740) * scale)
                XCTAssertEqual(image.height, (across ? 520 : 1920) * scale)
                // Compare every viewport with the corresponding output region.
                for (p, source) in zip(points, frames) {
                    let rect = CGRect(x: across ? p * scale : 0, y: across ? 0 : p * scale,
                                      width: source.width, height: source.height)
                    let crop = try XCTUnwrap(image.cropping(to: rect))
                    let a = try XCTUnwrap(crop.dataProvider?.data), b = try XCTUnwrap(source.dataProvider?.data)
                    let x = try XCTUnwrap(CFDataGetBytePtr(a)), y = try XCTUnwrap(CFDataGetBytePtr(b))
                    let matches = withExtendedLifetime((a,b)) {
                        (0..<source.height).allSatisfy {
                            memcmp(x + $0 * crop.bytesPerRow, y + $0 * source.bytesPerRow, 4 * source.width) == 0
                        }
                    }
                    XCTAssertTrue(matches, "\(name) at \(p)")
                }
                print("WebKit", name, across ? "horizontal" : "vertical", image.width, image.height)
            }
        }
        await stream.stop()
    }
}
