import Foundation

/// User settings, kept in the app's defaults. Changes post `Settings.changed`.
enum Settings {
    static let changed = Notification.Name("dev.mano.tabby.settings-changed")

    /// How many recent tabs the switcher offers.
    static let historyRange = 2...16
    static let defaultHistorySize = 5

    static var historySize: Int {
        get {
            let v = UserDefaults.standard.integer(forKey: "historySize")
            return v == 0 ? defaultHistorySize : min(max(v, historyRange.lowerBound), historyRange.upperBound)
        }
        set {
            let v = min(max(newValue, historyRange.lowerBound), historyRange.upperBound)
            guard v != historySize else { return }
            UserDefaults.standard.set(v, forKey: "historySize")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Control-1…9 switches Safari profiles in place. On by default.
    static var profileShortcuts: Bool {
        get { UserDefaults.standard.object(forKey: "profileShortcuts") as? Bool ?? true }
        set {
            guard newValue != profileShortcuts else { return }
            UserDefaults.standard.set(newValue, forKey: "profileShortcuts")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// The switcher materializes and dissolves; off, it appears and goes instantly. On by default.
    static var animateSwitcher: Bool {
        get { UserDefaults.standard.object(forKey: "animateSwitcher") as? Bool ?? true }
        set {
            guard newValue != animateSwitcher else { return }
            UserDefaults.standard.set(newValue, forKey: "animateSwitcher")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// While comparing the two animations: on, SwiftUI's own materialize on its public glass (the
    /// copied-link pill's look); off, a recreation of it on the switcher's usual glass.
    static var realMaterialize: Bool {
        get { UserDefaults.standard.object(forKey: "realMaterialize") as? Bool ?? true }
        set {
            guard newValue != realMaterialize else { return }
            UserDefaults.standard.set(newValue, forKey: "realMaterialize")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Shift-Command-C copies the current page's URL, as in Arc. On by default.
    static var copyLinkShortcut: Bool {
        get { UserDefaults.standard.object(forKey: "copyLinkShortcut") as? Bool ?? true }
        set {
            guard newValue != copyLinkShortcut else { return }
            UserDefaults.standard.set(newValue, forKey: "copyLinkShortcut")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// Check GitHub for a new release once a day. On by default.
    static var automaticUpdateChecks: Bool {
        get { UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true }
        set {
            guard newValue != automaticUpdateChecks else { return }
            UserDefaults.standard.set(newValue, forKey: "automaticUpdateChecks")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }

    /// The switcher's size relative to the default (1 = 100%).
    static let overlayScaleRange: ClosedRange<Double> = 0.6...1.6

    static var overlayScale: Double {
        get {
            let v = UserDefaults.standard.double(forKey: "overlayScale")
            return v == 0 ? 1 : min(max(v, overlayScaleRange.lowerBound), overlayScaleRange.upperBound)
        }
        set {
            let v = min(max((newValue * 100).rounded() / 100, overlayScaleRange.lowerBound), overlayScaleRange.upperBound)
            guard v != overlayScale else { return }
            UserDefaults.standard.set(v, forKey: "overlayScale")
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
}
