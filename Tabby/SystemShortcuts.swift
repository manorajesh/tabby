import CoreGraphics
import Foundation

@_silgen_name("CGSSetSymbolicHotKeyEnabled")
private func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ enabled: Bool) -> CGError
@_silgen_name("CGSIsSymbolicHotKeyEnabled")
private func CGSIsSymbolicHotKeyEnabled(_ hotKey: Int32) -> Bool

/// Mission Control owns Control-arrow keys (Spaces, Mission Control, App Exposé), and the system
/// takes them before any app. While the switcher is up, Control is held, so its arrow keys would
/// switch Spaces instead: tabby turns those shortcuts off for the length of a switch, as AltTab
/// does for Command-Tab, and back on after. Private WindowServer calls. Which ones are off is
/// written down first, so a tabby that quits mid-switch turns them back on at its next launch.
enum SystemShortcuts {
    /// Move left a space, its alternative, move right a space, its alternative, Mission Control,
    /// application windows: Control-Left, Control-Right, Control-Up and Control-Down by default.
    private static let arrowKeys: [Int32] = [79, 80, 81, 82, 32, 33]
    private static let suspendedKey = "suspendedSystemShortcuts"

    /// Turns off the arrow shortcuts that are on.
    static func suspendArrows() {
        let on = arrowKeys.filter { CGSIsSymbolicHotKeyEnabled($0) }
        guard !on.isEmpty else { return }
        let all = Set(suspended + on.map(Int.init))
        UserDefaults.standard.set(Array(all), forKey: suspendedKey)
        for key in on { _ = CGSSetSymbolicHotKeyEnabled(key, false) }
    }

    /// Turns back on whatever `suspendArrows` turned off, including after a quit mid-switch.
    static func resume() {
        let keys = suspended
        guard !keys.isEmpty else { return }
        for key in keys { _ = CGSSetSymbolicHotKeyEnabled(Int32(key), true) }
        UserDefaults.standard.removeObject(forKey: suspendedKey)
    }

    private static var suspended: [Int] { UserDefaults.standard.array(forKey: suspendedKey) as? [Int] ?? [] }
}
