import Foundation

/// Constants and models shared by Tabby.app and the Safari web extension's native handler.
nonisolated enum Shared {
    static let appGroup = "48Y89F7LDM.dev.mano.tabby"
    static let appBundleID = "dev.mano.tabby"
    static let extensionBundleID = "dev.mano.tabby.extension"

    /// Darwin notifications posted by the extension handler after it writes to the shared container.
    static let stateChangedNote = "dev.mano.tabby.state-changed"
    static let thumbsChangedNote = "dev.mano.tabby.thumbs-changed"
    /// The handler has something to store and no key to seal it with (it has just started).
    static let needKeyNote = "dev.mano.tabby.need-key"

    /// What the extension says about Command-S in the page in front (see `PageCommandS`), each a
    /// Darwin notification of its own.
    enum CommandSAnswer: String, CaseIterable {
        /// The page hears the next Command-S.
        case listening
        /// The page did something with it.
        case used
        /// The page left it, or can't be asked.
        case unused

        var note: String { "dev.mano.tabby.command-s.\(rawValue)" }
    }

    /// Settings the extension reads too: a small property list in the shared container.
    static var settingsFile: URL? { container?.appending(path: "settings.plist", directoryHint: .notDirectory) }

    private static func sharedSetting(_ key: String) -> Any? {
        settingsFile.flatMap { NSDictionary(contentsOf: $0) }?[key]
    }

    private static func setSharedSetting(_ key: String, _ value: Any) {
        guard let file = settingsFile else { return }
        let settings = NSMutableDictionary(contentsOf: file) ?? NSMutableDictionary()
        settings[key] = value
        try? settings.write(to: file)
    }

    /// A playing video goes into Picture in Picture when you switch to another tab, and comes
    /// back when you return. On by default.
    static var autoPictureInPicture: Bool {
        get { sharedSetting("autoPictureInPicture") as? Bool ?? true }
        set { setSharedSetting("autoPictureInPicture", newValue) }
    }

    /// The longest edge, in pixels, of a stored thumbnail.
    static let thumbMaxPixels = 640

    static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }
    static var stateDir: URL? { container?.appending(path: "state", directoryHint: .isDirectory) }
    static var thumbsDir: URL? { container?.appending(path: "thumbs", directoryHint: .isDirectory) }
    /// Favicons the extension fetched, named by `TabInfo.icon`.
    static var iconsDir: URL? { container?.appending(path: "icons", directoryHint: .isDirectory) }

    /// Which tabs each profile used last, while Safari is closed (see `RecentTabs`).
    static var recentDir: URL? { container?.appending(path: "recent", directoryHint: .isDirectory) }

    static func stateFile(profile: String) -> URL? {
        stateDir?.appending(path: "\(profile).json", directoryHint: .notDirectory)
    }
    static func thumbFile(profile: String, tabID: Int) -> URL? {
        thumbsDir?.appending(path: thumbName(profile: profile, tabID: tabID), directoryHint: .notDirectory)
    }
    static func thumbName(profile: String, tabID: Int) -> String { "\(profile)_\(tabID).jpg" }

    static func postDarwin(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// One tab as reported by the extension.
nonisolated struct TabInfo: Codable, Equatable {
    var id: Int
    var title: String
    var url: String
    var index: Int
    /// The tab's favicon in `Shared.iconsDir`, once the extension has fetched it.
    var icon: String?
    /// Playing sound, as Safari's tab bar shows with a speaker.
    var audible: Bool? = nil
    /// Muted in Safari, by its tab bar or from the switcher.
    var muted: Bool? = nil
    /// Pinned in Safari, which doesn't let it be closed.
    var pinned: Bool? = nil
    /// Found by searching in another window than the one in front: that window, by Safari's own id.
    /// Only in memory; the extension never sends it.
    var otherWindow: Int? = nil
}

/// Most-recently-used tabs of one Safari window; `tabs[0]` is the active tab.
nonisolated struct WindowState: Codable, Equatable {
    var id: Int
    var tabs: [TabInfo]
    /// A Private Browsing window.
    var isPrivate: Bool? = nil

    enum CodingKeys: String, CodingKey {
        case id, tabs
        case isPrivate = "private"
    }
}

/// Everything one Safari profile's extension instance knows, written as `state/<profile>.json`.
/// tabby empties `windows` once Safari quits.
nonisolated struct ProfileState: Codable, Equatable {
    var profile: String
    var focusedWindowId: Int
    var focusedAt: Double
    var updatedAt: Double
    var windows: [WindowState]
    /// The extension's version; nil from one older than 1.10.1.
    var version: String? = nil
}
