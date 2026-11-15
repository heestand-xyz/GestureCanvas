#if os(macOS)

import Foundation

/// NSTouch instances change between events; their identities compare by isEqual.
struct GestureCanvasMacTouchID: Hashable {
    let identity: any NSObjectProtocol

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.identity.isEqual(rhs.identity)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(identity.hash)
    }
}

#endif
