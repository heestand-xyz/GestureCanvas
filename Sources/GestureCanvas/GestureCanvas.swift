import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Observation
import Combine
import CoreGraphics
import CoreGraphicsExtensions
import DisplayLink

@MainActor
public protocol GestureCanvasDelegate: AnyObject {

    func gestureCanvasChanged(_ canvas: GestureCanvas, coordinate: GestureCanvasDynamicCoordinate)
    
    func gestureCanvasSafeAreaOffset(_ canvas: GestureCanvas) -> CGPoint
    
    func gestureCanvasAllowInteraction(_ canvas: GestureCanvas, at location: CGPoint) -> Bool
    
    func gestureCanvasBackgroundTap(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasBackgroundDoubleTap(_ canvas: GestureCanvas, at location: CGPoint)
    
    func gestureCanvasDragSelectionStarted(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDragSelectionUpdated(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDragSelectionEnded(_ canvas: GestureCanvas, at location: CGPoint)

#if os(macOS)
    func gestureCanvasTrackpadLightMultiTap(_ canvas: GestureCanvas, tapCount: Int, at location: CGPoint)
    
    func gestureCanvasScrollStarted(_ canvas: GestureCanvas)
    func gestureCanvasScrollEnded(_ canvas: GestureCanvas)

    @MainActor
    func gestureCanvasContextMenu(_ canvas: GestureCanvas, at location: CGPoint) -> NSMenu?
#else
    func gestureCanvasContext(_ canvas: GestureCanvas, at location: CGPoint) -> Bool
    func gestureCanvasEditMenuInteractionDelegate(_ canvas: GestureCanvas) -> UIEditMenuInteractionDelegate?

    func gestureCanvasAllowPinch(_ canvas: GestureCanvas) -> Bool

    /// Native scrolling requires non-nil gestureCanvasBounds.
    func gestureCanvasUsesNativeScrolling(_ canvas: GestureCanvas) -> Bool
#endif

    /// Visible content bounds in canvas coordinates, padded by half the viewport.
    /// Nil leaves camera position unrestricted on every platform.
    func gestureCanvasBounds(_ canvas: GestureCanvas) -> CGRect?

    /// Await any asynchronous drop commit before the camera returns to scroll bounds.
    func gestureCanvasWillSettleBounds(_ canvas: GestureCanvas) async
    
    func gestureCanvasDidStartPan(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidUpdatePan(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidEndPan(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidCancelPan(_ canvas: GestureCanvas)
    
    func gestureCanvasDidStartZoom(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidUpdateZoom(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasWillEndZoom(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidEndZoom(_ canvas: GestureCanvas, at location: CGPoint)
    func gestureCanvasDidCancelZoom(_ canvas: GestureCanvas)
}

@MainActor
@Observable
public final class GestureCanvas: Sendable {
    
    public let id: UUID
    
    @ObservationIgnored
    public weak var delegate: GestureCanvasDelegate?

#if os(iOS)
    @ObservationIgnored
    weak var keyboardResponder: UIResponder?
#endif

    @ObservationIgnored
    public weak var interactionDelegate: GestureCanvasInteractionDelegate? {
        willSet {
            if interactionDelegate !== newValue {
                cancelInteraction()
            }
        }
        didSet {
            routesInteractions = interactionDelegate != nil
            tracksBackgroundPresses = interactionDelegate?.gestureCanvasTracksBackgroundPresses(self) == true
        }
    }

    var routesInteractions: Bool = false

    var tracksBackgroundPresses = false
    @ObservationIgnored
    weak var backgroundPressObserver: (any GestureCanvasBackgroundPressObserver)?
    /// True while any contact that began on the background remains held.
    /// Requires the interaction delegate to opt in to background press tracking.
    public private(set) var isPressingBackground = false

    /// Initial canvas-space positions of held content contacts, before drag recognition.
    /// Uses the same opt-in tracking as background presses.
    public internal(set) var contentPressLocations: [GestureCanvasDragID: CGPoint] = [:]

    func beginContentPress(at location: CGPoint) -> GestureCanvasDragID? {
        guard tracksBackgroundPresses, !isZooming, !isDragExcluded(at: location),
              interactionHasContent(at: location), allowInteraction(at: location) else { return nil }
        let id = GestureCanvasDragID()
        contentPressLocations[id] = coordinate.limited.position(at: location)
        interactionDelegate?.gestureCanvas(self, contentPress: id, phase: .began(location))
        return id
    }

    func moveContentPress(_ id: GestureCanvasDragID?, to location: CGPoint) {
        guard let id, contentPressLocations[id] != nil else { return }
        interactionDelegate?.gestureCanvas(self, contentPress: id, phase: .moved(location))
    }

    func endContentPress(_ id: GestureCanvasDragID?, cancelled: Bool = true) {
        guard let id, contentPressLocations.removeValue(forKey: id) != nil else { return }
        interactionDelegate?.gestureCanvas(self, contentPress: id, phase: cancelled ? .cancelled : .ended)
    }

    func updateBackgroundPress(_ isPressed: Bool) {
        let isPressed = tracksBackgroundPresses && isPressed
        guard isPressingBackground != isPressed else { return }
        isPressingBackground = isPressed
        interactionDelegate?.gestureCanvasBackgroundPressChanged(self, isPressed: isPressed)
    }

    func allowsBackgroundPress(at location: CGPoint) -> Bool {
        tracksBackgroundPresses && !isDragExcluded(at: location)
            && !interactionHasContent(at: location) && allowInteraction(at: location)
    }

    @ObservationIgnored
    var dragExclusionPaths: [UUID: Path] = [:]

    @ObservationIgnored
    weak var interactionDragDelegate: GestureCanvasInteractionDelegate?
    @ObservationIgnored
    var interactionDragLocations: [GestureCanvasDragID: CGPoint] = [:]
    var isInteractionDragging: Bool { !interactionDragLocations.isEmpty }
    @ObservationIgnored
    var isUpdatingInteractionDrags: Bool = false
    @ObservationIgnored
    var isCancellingInteraction: Bool = false

    /// The multi drag recognizer owns every direct touch while this is true.
    @ObservationIgnored
    var ownsDirectTouches: Bool = false

#if os(macOS)
    /// Enable native Mac gesture recognition on macOS 27 and later.
    public var nativeMacGesturesEnabled: Bool = true

    /// Set by the host while native recognition is installed.
    var usesNativeMacGestures: Bool = false

    /// True only while dispatching a direct-touch callback, including its hit tests.
    @ObservationIgnored
    public internal(set) var isDirectTouchInteraction: Bool = false

    @ObservationIgnored
    var directTouchDragIDs: Set<GestureCanvasDragID> = []

    @ObservationIgnored
    weak var macInteractionController: GestureCanvasMacInteractionController?

    /// Captured by the native mouse-down monitor without invalidating SwiftUI's active gestures.
    @ObservationIgnored
    var tapKeyboardFlags: Set<GestureCanvasKeyboardFlag> = []

    @ObservationIgnored
    public internal(set) var toolTip: GestureCanvasToolTip?
    public internal(set) var hasToolTip = false
    @ObservationIgnored
    weak var toolTipPresenter: GestureCanvasToolTipPresenter?
#endif

    public private(set) var coordinate: GestureCanvasDynamicCoordinate {
        didSet {
            delegate?.gestureCanvasChanged(self, coordinate: coordinate)
            if coordinate.limited != oldValue.limited {
                updateInteractionDragsForCoordinateChange()
            }
#if !os(macOS)
            scrollController?.coordinateChanged()
#endif
        }
    }

#if !os(macOS)
    @ObservationIgnored
    weak var scrollController: GestureCanvasScrollController?
#endif
    
    @ObservationIgnored
    var boundsController: GestureCanvasBoundsController?
    @ObservationIgnored
    private(set) var gestureSequence: UInt = 0

    private var currentCoordinate: GestureCanvasCoordinate {
        if boundsController != nil {
            return coordinate.limited
        }
        if limitsZoom {
            return coordinate.limited
        } else {
            return coordinate.unlimited
        }
    }
    
    @ObservationIgnored
    public var minimumScale: CGFloat? = 0.05
    @ObservationIgnored
    public var maximumScale: CGFloat? = 4.0
    @ObservationIgnored
    public var softMinimumScale: CGFloat? = 0.1
    @ObservationIgnored
    public var softMaximumScale: CGFloat? = 1.0
        
    /// A fraction of what the limited scale will be beyond the soft limit.
    nonisolated public static let limitScale: CGFloat = 0.25
    
    private var limitsZoom: Bool {
        softMinimumScale != nil || softMaximumScale != nil
    }
    
    public internal(set) var size: CGSize = .one

    /// Use empty-canvas primary drags for navigation rather than drag selection.
    public var pansWithPrimaryDrag: Bool = false
    
    public private(set) var isPanning: Bool = false
    
    func startPan(at location: CGPoint) {
        gestureStart()
#if os(macOS)
        setToolTip(nil)
#endif
        /// A pan runs beside content drags, one touch each.
        isPanning = true
        delegate?.gestureCanvasDidStartPan(self, at: location)
    }
    
    func updatePan(at location: CGPoint) {
        guard isPanning else { return }
        delegate?.gestureCanvasDidUpdatePan(self, at: location)
    }
    
    func endPan(at location: CGPoint) {
        guard isPanning else { return }
        isPanning = false
        delegate?.gestureCanvasDidEndPan(self, at: location)
        boundsController?.settleAfterInteraction()
    }
    
    func cancelPan() {
        guard isPanning else { return }
        isPanning = false
        delegate?.gestureCanvasDidCancelPan(self)
    }
    
    public private(set) var isZooming: Bool = false
    
    func startZoom(at location: CGPoint) {
#if os(macOS)
        setToolTip(nil)
#endif
        cancelInteraction(preservingBackgroundPresses: true)
        isZooming = true
        delegate?.gestureCanvasDidStartZoom(self, at: location)
    }
    
    func updateZoom(at location: CGPoint) {
        guard isZooming else { return }
        delegate?.gestureCanvasDidUpdateZoom(self, at: location)
    }
    
    func willEndZoom(at location: CGPoint) {
        guard isZooming else { return }
        delegate?.gestureCanvasWillEndZoom(self, at: location)
    }
    
    func didEndZoom(at location: CGPoint) {
        guard isZooming else { return }
        isZooming = false
        delegate?.gestureCanvasDidEndZoom(self, at: location)
    }
    
    func cancelZoom() {
        isZooming = false
        delegate?.gestureCanvasDidCancelZoom(self)
    }
    
#if os(iOS)
    /// Pointer on trackpad on iPad.
    public internal(set) var isIndirectTouching: Bool = false
#endif
    internal private(set) var isSelecting: Bool = false
    
    public internal(set) var keyboardFlags: Set<GestureCanvasKeyboardFlag> = []
    
#if os(macOS)
    @ObservationIgnored
    public var trackpadEnabled: Bool = true
    
    @ObservationIgnored
    public internal(set) var mouseLocation: CGPoint?
    
    /// Magnifying with 2 fingers on the trackpad.
    internal var isMagnifying: Bool = false
    
    public internal(set) var isScrolling: Bool = false {
        didSet {
            if isScrolling {
                delegate?.gestureCanvasScrollStarted(self)
            } else {
                delegate?.gestureCanvasScrollEnded(self)
            }
        }
    }
#else
    @ObservationIgnored
    public internal(set) var lastInteractionLocation: CGPoint?
#endif
    
    @ObservationIgnored
    private var startCoordinate: GestureCanvasCoordinate?
    
#if os(macOS)
    private var secondaryDragStartLocation: CGPoint?
    private var secondaryDragStartCoordinate: GestureCanvasCoordinate?
#endif
    
    /// Use to offset coordinate if origin is not in the container view origin.
    public var zoomCoordinateOffset: CGPoint = .zero
    
    public var animationDuration: TimeInterval = 1.0 / 3.0
    private var moveAnimator: DisplayLinkAnimator?
    public var isAnimating: Bool {
        moveAnimator != nil
    }
    
    public init(id: UUID = UUID(), coordinate: GestureCanvasCoordinate = .default) {
        self.id = id
        self.coordinate = .unlimited(coordinate)
    }
}

extension GestureCanvas {
    
    var safeAreaOffset: CGPoint {
        delegate?.gestureCanvasSafeAreaOffset(self) ?? .zero
    }
}

extension GestureCanvas {
    
    func allowInteraction(at location: CGPoint) -> Bool {
        delegate?.gestureCanvasAllowInteraction(self, at: location) ?? false
    }
}

extension GestureCanvas {
    
    public func scale(to scale: CGFloat, animated: Bool = false) {
        move(to: GestureCanvasCoordinate(offset: currentCoordinate.offset, scale: scale))
    }
    
    public func scale(by scale: CGFloat, animated: Bool = false) {
        move(to: GestureCanvasCoordinate(offset: currentCoordinate.offset, scale: currentCoordinate.scale * scale))
    }
    
    public func offset(to offset: CGPoint, animated: Bool = false) {
        move(to: GestureCanvasCoordinate(offset: offset, scale: currentCoordinate.scale))
    }
    
    public func offset(by offset: CGPoint, animated: Bool = false) {
        move(to: GestureCanvasCoordinate(offset: currentCoordinate.offset + offset, scale: currentCoordinate.scale))
    }
    
    public func move(to coordinate: GestureCanvasCoordinate) {
        gestureStart()
        if limitsZoom {
            self.coordinate = .unlimited(hardLimitZoom(coordinate: coordinate))
        } else {
            self.coordinate = .unlimited(coordinate)
        }
    }
    
    internal func gestureStart() {
        gestureSequence &+= 1
        boundsController?.cancelSettlement()
        if isAnimating {
            cancelMoveAnimation()
        }
    }
    
    internal func gestureUpdate(to coordinate: GestureCanvasCoordinate, at location: CGPoint) {
        if let boundsController {
            let zoomLimited = limitsZoom ? softLimitZoom(coordinate: coordinate, at: location) : coordinate
            self.coordinate = .limited(
                boundsController.limit(zoomLimited, withTension: true),
                unlimited: coordinate
            )
            return
        }
        if limitsZoom {
            let limitedCoordinate: GestureCanvasCoordinate = softLimitZoom(
                coordinate: coordinate,
                at: location
            )
            self.coordinate = .limited(
                limitedCoordinate,
                unlimited: coordinate
            )
        } else {
            self.coordinate = .unlimited(coordinate)
        }
    }
    
    @discardableResult
    internal func gestureEnded(at location: CGPoint, sequence: UInt) async -> Bool {
        guard gestureSequence == sequence else { return false }
        if let boundsController {
            await delegate?.gestureCanvasWillSettleBounds(self)
            guard gestureSequence == sequence, !Task.isCancelled else { return false }
            boundsController.refreshBounds()
            let zoomLimited = limitsZoom
                ? hardLimitZoom(coordinate: coordinate.unlimited, at: location)
                : coordinate.unlimited
            let target = boundsController.limit(zoomLimited, withTension: false)
            if coordinate.limited != target {
                return await animateGesture(to: target, sequence: sequence)
            }
            coordinate = .unlimited(target)
            return true
        }
        if limitsZoom, zoomNeedsLimit(coordinate.unlimited) {
            let hardLimitedCoordinate: GestureCanvasCoordinate = hardLimitZoom(
                coordinate: coordinate.unlimited,
                at: location
            )
            return await animateGesture(to: hardLimitedCoordinate, sequence: sequence)
        }
        return true
    }
    
    @discardableResult
    public func animate(
        to coordinate: GestureCanvasCoordinate
    ) async -> Bool {
        gestureStart()
        return await animateGesture(to: coordinate, sequence: gestureSequence)
    }

    @discardableResult
    func animateGesture(to coordinate: GestureCanvasCoordinate, sequence: UInt) async -> Bool {
        guard gestureSequence == sequence else { return false }
        let targetCoordinate: GestureCanvasCoordinate = if limitsZoom {
            hardLimitZoom(coordinate: coordinate)
        } else {
            coordinate
        }
        if isAnimating {
            cancelMoveAnimation()
        }
        let oldCoordinate = self.currentCoordinate
        let oldUnlimitedCoordinate = self.coordinate.unlimited
        moveAnimator = DisplayLinkAnimator(duration: animationDuration)
        return await withCheckedContinuation { continuation in
            moveAnimator?.run { [weak self] progress in
                guard let self else { return }
                let fraction = progress.fractionWithEaseInOut(iterations: 2)
                let newCoordinate = GestureCanvasCoordinate(
                    offset: oldCoordinate.offset * (1.0 - fraction) + targetCoordinate.offset * fraction,
                    scale: oldCoordinate.scale * (1.0 - fraction) + targetCoordinate.scale * fraction
                )
                if limitsZoom {
                    let newUnlimitedCoordinate = GestureCanvasCoordinate(
                        offset: oldUnlimitedCoordinate.offset * (1.0 - fraction) + targetCoordinate.offset * fraction,
                        scale: oldUnlimitedCoordinate.scale * (1.0 - fraction) + targetCoordinate.scale * fraction
                    )
                    self.coordinate = .limited(
                        newCoordinate,
                        unlimited: newUnlimitedCoordinate
                    )
                } else {
                    self.coordinate = .unlimited(newCoordinate)
                }
            } completion: { [weak self] completed in
                guard let self else { return }
                if completed, limitsZoom {
                    self.coordinate = .unlimited(targetCoordinate)
                }
                moveAnimator = nil
                continuation.resume(returning: completed)
            }
        }
    }
    
    func cancelMoveAnimation() {
        moveAnimator?.cancel()
        moveAnimator = nil
    }
    
    private func zoomNeedsLimit(_ coordinate: GestureCanvasCoordinate) -> Bool {
        if let softMaximumScale, coordinate.scale > softMaximumScale {
            return true
        }
        if let softMinimumScale, coordinate.scale < softMinimumScale {
            return true
        }
        return false
    }
}

extension GestureCanvas {
    
    public func coordinate(in frame: CGRect, padding: CGFloat = 0.0) -> GestureCanvasCoordinate {
        Self.coordinate(in: frame, padding: padding, size: size)
    }
    
    public static func coordinate(in frame: CGRect, padding: CGFloat = 0.0, size: CGSize) -> GestureCanvasCoordinate {
        let targetFrame: CGRect = CGRect(
            origin: frame.origin - padding,
            size: frame.size + (padding * 2)
        )
        let fitScale: CGFloat = min(
            size.width / targetFrame.width,
            size.height / targetFrame.height
        )
        let fitOffset: CGPoint = size / 2 - targetFrame.center * fitScale
        return GestureCanvasCoordinate(
            offset: fitOffset,
            scale: fitScale
        )
    }
}

#if !os(macOS)
extension GestureCanvas {
    
    /// Long press or secondary click on iPad trackpad
    public func didLongPressInteraction() {
        lastInteractionLocation = nil
    }
    
    func longPress(at location: CGPoint) -> Bool {
        delegate?.gestureCanvasContext(self, at: location) ?? false
    }
}
#endif

extension GestureCanvas {
    
    func backgroundTap(at location: CGPoint) {
        delegate?.gestureCanvasBackgroundTap(self, at: location)
    }
    
    func backgroundDoubleTap(at location: CGPoint) {
        delegate?.gestureCanvasBackgroundDoubleTap(self, at: location)
    }
}

extension GestureCanvas {
    
    func dragSelectionStarted(at location: CGPoint) {
        isSelecting = true
        delegate?.gestureCanvasDragSelectionStarted(self, at: location)
    }
    
    func dragSelectionUpdated(at location: CGPoint) {
        delegate?.gestureCanvasDragSelectionUpdated(self, at: location)
    }
    
    func dragSelectionEnded(at location: CGPoint) {
        isSelecting = false
        delegate?.gestureCanvasDragSelectionEnded(self, at: location)
    }
}

#if os(macOS)

extension GestureCanvas {
    /// A light tap with multiple fingers on trackpad.
    func multiTap(count: Int, at location: CGPoint) {
        delegate?.gestureCanvasTrackpadLightMultiTap(self, tapCount: count, at: location)
    }
}

extension GestureCanvas {
    
    func dragSecondaryStarted(at location: CGPoint) {
        gestureStart()
        secondaryDragStartLocation = location
        secondaryDragStartCoordinate = gestureStartCoordinate
    }
    
    func dragSecondaryUpdated(at location: CGPoint) {
        guard let startLocation: CGPoint = secondaryDragStartLocation else { return }
        guard var coordinate: GestureCanvasCoordinate = secondaryDragStartCoordinate else { return }
        let offset: CGPoint = location - startLocation
        coordinate.offset += offset
        gestureUpdate(to: coordinate, at: location)
    }
    
    enum SecondaryEndAction {
        case ignore
        case context(NSMenu)
    }
    
    @MainActor
    func dragSecondaryEnded(at location: CGPoint) -> SecondaryEndAction {
        defer {
            secondaryDragStartLocation = nil
            secondaryDragStartCoordinate = nil
        }
        guard let startLocation: CGPoint = secondaryDragStartLocation else { return .ignore }
        let offset: CGPoint = location - startLocation
        let distance = hypot(offset.x, offset.y)
        guard distance < 10 else { return .ignore }
        if interactionDelegate?.gestureCanvas(self, contextAt: location) == true {
            return .ignore
        }
        guard let contextMenu: NSMenu = delegate?.gestureCanvasContextMenu(self, at: location) else { return .ignore }
        return .context(contextMenu)
    }
}

#endif

// MARK: Limit Zoom

extension GestureCanvas {
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public func hardLimitZoom(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil
    ) -> GestureCanvasCoordinate {
        Self.hardLimitZoom(
            coordinate: coordinate,
            at: location,
            size: size,
            softMinimumScale: softMinimumScale,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale,
        )
    }
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public static func hardLimitZoom(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil,
        size: CGSize,
        softMinimumScale: CGFloat?,
        softMaximumScale: CGFloat?,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        softLimitZoom(
            coordinate: coordinate,
            at: location ?? (size.asPoint / 2),
            limitScale: 0.0,
            softMinimumScale: softMinimumScale,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    /// Limit scale is default at 25%.
    public func softLimitZoom(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale
    ) -> GestureCanvasCoordinate {
        Self.softLimitZoom(
            coordinate: coordinate,
            at: location,
            limitScale: limitScale,
            softMinimumScale: softMinimumScale,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    public static func softLimitZoom(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale,
        softMinimumScale: CGFloat?,
        softMaximumScale: CGFloat?,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        if let softMaximumScale, coordinate.scale > softMaximumScale {
            return softLimitZoomIn(
                coordinate: coordinate,
                at: location,
                limitScale: limitScale,
                softMaximumScale: softMaximumScale,
                minimumScale: minimumScale,
                maximumScale: maximumScale
            )
        }
        if let softMinimumScale, coordinate.scale < softMinimumScale {
            return softLimitZoomOut(
                coordinate: coordinate,
                at: location,
                limitScale: limitScale,
                softMinimumScale: softMinimumScale,
                minimumScale: minimumScale,
                maximumScale: maximumScale
            )
        }
        return coordinate
    }
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public func hardLimitZoomIn(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil
    ) -> GestureCanvasCoordinate {
        Self.hardLimitZoomIn(
            coordinate: coordinate,
            at: location,
            size: size,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale,
        )
    }
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public static func hardLimitZoomIn(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil,
        size: CGSize,
        softMaximumScale: CGFloat? = 1.0,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        softLimitZoomIn(
            coordinate: coordinate,
            at: location ?? (size.asPoint / 2),
            limitScale: 0.0,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    public func softLimitZoomIn(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale
    ) -> GestureCanvasCoordinate {
        Self.softLimitZoomIn(
            coordinate: coordinate,
            at: location,
            limitScale: limitScale,
            softMaximumScale: softMaximumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    public static func softLimitZoomIn(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale,
        softMaximumScale: CGFloat? = 1.0,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        guard let softMaximumScale else { return coordinate }
        guard coordinate.scale > softMaximumScale else { return coordinate }
        var scale: CGFloat = softMaximumScale + (coordinate.scale - softMaximumScale) * limitScale
        if let minimumScale = minimumScale {
            scale = max(scale, minimumScale)
        }
        if let maximumScale = maximumScale {
            scale = min(scale, maximumScale)
        }
        let magnification: CGFloat = scale / coordinate.scale
        let locationOffset: CGPoint = coordinate.offset - location
        let scaledLocationOffset: CGPoint = locationOffset * magnification
        let scaleOffset: CGPoint = scaledLocationOffset - locationOffset
        let offset: CGPoint = coordinate.offset + scaleOffset
        return GestureCanvasCoordinate(
            offset: offset,
            scale: scale
        )
    }
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public func hardLimitZoomOut(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil
    ) -> GestureCanvasCoordinate {
        Self.hardLimitZoomOut(
            coordinate: coordinate,
            at: location,
            size: size,
            softMinimumScale: softMinimumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale,
        )
    }
    
    /// Limit scale is zero a.k.a. no way to go beyond the zoom limit.
    public static func hardLimitZoomOut(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint? = nil,
        size: CGSize,
        softMinimumScale: CGFloat? = 1.0,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        softLimitZoomOut(
            coordinate: coordinate,
            at: location ?? (size.asPoint / 2),
            limitScale: 0.0,
            softMinimumScale: softMinimumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    /// Limit scale is default at 25%.
    public func softLimitZoomOut(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale
    ) -> GestureCanvasCoordinate {
        Self.softLimitZoomOut(
            coordinate: coordinate,
            at: location,
            limitScale: limitScale,
            softMinimumScale: softMinimumScale,
            minimumScale: minimumScale,
            maximumScale: maximumScale
        )
    }
    
    /// Limit scale is default at 25%.
    public static func softLimitZoomOut(
        coordinate: GestureCanvasCoordinate,
        at location: CGPoint,
        limitScale: CGFloat = limitScale,
        softMinimumScale: CGFloat? = 1.0,
        minimumScale: CGFloat?,
        maximumScale: CGFloat?
    ) -> GestureCanvasCoordinate {
        guard let softMinimumScale else { return coordinate }
        guard coordinate.scale < softMinimumScale else { return coordinate }
        var scale: CGFloat = softMinimumScale - (softMinimumScale - coordinate.scale) * limitScale
        if let minimumScale = minimumScale {
            scale = max(scale, minimumScale)
        }
        if let maximumScale = maximumScale {
            scale = min(scale, maximumScale)
        }
        let magnification: CGFloat = scale / coordinate.scale
        let locationOffset: CGPoint = coordinate.offset - location
        let scaledLocationOffset: CGPoint = locationOffset * magnification
        let scaleOffset: CGPoint = scaledLocationOffset - locationOffset
        let offset: CGPoint = coordinate.offset + scaleOffset
        return GestureCanvasCoordinate(
            offset: offset,
            scale: scale
        )
    }
}
