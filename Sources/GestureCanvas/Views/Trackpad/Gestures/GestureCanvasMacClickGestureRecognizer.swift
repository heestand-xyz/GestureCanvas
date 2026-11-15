#if os(macOS)

import AppKit

final class GestureCanvasMacClickGestureRecognizer: NSClickGestureRecognizer {
    private var captured: Bool = false
    private(set) var keyboardFlags: Set<GestureCanvasKeyboardFlag> = []
    private(set) var isDirectTouch: Bool = false

    func suppressDirectTouch() {
        if isDirectTouch, state == .possible { state = .failed }
    }

    override func mouseDown(with event: NSEvent) {
        capture(event.modifierFlags, direct: false)
        super.mouseDown(with: event)
    }

    override func touchesBegan(with event: NSEvent) {
        capture(event.modifierFlags, direct: true)
        super.touchesBegan(with: event)
    }

    override func reset() {
        super.reset()
        captured = false
        keyboardFlags = []
        isDirectTouch = false
    }

    private func capture(_ flags: NSEvent.ModifierFlags, direct: Bool) {
        guard !captured else { return }
        captured = true
        isDirectTouch = direct
        if flags.contains(.command) { keyboardFlags.insert(.command) }
        if flags.contains(.control) { keyboardFlags.insert(.control) }
        if flags.contains(.shift) { keyboardFlags.insert(.shift) }
        if flags.contains(.option) { keyboardFlags.insert(.option) }
    }
}

#endif
