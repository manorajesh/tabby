import AppKit
import ApplicationServices
import SafariServices
import os

nonisolated let log = Logger(subsystem: Shared.appBundleID, category: "app")

/// Everything that talks to Safari itself: frontmost tracking, the focused window's frame via
/// Accessibility, and telling the extension which tab to activate.
final class SafariBridge {
    nonisolated static let bundleID = SafariEvents.bundleID
    /// Every Apple Event to Safari goes through here, off the main thread.
    let events = SafariEvents()

    private(set) var safariPID: pid_t?
    private(set) var extensionEnabled = false
    var onFrontmostChange: ((Bool) -> Void)?
    var onExtensionStateChange: (() -> Void)?
    /// Safari has just opened.
    var onLaunch: (() -> Void)?

    private var activation: NotificationCenter.ObservationToken?
    private var launch: NotificationCenter.ObservationToken?
    private var quit: NotificationCenter.ObservationToken?
    /// Safari has quit.
    var onQuit: (() -> Void)?

    /// When the running Safari started, in the extension's milliseconds; 0 if it isn't running.
    static var safariStart: Double {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        return (app?.launchDate?.timeIntervalSince1970 ?? 0) * 1000
    }

    init() {
        let workspace = NSWorkspace.shared
        activation = workspace.notificationCenter.addObserver(of: workspace, for: .didActivateApplication) {
            [weak self] message in self?.frontmostChanged(message.application)
        }
        launch = workspace.notificationCenter.addObserver(of: workspace, for: .didLaunchApplication) {
            [weak self] message in if message.application.bundleIdentifier == Self.bundleID { self?.onLaunch?() }
        }
        quit = workspace.notificationCenter.addObserver(of: workspace, for: .didTerminateApplication) {
            [weak self] message in if message.application.bundleIdentifier == Self.bundleID { self?.onQuit?() }
        }
        frontmostChanged(workspace.frontmostApplication)
        events.onDenied.withLock {
            $0 = { [weak self] in DispatchQueue.main.async { self?.automationAllowed = false } }
        }
    }

    private func frontmostChanged(_ app: NSRunningApplication?) {
        let isSafari = app?.bundleIdentifier == Self.bundleID
        if isSafari { safariPID = app?.processIdentifier }
        onFrontmostChange?(isSafari)
        if isSafari {
            refreshExtensionState()
            checkAutomationPermission()
        }
    }

    func refreshExtensionState(retries: Int = 3) {
        // The async form: Safari calls the completion-handler form back off the main thread although
        // its header promises the main actor, which Swift 6 checks and stops on.
        Task {
            let state: SFSafariExtensionState
            do {
                state = try await SFSafariExtensionManager.stateOfSafariExtension(withIdentifier: Shared.extensionBundleID)
            } catch {
                // An error isn't an answer (Safari reloading the extension after an update gives one
                // for a moment): keep what was known and ask again shortly.
                log.error("extension state: \(error.localizedDescription, privacy: .public)")
                if retries > 0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.refreshExtensionState(retries: retries - 1) }
                }
                return
            }
            let enabled = state.isEnabled
            guard enabled != self.extensionEnabled else { return }
            self.extensionEnabled = enabled
            self.onExtensionStateChange?()
        }
    }

    func showExtensionSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: Shared.extensionBundleID) { @Sendable error in
            if let error { log.error("open extension settings: \(error.localizedDescription, privacy: .public)") }
        }
    }

    // MARK: Accessibility

    struct WindowInfo {
        let frame: NSRect   // Cocoa coordinates
        let title: String?
    }

    /// Frame (and, when Accessibility happens to be allowed, title) of Safari's front window.
    /// Tabby never asks for Accessibility; the window list gives the frame without any permission.
    func focusedWindow() -> WindowInfo? {
        guard let pid = safariPID else { return nil }
        if AXIsProcessTrusted(), let info = axFocusedWindow(pid: pid) { return info }

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for window in list {
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let dict = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict),
                  bounds.width > 200, bounds.height > 150 else { continue }
            return WindowInfo(frame: cocoaRect(bounds), title: nil)
        }
        return nil
    }

    private func axFocusedWindow(pid: pid_t) -> WindowInfo? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement

        var pos = CGPoint.zero, size = CGSize.zero
        var posValue: CFTypeRef?, sizeValue: CFTypeRef?, titleValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posValue, let sizeValue,
              AXValueGetValue(posValue as! AXValue, .cgPoint, &pos),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleValue)
        return WindowInfo(frame: cocoaRect(CGRect(origin: pos, size: size)), title: titleValue as? String)
    }

    /// Opens a window of the profile called `profileName` with Safari's own File ▸ New Window ▸
    /// "New <profile> Window", the only way to open a profile's first window of a Safari session:
    /// its extension isn't running before that. Needs Accessibility, which tabby never asks for;
    /// false without it, or if Safari has no such menu item.
    func openWindowFromMenu(profileName: String) -> Bool {
        guard AXIsProcessTrusted(), let pid = safariPID else { return false }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func children(_ element: AXUIElement) -> [AXUIElement] {
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
            return value as? [AXUIElement] ?? []
        }
        func title(_ element: AXUIElement) -> String {
            var value: CFTypeRef?
            AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
            return value as? String ?? ""
        }
        var bar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &bar) == .success,
              let bar, CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        // Apple, Safari, File: the menus keep their places in every language.
        let menus = children(bar as! AXUIElement)
        guard menus.count > 2, let file = children(menus[2]).first else { return false }
        for item in children(file) {
            guard let submenu = children(item).first else { continue }
            let items = children(submenu)
            let titles = items.map(title)
            guard let i = Self.profileMenuItem(named: profileName, in: titles) else { continue }
            return AXUIElementPerformAction(items[i], kAXPressAction as CFString) == .success
        }
        return false
    }

    /// Which of a submenu's items opens a window of the profile `name`: the one whose title is the
    /// name inside wording another item shares ("New … Window", in any language), so that "work"
    /// doesn't pick "New work 2 Window".
    nonisolated static func profileMenuItem(named name: String, in titles: [String]) -> Int? {
        guard !name.isEmpty else { return nil }
        let matches = titles.indices.filter { i in
            var search = titles[i].startIndex..<titles[i].endIndex
            while let range = titles[i].range(of: name, range: search) {
                let prefix = titles[i][..<range.lowerBound], suffix = titles[i][range.upperBound...]
                let shared = titles.indices.contains { j in
                    j != i && titles[j].count > prefix.count + suffix.count
                        && titles[j].hasPrefix(prefix) && titles[j].hasSuffix(suffix)
                }
                if shared && !(prefix.isEmpty && suffix.isEmpty) { return true }
                search = titles[i].index(after: range.lowerBound)..<titles[i].endIndex
            }
            return false
        }
        return matches.count == 1 ? matches[0] : nil
    }

    /// Window server and AX rects use a top-left origin on the primary display; Cocoa uses bottom-left.
    func cocoaRect(_ r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.minY - r.height, width: r.width, height: r.height)
    }

    // MARK: Switching tabs

    /// Switches Safari's front window to `tab` with one raw Apple Event, the fastest route (about
    /// 30ms quicker than messaging the extension). If Automation is denied, or the tab has moved
    /// since the extension last reported its position, the extension switches by tab id instead.
    /// The Apple Event goes out from a background queue, so the main thread stays free for the
    /// switcher's animation and the next key press.
    func activate(tab: TabInfo, profile: String) {
        let start = DispatchTime.now()
        guard tab.index >= 0, !tab.url.isEmpty, automationAllowed != false else {
            activateWithExtension(tab: tab, profile: profile)
            return
        }
        Task.immediate {
            let switched = await events.switchTo(index: tab.index + 1, url: tab.url)
            if switched { logSwitch(since: start) } else { activateWithExtension(tab: tab, profile: profile) }
        }
    }

    /// Closes `tab` in Safari's front window: one Apple Event that closes it only if it's still
    /// at its place with its page, or the extension by tab id otherwise.
    func close(tab: TabInfo, profile: String) {
        guard tab.index >= 0, !tab.url.isEmpty, automationAllowed != false else {
            return closeWithExtension(tab: tab, profile: profile)
        }
        Task.immediate {
            if await !events.close(index: tab.index + 1, url: tab.url) { closeWithExtension(tab: tab, profile: profile) }
        }
    }

    /// Mutes or unmutes `tab`, through the extension: Safari's scripting has no mute.
    func setMuted(tab: TabInfo, profile: String, muted: Bool) {
        SFSafariApplication.dispatchMessage(
            withName: "mute", toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["tabId": tab.id, "profile": profile, "muted": muted]
        ) { @Sendable error in
            if let error { log.error("dispatch mute failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private func closeWithExtension(tab: TabInfo, profile: String) {
        SFSafariApplication.dispatchMessage(
            withName: "close", toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["tabId": tab.id, "profile": profile]
        ) { @Sendable error in
            if let error { log.error("dispatch close failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    private func logSwitch(since start: DispatchTime) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        log.debug("switched in \(ms, privacy: .public)ms")
    }

    private func activateWithExtension(tab: TabInfo, profile: String) {
        SFSafariApplication.dispatchMessage(
            withName: "activate",
            toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["tabId": tab.id, "profile": profile]
        ) { @Sendable error in
            if let error { log.error("dispatch activate failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Safari's ordinary next/previous tab, used where Tabby has no recent-tab list.
    func cycleInTabOrder(reverse: Bool) {
        guard automationAllowed != false else { return }
        Task.immediate { await events.cycle(reverse: reverse) }
    }

    /// nil until known. Asking ahead of time keeps the one-time consent prompt out of a switch.
    /// Whether macOS lets tabby control Safari; nil until known.
    private(set) var automationAllowed: Bool? {
        didSet {
            events.allowed.withLock { $0 = automationAllowed }
            if automationAllowed != oldValue { onAutomationChange?() }
        }
    }
    var onAutomationChange: (() -> Void)?

    enum AutomationState { case allowed, denied, notAsked }

    /// Whether Tabby may send Safari Apple Events. With `ask`, macOS shows its one-time consent
    /// prompt (Safari is launched in the background first, since only a running app can be asked).
    func automationState(ask: Bool, completion: @escaping @MainActor @Sendable (AutomationState) -> Void) {
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
        if ask, !isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.automationState(ask: true, completion: completion) }
            }
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
            DispatchQueue.main.async {
                switch status {
                case noErr:
                    self.automationAllowed = true
                    completion(.allowed)
                case OSStatus(errAEEventNotPermitted):
                    self.automationAllowed = false
                    completion(.denied)
                default:
                    completion(.notAsked)
                }
            }
        }
    }

    func checkAutomationPermission() {
        guard automationAllowed == nil else { return }
        DispatchQueue.global(qos: .utility).async {
            let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
            DispatchQueue.main.async {
                if status == noErr { self.automationAllowed = true }
                else if status == OSStatus(errAEEventNotPermitted) { self.automationAllowed = false }
                log.info("automation permission status \(status)")
            }
        }
    }

    /// The keys the extension's handler seals files with (see `Sealed`), from the store.
    var handlerKeys: () -> [String: String] = { [:] }

    /// Tells the running extension the settings it uses, and hands its handler tabby's keys: at
    /// launch, when a setting changes, and when the handler asks. Not while Safari isn't running
    /// (the message would open it).
    func sendHello() {
        guard Self.safariStart > 0 else { return }
        var info: [String: Any] = handlerKeys()
        info["autoPiP"] = Settings.autoPictureInPicture
        info["thumbnails"] = Settings.thumbnails
        info["hideText"] = Settings.hideThumbnailText
        info["noThumbnails"] = Settings.sitesWithoutThumbnails
        SFSafariApplication.dispatchMessage(
            withName: "hello", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: info
        ) { @Sendable error in
            if let error { log.error("dispatch hello failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Asks the extension to refresh the current tab's thumbnail.
    func requestCapture(profile: String) {
        SFSafariApplication.dispatchMessage(
            withName: "capture", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: ["profile": profile],
            completionHandler: nil)
    }

    /// The URL of the current tab in Safari's front window, straight from Safari, and with
    /// `title` its title. Nils without Safari control; no URL for a page without one (such as the
    /// Start Page).
    func currentPage(title: Bool) async -> (url: String?, title: String?) {
        guard automationAllowed == true else { return (nil, nil) }
        return await events.currentPage(title: title)
    }
}
