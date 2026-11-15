#if os(macOS)

import AppKit

/// Retains mouse-down location instead of beginning hit testing after the drag threshold.
final class GestureCanvasMacPanGestureRecognizer: NSPanGestureRecognizer {
    private var startLocation: CGPoint = .zero

    override func mouseDown(with event: NSEvent) {
        startLocation = event.locationInWindow
        super.mouseDown(with: event)
    }

    func startLocation(in view: NSView) -> CGPoint {
        view.convert(startLocation, from: nil)
    }

    override func reset() {
        super.reset()
        startLocation = .zero
    }
}

#endif
