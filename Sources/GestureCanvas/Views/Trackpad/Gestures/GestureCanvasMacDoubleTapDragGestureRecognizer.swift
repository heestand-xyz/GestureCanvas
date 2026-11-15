#if os(macOS)

import AppKit

/// The touch-only double-tap-and-drag zoom gesture used by the iOS canvas.
final class GestureCanvasMacDoubleTapDragGestureRecognizer: NSGestureRecognizer {
    private static let maximumTapDuration: TimeInterval = 0.35
    private static let maximumTapMovement: CGFloat = 12
    private static let dragThreshold: CGFloat = 6

    private var accepted: Set<GestureCanvasMacTouchID> = []
    private var activeTouch: GestureCanvasMacTouchID?
    private var tapCount: Int = 0
    private var firstTapLocation: CGPoint = .zero
    private var firstTapTime: TimeInterval = 0
    private var secondTapLocation: CGPoint = .zero
    private var lastLocation: CGPoint = .zero
    private var failure: DispatchWorkItem?
    private(set) var translation: CGPoint = .zero
    var isTrackingSecondTap: Bool { tapCount == 2 }

    func accept(_ touch: NSTouch) {
        accepted.insert(GestureCanvasMacTouchID(identity: touch.identity))
    }

    override func touchesBegan(with event: NSEvent) {
        let touches: [NSTouch] = event.touches(matching: .began, in: view).filter {
            $0.type == .direct && accepted.contains(GestureCanvasMacTouchID(identity: $0.identity))
        }
        guard touches.count == 1, activeTouch == nil, let touch: NSTouch = touches.first else {
            state = .failed
            return
        }
        failure?.cancel()
        let location: CGPoint = touch.location(in: nil)
        activeTouch = GestureCanvasMacTouchID(identity: touch.identity)
        lastLocation = location
        if tapCount == 0 {
            tapCount = 1
            firstTapTime = event.timestamp
            firstTapLocation = location
            scheduleFailure()
        } else {
            let distance: CGFloat = hypot(location.x - firstTapLocation.x, location.y - firstTapLocation.y)
            guard event.timestamp - firstTapTime <= Self.maximumTapDuration * 2,
                  distance <= Self.maximumTapMovement else {
                state = .failed
                return
            }
            tapCount = 2
            secondTapLocation = location
        }
    }

    override func touchesMoved(with event: NSEvent) {
        guard let touch: NSTouch = trackedTouch(in: event, phase: .moved) else { return }
        let location: CGPoint = touch.location(in: nil)
        lastLocation = location
        if tapCount == 1 {
            if hypot(location.x - firstTapLocation.x, location.y - firstTapLocation.y) > Self.maximumTapMovement {
                state = .failed
            }
        } else {
            guard let view else { preconditionFailure("The drag recognizer requires its host view.") }
            let start: CGPoint = view.convert(secondTapLocation, from: nil)
            let point: CGPoint = touch.location(in: view)
            let delta = CGPoint(x: point.x - start.x, y: point.y - start.y)
            guard state != .possible || hypot(delta.x, delta.y) >= Self.dragThreshold else { return }
            translation = delta
            state = state == .possible ? .began : .changed
        }
    }

    override func touchesEnded(with event: NSEvent) {
        guard trackedTouch(in: event, phase: .ended) != nil else { return }
        activeTouch = nil
        if tapCount == 1 {
            scheduleFailure()
        } else {
            state = state == .began || state == .changed ? .ended : .failed
        }
    }

    override func touchesCancelled(with event: NSEvent) {
        state = state == .possible ? .failed : .cancelled
    }

    override func location(in view: NSView?) -> NSPoint {
        guard let view else { return lastLocation }
        return view.convert(lastLocation, from: nil)
    }

    override func reset() {
        super.reset()
        failure?.cancel()
        failure = nil
        accepted.removeAll()
        activeTouch = nil
        tapCount = 0
        firstTapTime = 0
        firstTapLocation = .zero
        secondTapLocation = .zero
        lastLocation = .zero
        translation = .zero
    }

    private func trackedTouch(in event: NSEvent, phase: NSTouch.Phase) -> NSTouch? {
        event.touches(matching: phase, in: view).first {
            GestureCanvasMacTouchID(identity: $0.identity) == activeTouch
        }
    }

    private func scheduleFailure() {
        failure?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, state == .possible else { return }
            state = .failed
        }
        failure = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.maximumTapDuration, execute: work)
    }
}

#endif
