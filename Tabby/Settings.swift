import Foundation

/// User settings, kept in the app's defaults. Changes post `Settings.Changed`.
enum Settings {
    /// Posted on the main actor after any setting changes.
    struct Changed: NotificationCenter.MainActorMessage {
        typealias Subject = AnyObject
        static var name: Notification.Name { Notification.Name("dev.mano.tabby.settings-changed") }
    }

    static func observe(_ observer: @escaping @MainActor (Changed) -> Void) -> NotificationCenter.ObservationToken {
        NotificationCenter.default.addObserver(for: Changed.self, using: observer)
    }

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
            NotificationCenter.default.post(Changed())
        }
    }

    /// Control-1…9 switches Safari profiles in place, and Control-0 goes back to the one before. On by default.
    static var profileShortcuts: Bool {
        get { UserDefaults.standard.object(forKey: "profileShortcuts") as? Bool ?? true }
        set {
            guard newValue != profileShortcuts else { return }
            UserDefaults.standard.set(newValue, forKey: "profileShortcuts")
            NotificationCenter.default.post(Changed())
        }
    }

    /// The switcher scales and fades in and out; off, it appears and goes instantly. On by default.
    static var animateSwitcher: Bool {
        get { UserDefaults.standard.object(forKey: "animateSwitcher") as? Bool ?? true }
        set {
            guard newValue != animateSwitcher else { return }
            UserDefaults.standard.set(newValue, forKey: "animateSwitcher")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Shift-Command-C copies the current page's URL, as in Arc. On by default.
    static var copyLinkShortcut: Bool {
        get { UserDefaults.standard.object(forKey: "copyLinkShortcut") as? Bool ?? true }
        set {
            guard newValue != copyLinkShortcut else { return }
            UserDefaults.standard.set(newValue, forKey: "copyLinkShortcut")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Command-S collapses Safari's vertical tabs to icons and opens them again, as in Arc. Off by
    /// default: it takes Save As's place, and needs Accessibility. Websites that use Command-S keep it.
    static var verticalTabsShortcut: Bool {
        get { UserDefaults.standard.bool(forKey: "verticalTabsShortcut") }
        set {
            guard newValue != verticalTabsShortcut else { return }
            UserDefaults.standard.set(newValue, forKey: "verticalTabsShortcut")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Copied links lose the parameters that only track people (utm_…, fbclid and the like). On by default.
    static var cleanCopiedLinks: Bool {
        get { UserDefaults.standard.object(forKey: "cleanCopiedLinks") as? Bool ?? true }
        set {
            guard newValue != cleanCopiedLinks else { return }
            UserDefaults.standard.set(newValue, forKey: "cleanCopiedLinks")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Picture in Picture on tab switch, as in Arc; kept where the extension can read it. On by default.
    static var autoPictureInPicture: Bool {
        get { Shared.autoPictureInPicture }
        set {
            guard newValue != autoPictureInPicture else { return }
            Shared.autoPictureInPicture = newValue
            NotificationCenter.default.post(Changed())
        }
    }

    /// The switcher shows a picture of each page, which the extension takes and tabby keeps
    /// (encrypted) while the tab is open. Off, cards show the site's icon. On by default.
    static var thumbnails: Bool {
        get { UserDefaults.standard.object(forKey: "thumbnails") as? Bool ?? true }
        set {
            guard newValue != thumbnails else { return }
            UserDefaults.standard.set(newValue, forKey: "thumbnails")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Thumbnails show a page's layout, pictures and colours with every word painted over, so
    /// nothing written on a page is kept. Off, they're plain pictures of the page. On by default.
    static var hideThumbnailText: Bool {
        get { UserDefaults.standard.object(forKey: "hideThumbnailText") as? Bool ?? true }
        set {
            guard newValue != hideThumbnailText else { return }
            UserDefaults.standard.set(newValue, forKey: "hideThumbnailText")
            NotificationCenter.default.post(Changed())
        }
    }

    /// Sites whose pages never get a thumbnail ("example.com" covers its subdomains too).
    static var sitesWithoutThumbnails: [String] {
        get { UserDefaults.standard.stringArray(forKey: "sitesWithoutThumbnails") ?? [] }
        set {
            let sites = Array(Set(newValue)).sorted()
            guard sites != sitesWithoutThumbnails else { return }
            UserDefaults.standard.set(sites, forKey: "sitesWithoutThumbnails")
            NotificationCenter.default.post(Changed())
        }
    }

    /// The site a page belongs to, as `sitesWithoutThumbnails` lists it: its host without "www.".
    nonisolated static func site(of url: String) -> String? {
        guard let components = URLComponents(string: url), ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// Check GitHub for a new release once a day. On by default.
    static var automaticUpdateChecks: Bool {
        get { UserDefaults.standard.object(forKey: "automaticUpdateChecks") as? Bool ?? true }
        set {
            guard newValue != automaticUpdateChecks else { return }
            UserDefaults.standard.set(newValue, forKey: "automaticUpdateChecks")
            NotificationCenter.default.post(Changed())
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
            NotificationCenter.default.post(Changed())
        }
    }
}

