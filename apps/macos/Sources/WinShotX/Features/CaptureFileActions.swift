import AppKit
import UniformTypeIdentifiers
import WinShotCoreBridge

@MainActor
enum CaptureFileActions {
    static func requireFile(_ url: URL) throws -> URL {
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), !directory.boolValue else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: url])
        }
        return url
    }

    @discardableResult
    static func saveAs(_ image: CGImage, folder: URL?, named: String,
                       choose: @MainActor (NSSavePanel) -> URL? = { $0.runModal() == .OK ? $0.url : nil }) throws -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png, .webP]
        panel.directoryURL = folder
        panel.nameFieldStringValue = named
        guard let url = choose(panel) else { return nil }
        try Renderer.exportImage(Project(source: image), to: url)
        return url
    }

    static func transformed(_ source: CGImage, by transform: CanvasTransform) throws -> CGImage {
        var project = Project(source: source)
        try project.transform(transform)
        return project.source
    }

    static func resize(_ source: CGImage, apply: (CGImage) -> Void) {
        let alert = NSAlert()
        alert.messageText = "Resize Capture"
        let width = NSTextField(string: String(source.width))
        let height = NSTextField(string: String(source.height))
        let fit = NSButton(checkboxWithTitle: "Keep aspect ratio", target: nil, action: nil)
        fit.state = .on
        let inputs = NSGridView(views: [
            [NSTextField(labelWithString: "Width (px)"), width],
            [NSTextField(labelWithString: "Height (px)"), height],
            [fit, NSView()]
        ])
        inputs.frame = CGRect(x: 0, y: 0, width: 240, height: 86)
        alert.accessoryView = inputs
        alert.addButton(withTitle: "Resize")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do { try apply(resized(source, width: width.integerValue, height: height.integerValue, keepRatio: fit.state == .on)) }
        catch { NSApp.presentError(error) }
    }

    static func resized(_ source: CGImage, width: Int, height: Int, keepRatio: Bool) throws -> CGImage {
        guard width > 0, keepRatio || height > 0 else { throw WinShotError.message("Enter a positive size.") }
        let width = CGFloat(width)
        let height = keepRatio ? (width * CGFloat(source.height) / CGFloat(source.width)).rounded() : CGFloat(height)
        return try transformed(source, by: .resize(CGSize(width: width, height: max(keepRatio ? 1 : 0, height))))
    }

    static func printOperation(_ image: CGImage, info: NSPrintInfo) -> NSPrintOperation {
        let area = info.imageablePageBounds.size
        let scale = min(area.width / CGFloat(image.width), area.height / CGFloat(image.height))
        let view = NSImageView(frame: CGRect(x: 0, y: 0, width: floor(CGFloat(image.width) * scale),
                                             height: floor(CGFloat(image.height) * scale)))
        view.image = Images.appKit(image)
        view.imageScaling = .scaleProportionallyUpOrDown
        return NSPrintOperation(view: view, printInfo: info)
    }

    static func printImage(_ image: CGImage) {
        NSApp.activate()
        printOperation(image, info: .shared).run()
    }

    static func chooseApplication(for url: URL) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "Open"
        panel.message = "Choose an application to open \(url.lastPathComponent)."
        NSApp.activate()
        guard panel.runModal() == .OK, let application = panel.url else { return }
        open(url, with: application)
    }

    static func openInDefaultApplication(_ url: URL) {
        if !NSWorkspace.shared.open(url) {
            NSApp.presentError(WinShotError.message("Could not open \(url.lastPathComponent) in its default application."))
        }
    }

    static func open(_ url: URL, with application: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: application, configuration: .init()) { _, error in
            if let error { Task { @MainActor in NSApp.presentError(error) } }
        }
    }

    @MainActor struct OpenActions {
        var openDefault: (URL) -> Void = CaptureFileActions.openInDefaultApplication
        var applications: (URL) -> [URL] = { NSWorkspace.shared.urlsForApplications(toOpen: $0) }
        var openWith: (URL, URL) -> Void = CaptureFileActions.open
        var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
        var report: (Error) -> Void = { NSApp.presentError($0) }
    }

    static func addOpenActions(for url: URL, to menu: NSMenu, using provided: OpenActions? = nil) {
        let actions = provided ?? OpenActions()
        func available(_ action: @escaping () -> Void) -> () -> Void {
            {
                do {
                    _ = try requireFile(url)
                    action()
                } catch { actions.report(error) }
            }
        }
        menu.addItem(PropertyMenuItem(title: "Open", run: available {
            actions.openDefault(url)
        }))
        let apps = NSMenu()
        for app in actions.applications(url) {
            apps.addItem(PropertyMenuItem(title: FileManager.default.displayName(atPath: app.path), run: available {
                actions.openWith(url, app)
            }))
        }
        if !apps.items.isEmpty {
            let item = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
            item.submenu = apps
            menu.addItem(item)
        }
        menu.addItem(PropertyMenuItem(title: "Reveal in Finder", run: available {
            actions.reveal(url)
        }))
    }
}
