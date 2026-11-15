#if os(macOS)

import AppKit

enum GestureCanvasMacInputSupport {
    static func supportsDirectTouch(on screen: NSScreen?) -> Bool {
        if #available(anyAppleOS 27.0, *), let screen {
            return screen.touchCapabilities.contains(.multiTouch)
        }
        return false
    }
}

#endif
