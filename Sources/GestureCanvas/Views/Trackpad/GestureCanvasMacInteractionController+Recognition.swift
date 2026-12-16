#if os(macOS)

import AppKit

/// A scroll view that keeps scrolling locally but lets its canvas handle trackpad pinches.
public protocol GestureCanvasMagnificationPassthrough where Self: NSScrollView {}

extension GestureCanvasMacInteractionController: NSGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        // Direct-touch streams are filtered per contact below. Querying contacts
        // on a mouse event raises an AppKit assertion and aborts recognition.
        if event.type == .directTouch {
            return gestureRecognizer !== pointerPan && gestureRecognizer !== pointerPress
                && gestureRecognizer !== trackpadPinch
        }
        guard gestureRecognizer === tap || gestureRecognizer === doubleTap
                || gestureRecognizer === pointerPan || gestureRecognizer === pointerPress
                || gestureRecognizer === trackpadPinch else { return false }
        let isTrackpadPinch: Bool = gestureRecognizer === trackpadPinch
        guard event.window === host?.window,
              acceptsInput(at: event.locationInWindow, isTrackpadPinch: isTrackpadPinch) else { return false }
        if isTrackpadPinch { return canvas.trackpadEnabled }
        return !canvas.isDragExcluded(at: location(inWindow: event.locationInWindow))
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldReceive touch: NSTouch) -> Bool {
        guard touch.type == .direct, gestureRecognizer !== pointerPan,
              gestureRecognizer !== pointerPress, gestureRecognizer !== trackpadPinch else { return false }
        let point: CGPoint = contentView.convert(touch.location(in: contentView), to: nil)
        guard acceptsInput(at: point), !canvas.isDragExcluded(at: location(inWindow: point)) else { return false }
        if gestureRecognizer === pinch || gestureRecognizer === twoFingerPan {
            let id = GestureCanvasMacTouchID(identity: touch.identity)
            guard navigationTouchIDs.contains(id) || navigationTouchIDs.count < 2 else { return false }
            guard touchSession.allowsPinch(id: id, at: location(inWindow: point),
                                           timestamp: ProcessInfo.processInfo.systemUptime) else { return false }
            navigationTouchIDs.insert(id)
        } else if gestureRecognizer === contacts {
            contacts.accept(touch)
        } else if gestureRecognizer === doubleTapDrag {
            doubleTapDrag.accept(touch)
        }
        return true
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: NSGestureRecognizer) -> Bool {
        if gestureRecognizer === pinch || gestureRecognizer === twoFingerPan {
            return touchCentroid != nil && !isDoubleTapZoom
        }
        if gestureRecognizer === touchPress {
            return !touchSession.isDragging && zoom == nil
        }
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        if gestureRecognizer === contacts || otherGestureRecognizer === contacts { return true }
        if (gestureRecognizer === trackpadPinch || gestureRecognizer === pinch), otherGestureRecognizer === pointerPan {
            return true
        }
        if gestureRecognizer === pointerPan, (otherGestureRecognizer === trackpadPinch || otherGestureRecognizer === pinch) {
            return true
        }
        return (gestureRecognizer === pinch && otherGestureRecognizer === twoFingerPan)
            || (gestureRecognizer === twoFingerPan && otherGestureRecognizer === pinch)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                           shouldRequireFailureOf otherGestureRecognizer: NSGestureRecognizer) -> Bool {
        if gestureRecognizer === tap, otherGestureRecognizer === doubleTap { return true }
        if gestureRecognizer === tap || gestureRecognizer === doubleTap || gestureRecognizer === touchPress {
            return otherGestureRecognizer === doubleTapDrag || otherGestureRecognizer === pinch
                || otherGestureRecognizer === twoFingerPan || otherGestureRecognizer === pointerPan
        }
        return false
    }

    /// Native controls and explicit SwiftUI exclusion regions keep their own interaction.
    private func acceptsInput(at windowPoint: CGPoint, isTrackpadPinch: Bool = false) -> Bool {
        guard let window: NSWindow = host?.window, let root: NSView = window.contentView else { return false }
        let point: CGPoint = contentView.convert(windowPoint, from: nil)
        guard contentView.bounds.contains(point) else { return false }
        let hitPoint: CGPoint = root.superview?.convert(windowPoint, from: nil) ?? windowPoint
        guard let hit: NSView = root.hitTest(hitPoint),
              hit === contentView || hit.isDescendant(of: contentView) || hit === host else { return false }
        var ancestor: NSView? = hit
        while let view: NSView = ancestor, view !== contentView, view !== host {
            if view is NSControl || view is NSTextView { return false }
            if let scrollView = view as? NSScrollView {
                guard isTrackpadPinch, scrollView is GestureCanvasMagnificationPassthrough,
                      !scrollView.allowsMagnification else { return false }
            }
            ancestor = view.superview
        }
        return true
    }
}

#endif
