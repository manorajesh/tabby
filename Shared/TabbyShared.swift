import Foundation

/// Constants and models shared by Tabby.app and the Safari web extension's native handler.
enum Shared {
    static let appGroup = "48Y89F7LDM.dev.mano.tabby"
    static let appBundleID = "dev.mano.tabby"
    static let extensionBundleID = "dev.mano.tabby.extension"

    /// Darwin notifications posted by the extension handler after it writes to the shared container.
    static let stateChangedNote = "dev.mano.tabby.state-changed"
    static let thumbsChangedNote = "dev.mano.tabby.thumbs-changed"

    /// The longest edge, in pixels, of a stored thumbnail.
    static let thumbMaxPixels = 960

    static var container: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup)
    }
    static var stateDir: URL? { container?.appending(path: "state", directoryHint: .isDirectory) }
    static var thumbsDir: URL? { container?.appending(path: "thumbs", directoryHint: .isDirectory) }

    static func stateFile(profile: String) -> URL? {
        stateDir?.appending(path: "\(profile).json", directoryHint: .notDirectory)
    }
    static func thumbFile(profile: String, tabID: Int) -> URL? {
        thumbsDir?.appending(path: thumbName(profile: profile, tabID: tabID), directoryHint: .notDirectory)
    }
    static func thumbName(profile: String, tabID: Int) -> String { "\(profile)_\(tabID).jpg" }
    /// Pages visited in Safari, for the command bar: [url: Visit].
    static var historyFile: URL? { container?.appending(path: "history.json", directoryHint: .notDirectory) }

    static func postDarwin(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(), CFNotificationName(name as CFString), nil, nil, true)
    }
}

/// One tab as reported by the extension.
struct TabInfo: Codable, Equatable {
    var id: Int
    var title: String
    var url: String
    var favIconUrl: String?
    var index: Int
}

/// Most-recently-used tabs of one Safari window; `tabs[0]` is the active tab.
struct WindowState: Codable, Equatable {
    var id: Int
    var tabs: [TabInfo]
}

/// Everything one Safari profile's extension instance knows, written as `state/<profile>.json`.
struct ProfileState: Codable, Equatable {
    var profile: String
    var focusedWindowId: Int
    var focusedAt: Double
    var updatedAt: Double
    var windows: [WindowState]
}

/// One page in tabby's own history.
struct Visit: Codable {
    var title: String
    var count: Int
    var last: Double   // seconds since 1970
}
