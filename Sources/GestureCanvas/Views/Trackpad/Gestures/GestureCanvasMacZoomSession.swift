#if os(macOS)

import CoreGraphics
import CoreGraphicsExtensions

/// A direct pinch follows both the scale and the moving center of its contacts.
struct GestureCanvasMacZoomSession {
    let coordinate: GestureCanvasCoordinate
    let location: CGPoint
    let magnification: CGFloat

    init(coordinate: GestureCanvasCoordinate, location: CGPoint, magnification: CGFloat = 0) {
        precondition(coordinate.scale > 0 && magnification > -1)
        self.coordinate = coordinate
        self.location = location
        self.magnification = magnification
    }

    func updated(magnification: CGFloat, at location: CGPoint,
                 minimumScale: CGFloat?, maximumScale: CGFloat?) -> GestureCanvasCoordinate {
        precondition(magnification.isFinite && magnification > -1)
        var scale: CGFloat = coordinate.scale * (1 + magnification) / (1 + self.magnification)
        if let minimumScale { scale = max(scale, minimumScale) }
        if let maximumScale { scale = min(scale, maximumScale) }
        let anchor: CGPoint = coordinate.position(at: self.location)
        return GestureCanvasCoordinate(offset: location - anchor * scale, scale: scale)
    }
}

#endif
