import AppKit
import ScreenCaptureKit
import XCTest
@testable import WinShotX

final class MailScrollTests: Round18LiveCase {
    private let html = """
    <!doctype html><meta charset="utf-8">
    <style>
    * { box-sizing:border-box } ::-webkit-scrollbar { display:none }
    body { margin:0; height:2600px; font:16px/1.55 -apple-system; color:#23342e }
    body::after { content:""; position:fixed; left:0; bottom:0; width:16px; height:16px;
      background:radial-gradient(circle at top right, transparent 15.5px, #111 16px) }
    main { margin:0 5%; background:#f7f5ee; height:2250px }
    article { margin:auto; width:440px; background:white; height:100%; position:relative }
    section { position:absolute; left:30px; right:30px }
    header { margin:0 6%; height:150px; padding-top:22px }
    h1 { font-weight:500; font-size:23px; margin:0 0 19px }
    h2 { font-size:22px; line-height:1.2; letter-spacing:-.3px }
    small { color:#67736e } b { font-size:17px }
    aside,footer { background:#004b37; color:white; padding:30px }
    aside { font-size:34px; font-weight:bold }
    footer { position:absolute; bottom:0; width:100%; height:280px }
    .box { background:#f4f1e5; padding:10px 24px 24px; border-radius:14px }
    a { display:block; color:#046b50; padding:14px 0; border-bottom:1px solid #ddd }
    button { border:1px solid #747775; border-radius:32px; font:15px -apple-system; background:white;
             margin-right:10px; padding:12px 22px; color:#404441 }
    .button { background:#006746; color:white; font-weight:bold; border:none }
    nav { padding:32px 6% }
    </style>
    <header><h1>Action required to finish your application</h1>
    <b>Relay</b> &nbsp; <small>&lt;applications@example.test&gt; &nbsp; · &nbsp; Dec 18</small><br><small>to me ▾</small></header>
    <main><article>
    <aside>Relay</aside>
    <section style="top:150px"><h2>One last step for your business</h2>
    <p>Hi Sam,</p><p>Thanks for applying. We reviewed the documents you provided and need a little more information to finish setting up your account.</p>
    <p>Sign in and select your business to see which details need your attention. You can save your progress and return to the form any time.</p></section>
    <section class="box" style="top:510px"><h2>Upload the following missing or incomplete documents</h2>
    <p>Check that every page is visible and the business name matches your application.</p><br>
    <b>Employer Identification Number Confirmation</b><p>Upload the original confirmation letter or a replacement letter showing the full number, legal name and address of your business.</p>
    <p>We accept a PDF or a clear photo of the document.</p><br>
    <button class="button">Add missing information</button></section>
    <section style="top:1100px"><h2>Getting Your EIN confirmation</h2>
    <p>Look for the letter you received when you registered your business. If you applied online, you may have downloaded the confirmation as a PDF.</p>
    <p>Can't find your copy? You can request a replacement and submit it through the same secure form.</p>
    <p>Once we have your documents, our team will review your application and follow up by email.</p></section>
    <section style="top:1530px"><h2>Have questions?</h2>
    <a>Visit the help center ↗</a><a>Learn about accepted documents ↗</a><a>Contact our support team ↗</a>
    <p>Thanks for choosing Relay,<br><b>The applications team</b></p></section>
    <footer><h2>Relay Financial</h2><p>Business banking that puts you in control.</p>
    <p>This is a service message about your application. Please use the secure form for all documents.</p>Privacy &nbsp; · &nbsp; Terms &nbsp; · &nbsp; Support</footer>
    </article></main><nav><button>↩ Reply</button><button>↪ Forward</button><button>😊</button></nav>
    <script>window.steps=[];window.addEventListener('scroll',()=>steps.push(scrollY))</script>
    """

    /// Compare each row against an independent series of stationary screenshots.
    /// Hash broad luminance classes to tolerate display dithering.
    private func rows(_ image: CGImage, reference: Bool = false) throws -> [UInt64] {
        let w = image.width, h = image.height
        let context = try XCTUnwrap(Images.context(w, h))
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        var result = [UInt64](), dirty = 0
        for y in 0..<h {
            let p = data + y * context.bytesPerRow
            var hash = UInt64(0)
            for x in 0..<min(48,w) where min(p[x*4],p[x*4+1],p[x*4+2],p[x*4+3]) < 235 { dirty += 1 }
            for x in stride(from: 48, to: w, by: 4) {
                if p[x*4+1] < 160 { hash = (hash ^ UInt64(x)) &* 1_099_511_628_211 }
            }
            result.append(hash)
        }
        if reference { XCTAssertGreaterThan(dirty, 0, "Fixture must have an opaque rounded corner") }
        else { XCTAssertEqual(dirty, 0, "Cursor, transparency or overlay on the left edge") }
        return result
    }

    @MainActor
    func testLiveRelayMail() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        try XCTSkipUnless(CGPreflightScreenCaptureAccess() && AXIsProcessTrusted() && CGPreflightPostEventAccess(),
                          "Live wheel events require Screen Recording and Accessibility.")
        let app = NSApplication.shared, policy = app.activationPolicy()
        app.setActivationPolicy(.accessory)
        defer { app.setActivationPolicy(policy) }
        let screen = try XCTUnwrap(NSScreen.screens.first)
        let rect = CGRect(x: screen.visibleFrame.midX - 500, y: screen.visibleFrame.maxY - 734,
                          width: 1000, height: 700).integral
        let page = try await foreignWindows([(rect, .white)], level: .normal)
        try page.loadHTML(html)
        try await wait("mail document") { (try? page.javascript("document.body?.scrollHeight")) == "2600" }
        let shareable = try await ScreenCapture.shareable()
        let window = try XCTUnwrap(shareable.windows.first { $0.windowID == page.ids[0] })
        let viewport = window.frame, filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = Int(filter.pointPixelScale)
        let original = try XCTUnwrap(CGEvent(source: nil)).location
        defer { CGWarpMouseCursorPosition(original) }
        CGWarpMouseCursorPosition(CGPoint(x: viewport.minX + 2, y: viewport.midY))
        let still = ScreenCapture.ScrollSnapshot(filter, window: window.frame, viewport: viewport)
        let sections = ["h1", "aside", ".box h2", ".box b", ".button", "section:nth-of-type(3) h2",
                        "section a", "footer h2", "nav button"]
        let positions = try sections.map { selector in
            let js = "Math.round(document.querySelector('\(selector)').getBoundingClientRect().top)"
            return try XCTUnwrap(Int(page.javascript(js))) * scale
        }
        XCTAssertEqual(positions, positions.sorted())
        var reference: [UInt64] = []
        for y in [0, 700, 1400, 1900] {
            try page.javascript("scrollTo(0,\(y))")
            try await Task.sleep(for: .milliseconds(240))
            let snapshot = try await still.image()
            reference += try rows(snapshot, reference: true).dropFirst(reference.count - y * scale)
        }
        XCTAssertEqual(reference.count, 2600 * scale)
        var first: [UInt64]?
        for auto in [false,true] {
            try page.javascript("scrollTo(0,0)")
            try await Task.sleep(for: .milliseconds(240))
            try page.javascript("steps=[]")
            let capture = try ScrollingCapture(window: window, viewport: viewport, direction: nil)
            let task = Task { try await capture.run() }
            defer { capture.cancel() }
            try await wait("capture controls") { capture.panel != nil }
            capture.start(auto: auto)
            try await wait("first WebKit frame") { capture.preview.extent > 0 }
            if auto {
                try await wait("automatic stop", seconds: 20) { !capture.automatic }
                print("Auto stopped", capture.status.stringValue, try page.javascript("steps.join(',')"))
                XCTAssertEqual(capture.status.stringValue, "Reached end · Done")
                XCTAssertEqual(try page.javascript("scrollY"), "1900")
                let largest = try page.javascript("Math.max(...steps.map((y,i)=>y-(steps[i-1]||0)))")
                XCTAssertLessThanOrEqual(Int(largest) ?? Int.max, 350)
            } else {
                // Ease out of a fast flick, reverse repeatedly at the end, then
                // return to the middle and down in jumps larger than a viewport.
                // Bound velocity per animation frame even if a loaded desktop
                // stalls WebKit for several display intervals.
                try page.javascript("""
                    var t=0; function flick() { t++; scrollTo(0, Math.round(1900*(1-(1-t/50)**3)));
                    if(t<50) requestAnimationFrame(flick) }; requestAnimationFrame(flick)
                    """.replacingOccurrences(of: "\n", with: " "))
                try await wait("smooth scroll") { (try? page.javascript("scrollY")) == "1900" }
                try await Task.sleep(for: .milliseconds(350))
                print("Manual first pass", capture.preview.extent, capture.status.stringValue)
                XCTAssertEqual(capture.preview.extent, 2600 * scale)
                for _ in 0..<6 {
                    for y in [1874,1891,1900] {
                        try page.javascript("scrollTo(0,\(y))")
                        try await Task.sleep(for: .milliseconds(75))
                    }
                }
                for y in [860,330,1580,1900] {
                    try page.javascript("scrollTo(0,\(y))")
                    try await Task.sleep(for: .milliseconds(180))
                }
            }
            print("Mail preview",capture.preview.extent,capture.status.stringValue)
            XCTAssertNotEqual(capture.hint, .lost)
            XCTAssertFalse(capture.usingScreenshotFallback)
            capture.done()
            let result = try await task.value
            let image = try XCTUnwrap(result)
            XCTAssertEqual(capture.preview.extent, image.height)
            XCTAssertNil(capture.panel)
            XCTAssertNil(capture.previewPanel)
            XCTAssertNil(capture.dim)
            let url = URL(fileURLWithPath: auto ? "/tmp/winshot-gmail-scroll-auto.png" : "/tmp/winshot-gmail-scroll-proof.png")
            try Images.png(image).write(to: url, options: .atomic)
            let actual = try rows(image)
            let wrong = zip(reference,actual).filter(!=).count
            print("Mail capture",auto ? "auto" : "manual",image.width,image.height,"row differences",wrong)
            XCTAssertEqual([image.width,image.height],[1000 * scale,2600 * scale])
            XCTAssertEqual(wrong,0)
            if let first { XCTAssertTrue(first == actual) }
            first = actual
            for (section, start) in zip(sections, positions) {
                let sample = reference[start..<(start+60*scale)]
                XCTAssertTrue(sample.contains { $0 != 0 },section)
                let positions = actual.indices.filter { i in
                    actual[i] == sample.first && actual[i...].starts(with: sample)
                }
                print(section,positions)
                XCTAssertEqual(positions,[start],section)
            }
        }
    }

    func testOpaqueMailCornerDoesNotEraseEdgeContent() throws {
        // The observed pane had a long antialiased tail along the left edge.
        let curve = [21,19,17,15,14,12,11,10,9,8,7,7,6,5,5,4,4,3,3,2,2,2,1,1,1,1,1,1,1]
        for (shape, shouldFlatten) in [(curve, true), (Array((1...23).reversed()), false),
                                      ([Int](repeating: 18, count: 27), false)] {
            let width = 240, height = 180
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for (y, length) in shape.enumerated() {
                for x in 0..<length {
                    let offset = ((height - 1 - y) * width + x) * 4
                    for channel in 0..<3 { pixels[offset + channel] = 17 }
                }
            }
            let original = pixels
            pixels.withUnsafeMutableBytes {
                ScrollCorners.flatten($0.baseAddress!, width: width, height: height, stride: width * 4)
            }
            if shouldFlatten {
                XCTAssertTrue(pixels.allSatisfy { $0 == 255 })
                let queue = ScrollFrames(.zero)
                func send(_ raw: [UInt8]) {
                    raw.withUnsafeBytes {
                        queue.enqueueBGRA($0.baseAddress!, width: width, height: height, stride: width * 4)
                    }
                }
                send(original)
                let first = try XCTUnwrap(queue.read(latest: false))
                send(original)
                XCTAssertFalse(queue.hasPendingFrames)
                for x in [30, 120, 239] {
                    var changed = original
                    changed[((height - 1) * width + x) * 4] = 200
                    send(changed)
                    XCTAssertTrue(queue.hasPendingFrames)
                    XCTAssertFalse(ScrollFrameProbe.identical(first, try XCTUnwrap(queue.read(latest: false))))
                }
            } else { XCTAssertTrue(original == pixels) }
        }
    }

    @MainActor
    func testLiveRoundedWindowEdge() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["WINSHOT_TEST_LIVE_SCROLL"] == "1")
        try XCTSkipUnless(CGPreflightScreenCaptureAccess())
        // Exercise a foreign titled window, as in a real browser capture.
        let rect = CGRect(x: 150, y: 220, width: 620, height: 430)
        let desktop = try await foreignWindows([(rect, .white)], titled: true)
        let pointer = try XCTUnwrap(CGEvent(source: nil)).location
        defer { CGWarpMouseCursorPosition(pointer) }
        try await Task.sleep(for: .milliseconds(250))
        let windows = try await ScreenCapture.shareable().windows
        let window = try XCTUnwrap(windows.first { $0.windowID == desktop.ids[0] })
        let frame = window.frame
        let filter = SCContentFilter(desktopIndependentWindow: window)
        func inspect(_ image: CGImage, _ label: String) throws -> Int {
            let w = image.width, h = image.height
            let context = try XCTUnwrap(Images.context(w,h))
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            let data = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            var transparent = 0, dark = 0, cursor = 0
            for y in 100..<h {
                for x in 0..<64 {
                    let pixel = data + y * context.bytesPerRow + x * 4
                    if pixel[3] < 250 { transparent += 1 }
                    if pixel[1] < 100 {
                        dark += 1
                        if abs(y - h/2) < 80 { cursor += 1 }
                    }
                }
            }
            print(label,"nonopaque",transparent,"dark",dark,"pointer",cursor)
            XCTAssertEqual(cursor,0)
            return transparent + dark
        }
        for x in [frame.midX,frame.minX + 2] {
            CGWarpMouseCursorPosition(CGPoint(x: x, y: frame.midY))
            try await Task.sleep(for: .milliseconds(120))
            let raw = try await ScreenCapture.PreparedSnapshot(filter,colorSpace: CGColorSpace.sRGB).image()
            _ = try inspect(raw, "Original")
            let still = ScreenCapture.ScrollSnapshot(filter, window: frame, viewport: frame)
            let screenshot = try await still.image()
            XCTAssertEqual(try inspect(screenshot,"Screenshot"),0)
            let stream = ScrollStream(filter, window: frame, viewport: frame)
            let live = try await stream.image(latest: true)
            await stream.stop()
            XCTAssertFalse(stream.usingFallback)
            XCTAssertEqual(try inspect(live,"Stream"),0)
        }
    }
}
