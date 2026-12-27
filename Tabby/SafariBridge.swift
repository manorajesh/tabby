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
            [weak self] message in
            // A second copy of Safari can quit while the user's stays open.
            let quit = message.application.processIdentifier
            guard message.application.bundleIdentifier == Self.bundleID,
                  !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID)
                      .contains(where: { $0.processIdentifier != quit && !$0.isTerminated }) else { return }
            self?.onQuit?()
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

    var isFrontmost: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Self.bundleID }

    /// For an action from the Shortcuts app, which can come before Safari was ever in front: finds
    /// the running Safari and whether tabby may control it, asking if macOS never has. nil if
    /// Safari isn't open.
    func controlForAction() async -> AutomationState? {
        guard let safari = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first else { return nil }
        safariPID = safari.processIdentifier
        return await withCheckedContinuation { done in
            automationState(ask: mayPromptForAutomation()) { done.resume(returning: $0) }
        }
    }

    // MARK: Accessibility

    struct WindowInfo {
        let frame: NSRect   // Cocoa coordinates
        let title: String?
    }

    /// Frame (and, when Accessibility happens to be allowed, title) of Safari's front window.
    /// Tabby never asks for Accessibility for this; the window list gives the frame without any permission.
    func focusedWindow() -> WindowInfo? {
        guard let pid = safariPID else { return nil }
        if Self.accessibilityAllowed, let info = axFocusedWindow(pid: pid) { return info }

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

    /// Whether tabby may use Accessibility with Safari. macOS 27.3 can allow it for some apps only.
    /// Never remembers: the user can change it at any time.
    static var accessibilityAllowed: Bool { accessibilityAllowed(asking: false) }

    /// Has macOS ask for Accessibility if it isn't allowed. Only for turning on what can't work without.
    static func askForAccessibility() { _ = accessibilityAllowed(asking: true) }

    private static func accessibilityAllowed(asking: Bool) -> Bool {
        // kAXTrustedCheckOptionPrompt by its value: the constant is a global variable, which Swift 6 won't read.
        var options: [String: Any] = ["AXTrustedCheckOptionPrompt": asking]
        if #available(macOS 27.3, *) {
            // kAXTrustedCheckOptionTargetBundleIdentifier by its value: SDKs before 27.3, such as the one
            // GitHub builds with, don't have the name.
            options["AXTrustedCheckOptionTargetBundleIdentifier"] = bundleID
        }
        return AXIsProcessTrustedWithOptions(options as CFDictionary)
    }

    private func axFocusedWindow(pid: pid_t) -> WindowInfo? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.2)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.2)   // each element has its own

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
    /// its extension isn't running before that. Needs Accessibility, which tabby doesn't ask for here;
    /// false without it, or if Safari has no such menu item. Reading the menus takes a call to
    /// Safari for each item, so it's done off the main thread.
    func openWindowFromMenu(profileName: String) async -> Bool {
        guard Self.accessibilityAllowed, let pid = safariPID else { return false }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                done.resume(returning: Self.pressNewWindow(profileName: profileName, pid: pid))
            }
        }
    }

    nonisolated private static func pressNewWindow(profileName: String, pid: pid_t) -> Bool {
        // Once Safari stops answering, the rest isn't asked for: every call would wait again.
        var stalled = false
        func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
            guard !stalled else { return nil }
            AXUIElementSetMessagingTimeout(element, 0.5)
            var value: CFTypeRef?
            stalled = AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .cannotComplete
            return value
        }
        func children(_ element: AXUIElement) -> [AXUIElement] {
            value(kAXChildrenAttribute, of: element) as? [AXUIElement] ?? []
        }
        guard let bar = value(kAXMenuBarAttribute, of: AXUIElementCreateApplication(pid)),
              CFGetTypeID(bar) == AXUIElementGetTypeID() else { return false }
        // Apple, Safari, File: the menus keep their places in every language.
        let menus = children(bar as! AXUIElement)
        guard menus.count > 2, let file = children(menus[2]).first else { return false }
        for item in children(file) {
            guard let submenu = children(item).first else { continue }
            let items = children(submenu)
            let titles = items.map { value(kAXTitleAttribute, of: $0) as? String ?? "" }
            guard !stalled, let i = profileMenuItem(named: profileName, in: titles) else { continue }
            // Safari can still be opening the window when the call gives up waiting: that isn't a
            // failure, and the caller waits for the window.
            let pressed = AXUIElementPerformAction(items[i], kAXPressAction as CFString)
            return pressed == .success || pressed == .cannotComplete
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
    /// The same flip turns either into the other.
    func cocoaRect(_ r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.minY - r.height, width: r.width, height: r.height)
    }

    // MARK: Switching tabs

    /// Switches Safari's front window to `tab` with one raw Apple Event, the fastest route (about
    /// 30ms quicker than messaging the extension). If Automation is denied, or the tab has moved
    /// since the extension last reported its position, the extension switches by tab id instead,
    /// but only while Safari's front window can be the one the tab is in: it shows one of `front`,
    /// or `tab` itself, if Safari switched after all but answered too late. Otherwise `elsewhere`
    /// is called, and no window behind the front one changes its tab.
    /// The Apple Event goes out from a background queue, so the main thread stays free for the
    /// switcher's animation and the next key press.
    func activate(tab: TabInfo, front: [TabInfo], profile: String, elsewhere: @escaping () -> Void) {
        let start = DispatchTime.now()
        guard automationAllowed != false else {
            activateWithExtension(tab: tab, profile: profile)
            return
        }
        Task.immediate {
            if let window = tab.otherWindow {
                if await !events.switchTo(index: tab.index + 1, url: tab.url, inWindow: window) { NSSound.beep() }
            } else if tab.index >= 0, !tab.url.isEmpty, await events.switchTo(index: tab.index + 1, url: tab.url) {
                logSwitch(since: start)
            } else if tab.id < 0 {
                // Found by searching: the extension doesn't know it, but it may only have moved.
                if await !events.switchTo(url: tab.url) { NSSound.beep() }
            } else if let page = await events.currentPage(title: true), !page.canBe(oneOf: front), !page.matches(tab) {
                elsewhere()
            } else {
                activateWithExtension(tab: tab, profile: profile)
            }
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

    /// Safari's ordinary next/previous tab, used where Tabby has no recent-tab list. Only Safari
    /// itself can do that, so without Safari control the key does nothing, and tabby says why.
    func cycleInTabOrder(reverse: Bool) {
        Task.immediate {
            await events.cycle(reverse: reverse)
            if controlIsOff { onControlNeeded?("⌃Tab") }
        }
    }

    /// Called with the shortcut that can't work because Safari control is off.
    var onControlNeeded: ((String) -> Void)?

    /// Whether macOS is known not to let tabby control Safari, from the moment Safari says so.
    var controlIsOff: Bool { events.allowed.withLock { $0 } == false }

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

    /// Whether macOS's consent prompt may come up now: not before the setup guide has explained it.
    var mayPromptForAutomation: () -> Bool = { false }

    /// Asking ahead of time keeps the one-time consent prompt out of a switch. Once turned down,
    /// tabby only looks whether the user has allowed it since.
    func checkAutomationPermission() {
        guard automationAllowed != true else { return }
        let ask = automationAllowed == nil && mayPromptForAutomation()
        DispatchQueue.global(qos: .utility).async {
            let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, ask)
            DispatchQueue.main.async {
                if status == noErr { self.automationAllowed = true }
                else if status == OSStatus(errAEEventNotPermitted) { self.automationAllowed = false }
                log.info("automation permission status \(status)")
            }
        }
    }

    /// The keys the extension's handler seals files with (see `Sealed`), from the store.
    var handlerKeys: () -> [String: String] = { [:] }
    /// The tabs each profile used last before Safari quit (see `RecentTabs`), from the store.
    var recentTabs: () -> [String: [String: Any]] = { [:] }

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
        let recent = recentTabs()
        if !recent.isEmpty { info["recent"] = recent }
        SFSafariApplication.dispatchMessage(
            withName: "hello", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: info
        ) { @Sendable error in
            if let error { log.error("dispatch hello failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// The tabs of Safari's front window, for the switcher's search; nil without Safari control.
    func openTabs() async -> [OpenTab]? {
        guard automationAllowed == true else { return nil }
        return await events.openTabs()
    }

    /// Every window with its tabs, for the same.
    func openWindows() async -> [OpenWindow]? {
        guard automationAllowed == true else { return nil }
        return await events.openWindows()
    }

    /// Asks the extension to refresh the current tab's thumbnail.
    func requestCapture(profile: String) {
        SFSafariApplication.dispatchMessage(
            withName: "capture", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: ["profile": profile],
            completionHandler: nil)
    }

    /// The current tab in Safari's front window, straight from Safari, and with `title` its title.
    /// nil if Safari couldn't be asked, as without Safari control.
    func currentPage(title: Bool) async -> FrontPage? {
        guard automationAllowed == true else { return nil }
        return await events.currentPage(title: title)
    }
}
