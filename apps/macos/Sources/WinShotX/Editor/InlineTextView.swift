import AppKit

/// Multi-line text entry on the canvas. Return adds a line, Command-Return or a click
/// outside keeps the text, and Escape throws the edit away.
final class InlineTextView: NSTextView {
    var finish: ((Bool) -> Void)?
    /// Focus moved elsewhere, such as a click on the canvas.
    var resigned: (() -> Void)?

    static func make(_ text: String, frame: CGRect, font: NSFont) -> InlineTextView {
        let view = InlineTextView(frame: frame)
        view.string = text
        view.font = font
        view.textColor = ShippedChrome.ink
        view.insertionPointColor = ShippedChrome.ink
        view.backgroundColor = ShippedChrome.field
        view.drawsBackground = true
        view.isRichText = false
        view.allowsUndo = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.minSize = frame.size
        view.maxSize = CGSize(width: frame.width, height: 10_000)
        view.textContainerInset = CGSize(width: 4, height: 4)
        view.textContainer?.widthTracksTextView = true
        view.wantsLayer = true
        view.layer?.borderColor = ShippedChrome.accent.cgColor
        view.layer?.borderWidth = 1
        view.layer?.cornerRadius = 4
        return view
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self, event.modifierFlags.contains(.command) else {
            return super.performKeyEquivalent(with: event)
        }
        // WinShot has no Edit menu, so the standard editing keys are handled here.
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "\r": finish?(true)
        case "c": copy(nil)
        case "x": cut(nil)
        case "v": paste(nil)
        case "a": selectAll(nil)
        case "z":
            if event.modifierFlags.contains(.shift) { undoManager?.redo() } else { undoManager?.undo() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish?(false) }
        else if event.keyCode == 36 && event.modifierFlags.contains(.command) { finish?(true) }
        else { super.keyDown(with: event) }
    }

    override func cancelOperation(_ sender: Any?) { finish?(false) }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        if left { resigned?() }
        return left
    }
}
