import CoreGraphics
import Foundation

/// Mission Control owns Control-arrow keys (Spaces, Mission Control, App Exposé), and the system
/// takes them before any app. While the switcher is up, Control is held, so its arrow keys would
/// switch Spaces instead: tabby turns those shortcuts off for the length of a switch, as AltTab
/// does for Command-Tab, and back on after. Which ones are off is written down first, so a tabby
/// that quits mid-switch turns them back on at its next launch.
enum SystemShortcuts {
    /// Move left a space, its alternative, move right a space, its alternative, Mission Control,
    /// application windows: Control-Left, Control-Right, Control-Up and Control-Down by default.
    private static let arrowKeys: [Int32] = [79, 80, 81, 82, 32, 33]
    private static let suspendedKey = "suspendedSystemShortcuts"

    /// Private WindowServer calls, looked up as they're first needed: on a macOS without them the
    /// arrow keys keep switching Spaces, and tabby still opens.
    private static let isEnabled = function("CGSIsSymbolicHotKeyEnabled", as: (@convention(c) (Int32) -> Bool).self)
    private static let setEnabled = function("CGSSetSymbolicHotKeyEnabled", as: (@convention(c) (Int32, Bool) -> CGError).self)

    static func function<T>(_ name: String, as type: T.Type) -> T? {
        let loaded = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT: every loaded library
        return dlsym(loaded, name).map { unsafeBitCast($0, to: type) }
    }

    /// Turns off the arrow shortcuts that are on.
    static func suspendArrows() {
        guard let isEnabled, let setEnabled else { return }
        let on = arrowKeys.filter { isEnabled($0) }
        guard !on.isEmpty else { return }
        let all = Set(suspended + on.map(Int.init))
        UserDefaults.standard.set(Array(all), forKey: suspendedKey)
        for key in on { _ = setEnabled(key, false) }
    }

    /// Turns back on whatever `suspendArrows` turned off, including after a quit mid-switch.
    static func resume() {
        let keys = suspended
        guard !keys.isEmpty, let setEnabled else { return }
        for key in keys { _ = setEnabled(Int32(key), true) }
        UserDefaults.standard.removeObject(forKey: suspendedKey)
    }

    private static var suspended: [Int] { UserDefaults.standard.array(forKey: suspendedKey) as? [Int] ?? [] }
}
