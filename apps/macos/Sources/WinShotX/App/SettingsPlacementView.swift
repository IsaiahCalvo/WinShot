import AppKit

@MainActor
final class SettingsPlacementView: NSView {
    private let screen = ShippedChrome.surface(ShippedChrome.color(0xFF191D29), radius: 10)
    private var buttons: [ScreenCorner: ChromeButton] = [:]
    private let detail = ShippedChrome.label("", size: 12, color: ShippedChrome.muted)
    private var corner: ScreenCorner
    private let label: String

    init(label: String, corner: ScreenCorner, camera: Bool = false, changed: @escaping (ScreenCorner) -> Void) {
        self.corner = corner
        self.label = label
        super.init(frame: .zero)
        addSubview(screen)
        let icon = NSImageView(image: NSImage(systemSymbolName: camera ? "video" : "macwindow",
                                              accessibilityDescription: nil) ?? NSImage())
        icon.contentTintColor = ShippedChrome.muted
        icon.frame = CGRect(x: 93, y: 41, width: 34, height: 28)
        screen.addSubview(icon)
        for choice in ScreenCorner.allCases {
            let button = ChromeButton(choice.title, width: 57, height: 25) { [weak self] in
                self?.corner = choice
                self?.refresh()
                changed(choice)
            }
            button.title = (choice.isTop ? "↑" : "↓") + " " + (choice.isLeft ? "←" : "→")
            button.setAccessibilityLabel("\(label): \(choice.title)")
            button.toolTip = choice.title
            button.face = ShippedChrome.raised
            button.selectedFace = ShippedChrome.primary
            button.selectedEdge = .clear
            button.frame.origin = choice.origin(in: CGRect(x: 0, y: 0, width: 220, height: 108),
                                                size: button.frame.size, inset: 8)
            screen.addSubview(button)
            buttons[choice] = button
        }
        detail.maximumNumberOfLines = 2
        detail.lineBreakMode = .byTruncatingTail
        detail.frame = CGRect(x: 234, y: 34, width: 195, height: 38)
        addSubview(detail)
        screen.frame = CGRect(x: 0, y: 0, width: 220, height: 108)
        refresh()
    }

    required init?(coder: NSCoder) { nil }
    override var intrinsicContentSize: NSSize { CGSize(width: 430, height: 108) }

    private func refresh() {
        for (choice, button) in buttons {
            button.selected = corner == choice
            button.setAccessibilityValue(corner == choice ? "Selected" : "Not selected")
        }
        detail.stringValue = "\(label)\n\(corner.title)"
    }
}
