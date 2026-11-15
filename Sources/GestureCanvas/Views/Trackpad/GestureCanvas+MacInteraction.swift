#if os(macOS)

import AppKit

extension GestureCanvas {
    /// Convert a delegate callback location to AppKit screen coordinates for a native menu.
    public func screenLocation(at location: CGPoint) -> CGPoint {
        guard let controller: GestureCanvasMacInteractionController = macInteractionController,
              let window: NSWindow = controller.contentView.window else {
            preconditionFailure("A native canvas menu requires an attached canvas view.")
        }
        let view: NSView = controller.contentView
        let point = CGPoint(x: location.x - zoomCoordinateOffset.x, y: location.y - zoomCoordinateOffset.y)
        let nativePoint = CGPoint(x: point.x, y: view.isFlipped ? point.y : view.bounds.height - point.y)
        return window.convertPoint(toScreen: view.convert(nativePoint, to: nil))
    }

    /// The source is scoped to a callback so a held finger never changes pointer behavior.
    func withDirectTouchInteraction<Result>(_ action: () -> Result) -> Result {
        let previous: Bool = isDirectTouchInteraction
        isDirectTouchInteraction = true
        defer { isDirectTouchInteraction = previous }
        return action()
    }
}

#endif
