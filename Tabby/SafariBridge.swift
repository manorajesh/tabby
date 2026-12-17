import AppKit
import ApplicationServices
import SafariServices
import os

nonisolated let log = Logger(subsystem: Shared.appBundleID, category: "app")

/// Everything that talks to Safari itself: frontmost tracking, the focused window's frame via
/// Accessibility, and telling the extension which tab to activate.
final class SafariBridge {
    nonisolated static let bundleID = "com.apple.Safari"

    private(set) var safariPID: pid_t?
    private(set) var extensionEnabled = false
    var onFrontmostChange: ((Bool) -> Void)?
    var onExtensionStateChange: (() -> Void)?
    /// Safari has just opened.
    var onLaunch: (() -> Void)?

    init() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == Self.bundleID { self?.onLaunch?() }
        }
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated { self?.frontmostChanged(app) }
        }
        frontmostChanged(NSWorkspace.shared.frontmostApplication)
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

    /// Window server and AX rects use a top-left origin on the primary display; Cocoa uses bottom-left.
    private func cocoaRect(_ r: CGRect) -> NSRect {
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
        switchQueue.async {
            let switched = self.switchTo(index: tab.index + 1, expectedURL: tab.url)
            DispatchQueue.main.async {
                if switched { self.logSwitch(since: start) } else { self.activateWithExtension(tab: tab, profile: profile) }
            }
        }
    }

    /// Closes `tab` in Safari's front window: one Apple Event that closes it only if it's still
    /// at its place with its page, or the extension by tab id otherwise.
    func close(tab: TabInfo, profile: String) {
        guard tab.index >= 0, !tab.url.isEmpty, automationAllowed != false else {
            return closeWithExtension(tab: tab, profile: profile)
        }
        switchQueue.async {
            let window = Self.frontWindow
            let match = Self.tab(where: [("pidx", NSAppleEventDescriptor(int32: Int32(tab.index + 1))),
                                         ("pURL", NSAppleEventDescriptor(string: tab.url))], in: window)
            let close = Self.event("core", "clos")
            close.setParam(match, forKeyword: keyDirectObject)
            let closed = self.perform(close)
            if !closed { DispatchQueue.main.async { self.closeWithExtension(tab: tab, profile: profile) } }
        }
    }

    /// Mutes or unmutes `tab`, through the extension: Safari's scripting has no mute.
    func setMuted(tab: TabInfo, profile: String, muted: Bool) {
        SFSafariApplication.dispatchMessage(
            withName: "mute", toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["tabId": tab.id, "profile": profile, "muted": muted]
        ) { error in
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

    private let switchQueue = DispatchQueue(label: "dev.mano.tabby.switch", qos: .userInteractive)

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
        switchQueue.async {
            let window = Self.frontWindow
            guard let count = self.send(Self.countTabs(in: window))?.int32Value, count > 1,
                  let current = self.send(Self.get(Self.property("pidx", of: Self.property("cTab", of: window))))?.int32Value
            else { return }
            let next = ((Int(current) - 1 + (reverse ? -1 : 1)) % Int(count) + Int(count)) % Int(count) + 1
            _ = self.send(Self.set(Self.property("cTab", of: window), to: Self.tab(next, of: window)))
        }
    }

    /// nil until known. Asking ahead of time keeps the one-time consent prompt out of a switch.
    /// Whether macOS lets tabby control Safari; nil until known.
    private(set) var automationAllowed: Bool? {
        didSet { if automationAllowed != oldValue { onAutomationChange?() } }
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

    /// Tells the running extension the settings it uses; it asks for them itself when it starts.
    func sendSettings() {
        SFSafariApplication.dispatchMessage(
            withName: "settings", toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["autoPiP": Settings.autoPictureInPicture]
        ) { error in
            if let error { log.error("dispatch settings failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Asks the extension to refresh the current tab's thumbnail.
    func requestCapture() {
        SFSafariApplication.dispatchMessage(
            withName: "capture", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: nil, completionHandler: nil)
    }

    /// The URL of the current tab in Safari's front window, straight from Safari. Nil without
    /// Safari control, or for a page with no URL (such as the Start Page).
    func currentURL() -> String? {
        guard automationAllowed == true,
              let url = send(Self.get(Self.property("pURL", of: Self.property("cTab", of: Self.frontWindow))))?.stringValue,
              !url.isEmpty else { return nil }
        return url
    }

    /// The current tab's title in Safari's front window; nil without Safari control.
    func currentTitle() -> String? {
        guard automationAllowed == true,
              let title = send(Self.get(Self.property("pnam", of: Self.property("cTab", of: Self.frontWindow))))?.stringValue
        else { return nil }
        return title
    }

    // MARK: Raw Apple Events
    //
    // Built by hand instead of compiling AppleScript: on macOS 27 every AppleScript compile runs
    // an in-process XProtect scan whose YARA rules stay cached (~12 MB) for the process lifetime.

    /// One round trip: Safari makes current the tab at `index` only if it still shows
    /// `expectedURL`, and replies with an error when no tab matches.
    nonisolated private func switchTo(index: Int, expectedURL: String) -> Bool {
        let window = Self.frontWindow
        let match = Self.tab(where: [("pidx", NSAppleEventDescriptor(int32: Int32(index))),
                                     ("pURL", NSAppleEventDescriptor(string: expectedURL))], in: window)
        return perform(Self.set(Self.property("cTab", of: window), to: match))
    }

    /// Sends a command and reports whether Safari carried it out.
    nonisolated private func perform(_ event: NSAppleEventDescriptor) -> Bool {
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            let error = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0
            if error != 0 { log.info("apple event refused: \(error)") }
            return error == 0
        } catch {
            let code = (error as NSError).code
            if code == Int(errAEEventNotPermitted) { DispatchQueue.main.async { self.automationAllowed = false } }
            log.error("apple event failed: \(code)")
            return false
        }
    }

    /// Safe off the main thread: the permission is only read and changed on main.
    nonisolated func send(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        if Thread.isMainThread, MainActor.assumeIsolated({ automationAllowed == false }) { return nil }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            return reply.paramDescriptor(forKeyword: keyDirectObject) ?? reply
        } catch {
            let code = (error as NSError).code
            if code == Int(errAEEventNotPermitted) {
                if Thread.isMainThread { MainActor.assumeIsolated { automationAllowed = false } }
                else { DispatchQueue.main.async { self.automationAllowed = false } }
            }
            log.error("apple event failed: \(code)")
            return nil
        }
    }

    nonisolated static func code(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    nonisolated static func specifier(_ want: String, form: String, data: NSAppleEventDescriptor,
                                  in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeObjectSpecifier)!
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return spec
    }

    nonisolated private static var frontWindow: NSAppleEventDescriptor {
        specifier("cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: .null())
    }

    nonisolated private static func tab(_ index: Int, of window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("bTab", form: "indx", data: NSAppleEventDescriptor(int32: Int32(index)), in: window)
    }

    /// `first tab of window whose p1 = v1 and p2 = v2 …`, resolved by Safari in one request.
    nonisolated static func tab(where tests: [(property: String, value: NSAppleEventDescriptor)],
                    in window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let examined = NSAppleEventDescriptor(descriptorType: typeObjectBeingExamined, data: nil)!
        let terms = NSAppleEventDescriptor.list()
        for (i, test) in tests.enumerated() {
            let comparison = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeCompDescriptor)!
            comparison.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(kAEEquals)), forKeyword: AEKeyword(keyAECompOperator))
            comparison.setDescriptor(property(test.property, of: examined), forKeyword: AEKeyword(keyAEObject1))
            comparison.setDescriptor(test.value, forKeyword: AEKeyword(keyAEObject2))
            terms.insert(comparison, at: i + 1)
        }
        let all = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeLogicalDescriptor)!
        all.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(kAEAND)), forKeyword: AEKeyword(keyAELogicalOperator))
        all.setDescriptor(terms, forKeyword: AEKeyword(keyAELogicalTerms))
        let matching = specifier("bTab", form: "test", data: all, in: window)
        return specifier("bTab", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: matching)
    }

    nonisolated static func property(_ name: String, of object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("prop", form: "prop", data: NSAppleEventDescriptor(typeCode: code(name)), in: object)
    }

    nonisolated static func event(_ eventClass: String, _ id: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: code(eventClass), eventID: code(id),
                               targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    nonisolated static func get(_ object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "getd")
        e.setParam(object, forKeyword: keyDirectObject)
        return e
    }

    nonisolated static func set(_ object: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "setd")
        e.setParam(object, forKeyword: keyDirectObject)
        e.setParam(value, forKeyword: code("data"))
        return e
    }

    nonisolated private static func countTabs(in window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "cnte")
        e.setParam(window, forKeyword: keyDirectObject)
        e.setParam(NSAppleEventDescriptor(typeCode: code("bTab")), forKeyword: code("kocl"))
        return e
    }
}
