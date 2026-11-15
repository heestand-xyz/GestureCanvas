#if os(macOS)

import AppKit

/// Records contacts for the action method without competing with taps, presses or pinch.
final class GestureCanvasMacContactGestureRecognizer: NSGestureRecognizer {
    struct Update {
        let id: GestureCanvasMacTouchID
        let phase: NSTouch.Phase
        let location: CGPoint
        let timestamp: TimeInterval
    }

    private var accepted: Set<GestureCanvasMacTouchID> = []
    private var updates: [Update] = []
    private(set) var locations: [GestureCanvasMacTouchID: CGPoint] = [:]
    private var lastLocation: CGPoint = .zero
    weak var coordinateView: NSView?

    func accept(_ touch: NSTouch) {
        accepted.insert(GestureCanvasMacTouchID(identity: touch.identity))
    }

    func takeUpdates() -> [Update] {
        let result: [Update] = updates
        updates.removeAll(keepingCapacity: true)
        return result
    }

    override func canPrevent(_ preventedGestureRecognizer: NSGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: NSGestureRecognizer) -> Bool { false }

    override func touchesBegan(with event: NSEvent) {
        record(event, phase: .began)
    }

    override func touchesMoved(with event: NSEvent) {
        record(event, phase: .moved)
    }

    override func touchesEnded(with event: NSEvent) {
        record(event, phase: .ended)
    }

    override func touchesCancelled(with event: NSEvent) {
        record(event, phase: .cancelled)
    }

    override func location(in view: NSView?) -> NSPoint {
        guard let coordinateView else {
            preconditionFailure("The contact recognizer requires its hosted coordinate view.")
        }
        return coordinateView.convert(lastLocation, to: view)
    }

    override func reset() {
        super.reset()
        accepted.removeAll()
        locations.removeAll()
        updates.removeAll()
        lastLocation = .zero
    }

    private func record(_ event: NSEvent, phase: NSTouch.Phase) {
        guard let coordinateView else {
            preconditionFailure("The contact recognizer requires its hosted coordinate view.")
        }
        let touches: Set<NSTouch> = event.touches(matching: phase, in: view)
        var recorded: Bool = false
        for touch in touches where touch.type == .direct {
            let id = GestureCanvasMacTouchID(identity: touch.identity)
            guard accepted.contains(id) else { continue }
            let location: CGPoint = touch.location(in: coordinateView)
            lastLocation = location
            updates.append(Update(id: id, phase: phase, location: location, timestamp: event.timestamp))
            if phase == .ended || phase == .cancelled {
                locations.removeValue(forKey: id)
                accepted.remove(id)
            } else {
                locations[id] = location
            }
            recorded = true
        }
        guard recorded else { return }
        if locations.isEmpty {
            state = phase == .cancelled ? .cancelled : .ended
        } else {
            state = state == .possible ? .began : .changed
        }
    }
}

#endif
