#if os(macOS)

import AppKit
import CoreGraphicsExtensions

/// Owns native Mac click/drag recognition and the direct-touch camera lifecycle.
@MainActor
final class GestureCanvasMacInteractionController: NSObject {
    let canvas: GestureCanvas
    weak var host: GestureCanvasTrackpadNSView?
    let contentView: NSView
    let touchSession: GestureCanvasMacTouchSession

    let contacts = GestureCanvasMacContactGestureRecognizer()
    let tap = GestureCanvasMacClickGestureRecognizer()
    let doubleTap = GestureCanvasMacClickGestureRecognizer()
    let pointerPan = GestureCanvasMacPanGestureRecognizer()
    let touchPress = NSPressGestureRecognizer()
    let pointerPress = NSPressGestureRecognizer()
    let pinch = NSMagnificationGestureRecognizer()
    let trackpadPinch = NSMagnificationGestureRecognizer()
    let twoFingerPan = NSPanGestureRecognizer()
    let doubleTapDrag = GestureCanvasMacDoubleTapDragGestureRecognizer()

    var navigationTouchIDs: Set<GestureCanvasMacTouchID> = []
    var zoom: GestureCanvasMacZoomSession?
    var lastZoomLocation: CGPoint?
    var zoomSequence: UInt = 0
    var settlementTask: Task<Void, Never>?
    private var settlingZoomLocation: CGPoint?
    var isDoubleTapZoom: Bool = false
    var pointerDragID: GestureCanvasDragID?
    var pointerPanCoordinate: GestureCanvasCoordinate?
    var pointerIsSelecting: Bool = false
    var pointerLocation: CGPoint = .zero
    var isCancelling: Bool = false
    private var supportsDirectTouch: Bool = true

    init(canvas: GestureCanvas, host: GestureCanvasTrackpadNSView, contentView: NSView) {
        self.canvas = canvas
        self.host = host
        self.contentView = contentView
        touchSession = GestureCanvasMacTouchSession(canvas: canvas)
        super.init()
        touchSession.willBeginPan = { [weak host] in host?.prepareForDirectNavigation() }
        touchSession.backgroundPressChanged = { [weak host] pressed in
            host?.updateDirectBackgroundPress(pressed)
        }
        addRecognizers(to: host)
    }

    private func addRecognizers(to view: NSView) {
        tap.numberOfClicksRequired = 1
        doubleTap.numberOfClicksRequired = 2
        for click in [tap, doubleTap] {
            click.allowedTouchTypes = .direct
            click.buttonMask = 1
            click.target = self
            click.action = #selector(didTap(_:))
        }
        pointerPan.buttonMask = 1
        pointerPan.allowedTouchTypes = []
        pointerPan.target = self
        pointerPan.action = #selector(didPointerPan(_:))
        pointerPress.buttonMask = 1
        pointerPress.allowedTouchTypes = []
        pointerPress.target = self
        pointerPress.action = #selector(didPress(_:))
        touchPress.buttonMask = 0
        touchPress.allowedTouchTypes = .direct
        touchPress.target = self
        touchPress.action = #selector(didPress(_:))
        contacts.allowedTouchTypes = .direct
        contacts.coordinateView = contentView
        contacts.target = self
        contacts.action = #selector(didReceiveContacts(_:))
        doubleTapDrag.allowedTouchTypes = .direct
        doubleTapDrag.target = self
        doubleTapDrag.action = #selector(didDoubleTapDrag(_:))
        pinch.allowedTouchTypes = .direct
        pinch.delaysMagnificationEvents = false
        pinch.target = self
        pinch.action = #selector(didPinch(_:))
        trackpadPinch.allowedTouchTypes = []
        trackpadPinch.target = self
        trackpadPinch.action = #selector(didTrackpadPinch(_:))
        twoFingerPan.buttonMask = 0
        twoFingerPan.allowedTouchTypes = .direct
        if #available(anyAppleOS 27.0, *) {
            twoFingerPan.minimumNumberOfTouches = 2
            twoFingerPan.maximumNumberOfTouches = 2
        }
        twoFingerPan.target = self
        twoFingerPan.action = #selector(didTwoFingerPan(_:))
        for recognizer in recognizers {
            recognizer.delegate = self
            view.addGestureRecognizer(recognizer)
        }
    }

    var recognizers: [NSGestureRecognizer] {
        [contacts, tap, doubleTap, pointerPan, touchPress, pointerPress,
         pinch, trackpadPinch, twoFingerPan, doubleTapDrag]
    }

    func updateDirectTouchSupport(_ supported: Bool) {
        guard supportsDirectTouch != supported else { return }
        cancelAll()
        supportsDirectTouch = supported
        for click in [tap, doubleTap] { click.allowedTouchTypes = supported ? .direct : [] }
        for recognizer in [contacts, touchPress, pinch, twoFingerPan, doubleTapDrag] as [NSGestureRecognizer] {
            recognizer.isEnabled = supported
        }
    }

    func location(_ nativePoint: CGPoint) -> CGPoint {
        let point = CGPoint(x: nativePoint.x,
                            y: contentView.isFlipped ? nativePoint.y : contentView.bounds.height - nativePoint.y)
        return point + canvas.zoomCoordinateOffset
    }

    func location(inWindow point: CGPoint) -> CGPoint {
        location(contentView.convert(point, from: nil))
    }

    var touchCentroid: CGPoint? {
        let points: [CGPoint] = contacts.locations.compactMap { id, point in
            navigationTouchIDs.contains(id) ? location(point) : nil
        }
        guard points.count == 2 else { return nil }
        return (points[0] + points[1]) / 2
    }

    func cancelAll() {
        guard !isCancelling else { return }
        isCancelling = true
        defer { isCancelling = false }
        let zoomLocation: CGPoint? = lastZoomLocation ?? zoom?.location ?? settlingZoomLocation
        interruptSettlement()
        touchSession.cancelAll()
        finishPointer(cancelled: true)
        finishZoom(cancelled: true, settle: false)
        host?.cancelNativeNavigation()
        if let zoomLocation {
            // Removing the canvas for preview cancels its return animation. Finish
            // that return now so the stored camera cannot retain elastic overshoot.
            let zoomLimited: GestureCanvasCoordinate = canvas.hardLimitZoom(
                coordinate: canvas.coordinate.unlimited, at: zoomLocation
            )
            canvas.boundsController?.refreshBounds()
            let target: GestureCanvasCoordinate = canvas.boundsController?.limit(zoomLimited, withTension: false) ?? zoomLimited
            canvas.move(to: target)
        }
        navigationTouchIDs.removeAll()
        // Toggling discards contacts that AppKit still owns until physical release.
        for recognizer in recognizers {
            let wasEnabled: Bool = recognizer.isEnabled
            recognizer.isEnabled = false
            recognizer.isEnabled = wasEnabled
        }
    }

    func prepareForTrackpadNavigation() {
        interruptSettlement()
        touchSession.cancelPan()
        if zoom != nil { finishZoom(cancelled: true, settle: false) }
    }

    @objc private func didReceiveContacts(_ recognizer: GestureCanvasMacContactGestureRecognizer) {
        guard !isCancelling else { return }
        for update in recognizer.takeUpdates() {
            let point: CGPoint = location(update.location)
            switch update.phase {
            case .began:
                interruptSettlement()
                touchSession.began(id: update.id, at: point)
            case .moved:
                if !doubleTapDrag.isTrackingSecondTap {
                    touchSession.moved(id: update.id, to: point, timestamp: update.timestamp)
                    if touchSession.isDragging { suppressTouchActions() }
                }
            case .ended, .cancelled:
                touchSession.ended(id: update.id, at: point, cancelled: update.phase == .cancelled)
                navigationTouchIDs.remove(update.id)
            default:
                break
            }
        }
    }

    private func suppressTouchActions() {
        tap.suppressDirectTouch()
        doubleTap.suppressDirectTouch()
        touchPress.isEnabled = false
        touchPress.isEnabled = true
    }

    @objc private func didTap(_ recognizer: GestureCanvasMacClickGestureRecognizer) {
        guard recognizer.state == .ended, !isCancelling else { return }
        let point: CGPoint = location(recognizer.location(in: contentView))
        let action: () -> Void = { [self] in
            guard !canvas.interactionTap(at: point, count: recognizer.numberOfClicksRequired,
                                         keyboardFlags: recognizer.keyboardFlags) else { return }
            guard canvas.allowInteraction(at: point) else { return }
            if recognizer.numberOfClicksRequired == 2 {
                canvas.backgroundDoubleTap(at: point)
            } else {
                canvas.backgroundTap(at: point)
            }
        }
        if recognizer.isDirectTouch { canvas.withDirectTouchInteraction(action) } else { action() }
    }

    @objc private func didPress(_ recognizer: NSPressGestureRecognizer) {
        guard recognizer.state == .began, !isCancelling else { return }
        let point: CGPoint = location(recognizer.location(in: contentView))
        if recognizer === touchPress {
            touchSession.cancelForZoom()
            canvas.withDirectTouchInteraction {
                guard !canvas.interactionLongPress(at: point), canvas.allowInteraction(at: point) else { return }
                if let menu: NSMenu = canvas.delegate?.gestureCanvasContextMenu(canvas, at: point) {
                    menu.popUp(positioning: nil, at: recognizer.location(in: contentView), in: contentView)
                }
            }
        } else {
            _ = canvas.interactionLongPress(at: point)
        }
    }

    @objc private func didPointerPan(_ recognizer: GestureCanvasMacPanGestureRecognizer) {
        guard !isCancelling else { return }
        pointerLocation = location(recognizer.location(in: contentView))
        switch recognizer.state {
        case .began:
            interruptSettlement()
            let start: CGPoint = location(recognizer.startLocation(in: contentView))
            guard !canvas.isDragExcluded(at: start), !canvas.isZooming else { return }
            let id = GestureCanvasDragID()
            if canvas.beginInteractionDrag(id: id, at: start) {
                pointerDragID = id
            } else if !canvas.pansWithPrimaryDrag {
                pointerIsSelecting = true
                canvas.dragSelectionStarted(at: start)
            } else {
                pointerPanCoordinate = canvas.gestureStartCoordinate
                canvas.startPan(at: start)
            }
            updatePointer(recognizer)
        case .changed:
            updatePointer(recognizer)
        case .ended:
            finishPointer(cancelled: false)
        case .cancelled, .failed:
            finishPointer(cancelled: true)
        default:
            break
        }
    }

    private func updatePointer(_ recognizer: NSPanGestureRecognizer) {
        if let pointerDragID {
            canvas.updateInteractionDrag(id: pointerDragID, at: pointerLocation)
        } else if pointerIsSelecting {
            canvas.dragSelectionUpdated(at: pointerLocation)
        } else if let pointerPanCoordinate, !canvas.isZooming {
            var translation: CGPoint = recognizer.translation(in: contentView)
            if !contentView.isFlipped { translation.y = -translation.y }
            canvas.gestureUpdate(to: GestureCanvasCoordinate(offset: pointerPanCoordinate.offset + translation,
                                                             scale: pointerPanCoordinate.scale), at: pointerLocation)
            canvas.updatePan(at: pointerLocation)
        }
    }

    private func finishPointer(cancelled: Bool) {
        let dragID: GestureCanvasDragID? = pointerDragID
        pointerDragID = nil
        if let dragID {
            if cancelled { canvas.cancelInteractionDrag(id: dragID) }
            else { canvas.endInteractionDrag(id: dragID, at: pointerLocation) }
        }
        if pointerIsSelecting {
            pointerIsSelecting = false
            canvas.dragSelectionEnded(at: pointerLocation)
        }
        if pointerPanCoordinate != nil {
            pointerPanCoordinate = nil
            if cancelled { canvas.cancelPan() } else { canvas.endPan(at: pointerLocation) }
        }
    }

    @objc private func didTrackpadPinch(_ recognizer: NSMagnificationGestureRecognizer) {
        guard !isCancelling else { return }
        if recognizer.state == .began {
            touchSession.cancelForZoom()
            finishPointer(cancelled: true)
        }
        host?.handleTrackpadMagnification(recognizer)
    }

    @objc private func didPinch(_ recognizer: NSMagnificationGestureRecognizer) {
        guard !isCancelling else { return }
        switch recognizer.state {
        case .began:
            guard let centroid: CGPoint = touchCentroid else { return }
            if zoom == nil { beginZoom(at: centroid) }
            // A two-finger pan may have started first. Rebase at the pinch boundary.
            zoom = GestureCanvasMacZoomSession(coordinate: canvas.gestureStartCoordinate,
                                               location: centroid, magnification: recognizer.magnification)
        case .changed:
            updatePinch()
        case .ended, .cancelled:
            finishZoom(cancelled: recognizer.state == .cancelled)
        default:
            break
        }
    }

    @objc private func didTwoFingerPan(_ recognizer: NSPanGestureRecognizer) {
        guard !isCancelling else { return }
        switch recognizer.state {
        case .began:
            if zoom == nil, let centroid: CGPoint = touchCentroid { beginZoom(at: centroid) }
            updatePinch()
        case .changed:
            updatePinch()
        case .ended, .cancelled:
            if pinch.state != .began && pinch.state != .changed {
                finishZoom(cancelled: recognizer.state == .cancelled)
            }
        default:
            break
        }
    }

    private func beginZoom(at point: CGPoint, doubleTap: Bool = false) {
        interruptSettlement()
        host?.prepareForDirectNavigation()
        touchSession.cancelForZoom()
        finishPointer(cancelled: true)
        suppressTouchActions()
        zoomSequence &+= 1
        isDoubleTapZoom = doubleTap
        zoom = GestureCanvasMacZoomSession(coordinate: canvas.gestureStartCoordinate, location: point)
        lastZoomLocation = point
        if canvas.isPanning { canvas.cancelPan() }
        canvas.startZoom(at: point)
        canvas.gestureStart()
    }

    private func updatePinch() {
        guard !isDoubleTapZoom, let zoom, let centroid: CGPoint = touchCentroid else { return }
        let magnification: CGFloat = pinch.state == .began || pinch.state == .changed ? pinch.magnification : zoom.magnification
        let coordinate: GestureCanvasCoordinate = zoom.updated(
            magnification: magnification, at: centroid,
            minimumScale: canvas.minimumScale, maximumScale: canvas.maximumScale
        )
        canvas.gestureUpdate(to: coordinate, at: centroid)
        canvas.updateZoom(at: centroid)
        lastZoomLocation = centroid
    }

    @objc private func didDoubleTapDrag(_ recognizer: GestureCanvasMacDoubleTapDragGestureRecognizer) {
        guard !isCancelling else { return }
        switch recognizer.state {
        case .began:
            beginZoom(at: location(recognizer.location(in: contentView)), doubleTap: true)
        case .changed:
            guard isDoubleTapZoom, let zoom else { return }
            let dy: CGFloat = contentView.isFlipped ? recognizer.translation.y : -recognizer.translation.y
            let magnification: CGFloat = exp(-dy * 0.005) - 1
            let coordinate: GestureCanvasCoordinate = zoom.updated(
                magnification: magnification, at: zoom.location,
                minimumScale: canvas.minimumScale, maximumScale: canvas.maximumScale
            )
            canvas.gestureUpdate(to: coordinate, at: zoom.location)
            canvas.updateZoom(at: zoom.location)
        case .ended, .cancelled:
            if isDoubleTapZoom { finishZoom(cancelled: recognizer.state == .cancelled) }
        default:
            break
        }
    }

    func finishZoom(cancelled: Bool, settle: Bool = true) {
        guard let zoom else { return }
        let point: CGPoint = lastZoomLocation ?? zoom.location
        self.zoom = nil
        lastZoomLocation = nil
        isDoubleTapZoom = false
        finishZoom(at: point, cancelled: cancelled, settle: settle)
    }

    /// Touch, trackpad and wheel zoom share the same canvas and preview lifecycle.
    func finishZoom(at point: CGPoint, cancelled: Bool, settle: Bool) {
        zoomSequence &+= 1
        let sequence: UInt = zoomSequence
        // Releasing may present a preview and synchronously remove this host.
        // Publish ownership before calling the delegate so cancellation can end it.
        settlingZoomLocation = settle ? point : nil
        if cancelled { canvas.cancelZoom() } else { canvas.willEndZoom(at: point) }
        guard settle, zoomSequence == sequence else { return }
        let gestureSequence: UInt = canvas.gestureSequence
        // Finish the canvas lifecycle even if preview replaces the recognizer host.
        // The completed task releases the controller after clearing this property.
        settlementTask = Task(name: "GestureCanvasMacInteractionController: Settle Zoom") { [self, canvas] in
            let completed: Bool = await canvas.gestureEnded(at: point, sequence: gestureSequence)
            guard zoomSequence == sequence else { return }
            settlingZoomLocation = nil
            settlementTask = nil
            if !cancelled {
                if completed && canvas.gestureSequence == gestureSequence { canvas.didEndZoom(at: point) }
                else { canvas.cancelZoom() }
            }
        }
    }

    private func interruptSettlement() {
        guard settlingZoomLocation != nil else { return }
        settlingZoomLocation = nil
        zoomSequence &+= 1
        settlementTask?.cancel()
        settlementTask = nil
        if canvas.isZooming { canvas.cancelZoom() }
        canvas.gestureStart()
    }
}

#endif
