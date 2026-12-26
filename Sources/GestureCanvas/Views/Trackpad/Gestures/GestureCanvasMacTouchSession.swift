#if os(macOS)

import Foundation
import CoreGraphics
import CoreGraphicsExtensions

/// Keeps each finger's edit independent, with the same early pinch takeover as iOS.
@MainActor
final class GestureCanvasMacTouchSession {
    static let dragThreshold: CGFloat = 10
    static let pinchTakeoverInterval: TimeInterval = 0.25

    private enum Mode {
        case pending
        case interaction
        case pan
        case ignored
    }

    private struct Contact {
        let dragID: GestureCanvasDragID
        let startLocation: CGPoint
        let startCanvasOffset: CGPoint
        let isContent: Bool
        var pressID: GestureCanvasDragID?
        var isBackgroundPress: Bool
        var location: CGPoint
        var mode: Mode = .pending
        var dragStartedAt: TimeInterval?
    }

    private let canvas: GestureCanvas
    private var contacts: [GestureCanvasMacTouchID: Contact] = [:]
    private var panTouch: GestureCanvasMacTouchID?
    private var panStartCoordinate: GestureCanvasCoordinate?
    private var cancellationSequence: UInt = 0
    var willBeginPan: (() -> Void)?
    var backgroundPressChanged: ((Bool) -> Void)?

    var hasContacts: Bool { !contacts.isEmpty }
    var isPanning: Bool { panTouch != nil }
    var isDragging: Bool { contacts.values.contains { $0.mode == .interaction || $0.mode == .pan } }

    init(canvas: GestureCanvas) {
        self.canvas = canvas
    }

    func began(id: GestureCanvasMacTouchID, at location: CGPoint) {
        guard contacts[id] == nil else { return }
        canvas.withDirectTouchInteraction {
            let isContent: Bool = canvas.interactionHasContent(at: location)
            contacts[id] = Contact(
                dragID: GestureCanvasDragID(), startLocation: location,
                startCanvasOffset: canvas.coordinate.limited.offset, isContent: isContent,
                pressID: canvas.beginContentPress(at: location),
                isBackgroundPress: canvas.allowsBackgroundPress(at: location), location: location,
                mode: canvas.isZooming || canvas.isDragExcluded(at: location) ? .ignored : .pending
            )
        }
        updatePresses()
    }

    func moved(id: GestureCanvasMacTouchID, to location: CGPoint, timestamp: TimeInterval) {
        guard var contact: Contact = contacts[id] else { return }
        let sequence: UInt = cancellationSequence
        contact.location = location
        canvas.moveContentPress(contact.pressID, to: location)
        canvas.withDirectTouchInteraction {
            switch contact.mode {
            case .pending:
                let delta: CGPoint = location - contact.startLocation
                guard hypot(delta.x, delta.y) >= Self.dragThreshold, !canvas.isZooming else { return }
                let contentLocation: CGPoint = contact.startLocation
                    + canvas.coordinate.limited.offset - contact.startCanvasOffset
                if contact.isContent {
                    if canvas.beginInteractionDrag(id: contact.dragID, at: contentLocation) {
                        guard cancellationSequence == sequence, contacts[id] != nil else {
                            canvas.cancelInteractionDrag(id: contact.dragID)
                            return
                        }
                        canvas.directTouchDragIDs.insert(contact.dragID)
                        contact.mode = .interaction
                        contact.dragStartedAt = timestamp
                        contacts[id] = contact
                        canvas.updateInteractionDrag(id: contact.dragID, at: location)
                    } else {
                        contact.mode = .ignored
                    }
                } else if panTouch == nil, !canvas.isSelecting, canvas.allowInteraction(at: location) {
                    willBeginPan?()
                    panTouch = id
                    panStartCoordinate = canvas.gestureStartCoordinate
                    contact.mode = .pan
                    contact.dragStartedAt = timestamp
                    contacts[id] = contact
                    canvas.startPan(at: contact.startLocation)
                    guard cancellationSequence == sequence else { return }
                    updatePan(contact)
                } else {
                    contact.mode = .ignored
                }
                if contact.mode == .interaction || contact.mode == .pan {
                    contact.dragStartedAt = timestamp
                }
            case .interaction:
                canvas.updateInteractionDrag(id: contact.dragID, at: location)
            case .pan:
                updatePan(contact)
            case .ignored:
                break
            }
        }
        // A delegate can remove the view or cancel an interaction while processing it.
        if cancellationSequence == sequence, contacts[id] != nil { contacts[id] = contact }
    }

    func ended(id: GestureCanvasMacTouchID, at location: CGPoint, cancelled: Bool) {
        guard let contact: Contact = contacts.removeValue(forKey: id) else { return }
        canvas.withDirectTouchInteraction {
            canvas.endContentPress(contact.pressID, cancelled: cancelled)
            switch contact.mode {
            case .interaction:
                if cancelled {
                    canvas.cancelInteractionDrag(id: contact.dragID)
                } else {
                    canvas.endInteractionDrag(id: contact.dragID, at: location)
                }
            case .pan:
                panTouch = nil
                panStartCoordinate = nil
                if cancelled { canvas.cancelPan() } else { canvas.endPan(at: location) }
            case .pending, .ignored:
                break
            }
            canvas.directTouchDragIDs.remove(contact.dragID)
        }
        updatePresses()
    }

    /// Called when a new contact arrives, before recognition. An early pair may pinch slowly.
    func allowsPinch(id: GestureCanvasMacTouchID, at location: CGPoint, timestamp: TimeInterval) -> Bool {
        let incomingIsContent: Bool = canvas.withDirectTouchInteraction {
            canvas.interactionHasContent(at: location)
        }
        for (otherID, contact) in contacts where otherID != id {
            guard let startedAt: TimeInterval = contact.dragStartedAt,
                  timestamp - startedAt >= Self.pinchTakeoverInterval else { continue }
            if contact.mode == .interaction, canvas.interactionDragLocations[contact.dragID] != nil {
                return false
            }
            if contact.mode == .pan, incomingIsContent { return false }
        }
        return true
    }

    func cancelForZoom() {
        cancellationSequence &+= 1
        for id in Array(contacts.keys) {
            guard var contact: Contact = contacts[id] else { continue }
            let previous: Contact = contact
            contact.mode = .ignored
            contacts[id] = contact
            cancel(previous)
        }
        panTouch = nil
        panStartCoordinate = nil
    }

    /// Trackpad navigation can accompany a finger editing content, but owns the camera.
    func cancelPan() {
        guard let id: GestureCanvasMacTouchID = panTouch, var contact: Contact = contacts[id] else { return }
        cancellationSequence &+= 1
        contact.mode = .ignored
        contacts[id] = contact
        panTouch = nil
        panStartCoordinate = nil
        canvas.cancelPan()
    }

    func cancelAll() {
        cancellationSequence &+= 1
        let released: [Contact] = Array(contacts.values)
        contacts.removeAll()
        panTouch = nil
        panStartCoordinate = nil
        for contact in released {
            cancel(contact)
            canvas.endContentPress(contact.pressID)
        }
        updatePresses()
    }

    func cancelPresses() {
        for id in Array(contacts.keys) {
            guard var contact: Contact = contacts[id] else { continue }
            let pressID: GestureCanvasDragID? = contact.pressID
            contact.pressID = nil
            contact.isBackgroundPress = false
            contacts[id] = contact
            canvas.endContentPress(pressID)
        }
        backgroundPressChanged?(false)
    }

    private func cancel(_ contact: Contact) {
        canvas.withDirectTouchInteraction {
            if contact.mode == .interaction {
                canvas.cancelInteractionDrag(id: contact.dragID)
            } else if contact.mode == .pan {
                canvas.cancelPan()
            }
            canvas.directTouchDragIDs.remove(contact.dragID)
        }
    }

    private func updatePan(_ contact: Contact) {
        guard !canvas.isZooming, let panStartCoordinate else { return }
        let offset: CGPoint = panStartCoordinate.offset + contact.location - contact.startLocation
        canvas.gestureUpdate(to: GestureCanvasCoordinate(offset: offset, scale: panStartCoordinate.scale),
                             at: contact.location)
        canvas.updatePan(at: contact.location)
    }

    private func updatePresses() {
        canvas.ownsDirectTouches = hasContacts
        backgroundPressChanged?(contacts.values.contains(where: \.isBackgroundPress))
    }
}

#endif
