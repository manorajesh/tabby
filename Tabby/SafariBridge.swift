import AppKit
import ApplicationServices
import SafariServices
import os

let log = Logger(subsystem: Shared.appBundleID, category: "app")

/// Everything that talks to Safari itself: frontmost tracking, the focused window's frame via
/// Accessibility, and telling the extension which tab to activate.
final class SafariBridge {
    static let bundleID = "com.apple.Safari"

    private(set) var safariPID: pid_t?
    private(set) var extensionEnabled = false
    var onFrontmostChange: ((Bool) -> Void)?
    var onExtensionStateChange: (() -> Void)?

    init() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) {
            [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.frontmostChanged(app)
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

    func refreshExtensionState() {
        SFSafariExtensionManager.getStateOfSafariExtension(withIdentifier: Shared.extensionBundleID) { state, error in
            DispatchQueue.main.async {
                let enabled = state?.isEnabled ?? false
                if let error { log.error("extension state: \(error.localizedDescription, privacy: .public)") }
                guard enabled != self.extensionEnabled else { return }
                self.extensionEnabled = enabled
                self.onExtensionStateChange?()
            }
        }
    }

    func showExtensionSettings() {
        SFSafariApplication.showPreferencesForExtension(withIdentifier: Shared.extensionBundleID) { error in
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

    /// Switches Safari's front window to `tab` with raw Apple Events, the fastest route (about
    /// 30ms quicker than messaging the extension). If Automation is denied, or the tab has moved
    /// since the extension last reported its position, the extension switches by tab id instead.
    func activate(tab: TabInfo, profile: String) {
        let start = DispatchTime.now()
        if switchByIndex(tab.index + 1, expectedURL: tab.url) {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            log.debug("switched in \(ms, privacy: .public)ms")
            return
        }
        SFSafariApplication.dispatchMessage(
            withName: "activate",
            toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["tabId": tab.id, "profile": profile]
        ) { error in
            if let error { log.error("dispatch activate failed: \(error.localizedDescription, privacy: .public)") }
        }
    }

    /// Safari's ordinary next/previous tab, used where Tabby has no recent-tab list.
    func cycleInTabOrder(reverse: Bool) {
        let window = Self.frontWindow
        guard let count = send(Self.countTabs(in: window))?.int32Value, count > 1,
              let current = send(Self.get(Self.property("pidx", of: Self.property("cTab", of: window))))?.int32Value
        else { return }
        let next = ((Int(current) - 1 + (reverse ? -1 : 1)) % Int(count) + Int(count)) % Int(count) + 1
        _ = send(Self.set(Self.property("cTab", of: window), to: Self.tab(next, of: window)))
    }

    /// nil until known. Asking ahead of time keeps the one-time consent prompt out of a switch.
    private var automationAllowed: Bool?

    enum AutomationState { case allowed, denied, notAsked }

    /// Whether Tabby may send Safari Apple Events. With `ask`, macOS shows its one-time consent
    /// prompt (Safari is launched in the background first, since only a running app can be asked).
    func automationState(ask: Bool, completion: @escaping (AutomationState) -> Void) {
        let isRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).isEmpty
        if ask, !isRunning, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleID) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.automationState(ask: true, completion: completion) }
            }
            return
        }
        let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
        DispatchQueue.global(qos: .userInitiated).async {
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
        let target = NSAppleEventDescriptor(bundleIdentifier: Self.bundleID)
        DispatchQueue.global(qos: .utility).async {
            let status = AEDeterminePermissionToAutomateTarget(target.aeDesc, typeWildCard, typeWildCard, true)
            DispatchQueue.main.async {
                if status == noErr { self.automationAllowed = true }
                else if status == OSStatus(errAEEventNotPermitted) { self.automationAllowed = false }
                log.info("automation permission status \(status)")
            }
        }
    }

    /// Asks the extension to refresh the current tab's thumbnail.
    func requestCapture() {
        SFSafariApplication.dispatchMessage(
            withName: "capture", toExtensionWithIdentifier: Shared.extensionBundleID, userInfo: nil, completionHandler: nil)
    }

    // MARK: Raw Apple Events
    //
    // Built by hand instead of compiling AppleScript: on macOS 27 every AppleScript compile runs
    // an in-process XProtect scan whose YARA rules stay cached (~12 MB) for the process lifetime.

    private func switchByIndex(_ index: Int, expectedURL: String) -> Bool {
        let tab = Self.tab(index, of: Self.frontWindow)
        guard let url = send(Self.get(Self.property("pURL", of: tab)))?.stringValue, url == expectedURL else {
            return false
        }
        return send(Self.set(Self.property("cTab", of: Self.frontWindow), to: tab)) != nil
    }

    func send(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        guard automationAllowed != false else { return nil }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            return reply.paramDescriptor(forKeyword: keyDirectObject) ?? reply
        } catch {
            let code = (error as NSError).code
            if code == Int(errAEEventNotPermitted) { automationAllowed = false }
            log.error("apple event failed: \(code)")
            return nil
        }
    }

    static func code(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    static func specifier(_ want: String, form: String, data: NSAppleEventDescriptor,
                                  in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeObjectSpecifier)!
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return spec
    }

    static let frontWindow = specifier("cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1),
                                               in: .null())

    static func tab(_ index: Int, of window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("bTab", form: "indx", data: NSAppleEventDescriptor(int32: Int32(index)), in: window)
    }

    static func property(_ name: String, of object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("prop", form: "prop", data: NSAppleEventDescriptor(typeCode: code(name)), in: object)
    }

    static func event(_ eventClass: String, _ id: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: code(eventClass), eventID: code(id),
                               targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    static func get(_ object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "getd")
        e.setParam(object, forKeyword: keyDirectObject)
        return e
    }

    static func set(_ object: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "setd")
        e.setParam(object, forKeyword: keyDirectObject)
        e.setParam(value, forKeyword: code("data"))
        return e
    }

    // MARK: Command bar

    /// Closes the front window's current tab if it's still the empty new tab the command bar
    /// opened (no address yet, or the Start Page).
    func closeFrontTabIfNew() {
        let tab = Self.property("cTab", of: Self.frontWindow)
        let url = send(Self.get(Self.property("pURL", of: tab)))?.stringValue ?? ""
        guard url.isEmpty || url.hasPrefix("favorites:") || url == "about:blank" else { return }
        let close = Self.event("core", "clos")
        close.setParam(tab, forKeyword: keyDirectObject)
        _ = send(close)
    }

    struct OpenTab {
        let windowID: Int
        let index: Int       // 1-based, in its window
        let title: String
        let url: String
    }

    private static let all = NSAppleEventDescriptor(descriptorType: typeAbsoluteOrdinal, bytes: [kAEAll],
                                                    length: MemoryLayout<OSType>.size)!

    /// Every tab of every Safari window (all profiles), in three round trips.
    func openTabs() -> [OpenTab] {
        let windows = Self.specifier("cwin", form: "indx", data: Self.all, in: .null())
        let tabs = Self.specifier("bTab", form: "indx", data: Self.all, in: windows)
        func list(_ d: NSAppleEventDescriptor?) -> [NSAppleEventDescriptor] {
            guard let d else { return [] }
            return (0..<d.numberOfItems).compactMap { d.atIndex($0 + 1) }
        }
        let ids = list(send(Self.get(Self.property("ID  ", of: windows))))
        let names = list(send(Self.get(Self.property("pnam", of: tabs))))
        let urls = list(send(Self.get(Self.property("pURL", of: tabs))))
        guard ids.count == names.count, ids.count == urls.count else { return [] }
        var result: [OpenTab] = []
        for (w, id) in ids.enumerated() {
            let n = list(names[w]), u = list(urls[w])
            for i in 0..<min(n.count, u.count) {
                result.append(OpenTab(windowID: Int(id.int32Value), index: i + 1,
                                      title: n[i].stringValue ?? "", url: u[i].stringValue ?? ""))
            }
        }
        return result
    }

    /// Opens `url` in a new tab at the end of the front window and shows it.
    func openInNewTab(_ url: String) {
        let window = Self.frontWindow
        let props = NSAppleEventDescriptor.record()
        props.setDescriptor(NSAppleEventDescriptor(string: url), forKeyword: Self.code("pURL"))
        let make = Self.event("core", "crel")
        make.setParam(NSAppleEventDescriptor(typeCode: Self.code("bTab")), forKeyword: Self.code("kocl"))
        make.setParam(Self.endOfTabs(window), forKeyword: Self.code("insh"))
        make.setParam(props, forKeyword: Self.code("prdt"))
        guard let tab = send(make) else { return }
        _ = send(Self.set(Self.property("cTab", of: window), to: tab))
    }

    /// Switches to tab `index` of window `windowID` and brings that window forward.
    func showTab(windowID: Int, index: Int) {
        let window = Self.specifier("cwin", form: "ID  ", data: NSAppleEventDescriptor(int32: Int32(windowID)), in: .null())
        _ = send(Self.set(Self.property("cTab", of: window), to: Self.tab(index, of: window)))
        _ = send(Self.set(Self.property("pidx", of: window), to: NSAppleEventDescriptor(int32: 1)))
    }

    /// "end of tabs of <window>" as an insertion location.
    private static func endOfTabs(_ window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let location = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeInsertionLoc)!
        let tabs = specifier("bTab", form: "indx", data: all, in: window)
        location.setDescriptor(tabs, forKeyword: keyAEObject)
        location.setDescriptor(NSAppleEventDescriptor(enumCode: kAEEnd), forKeyword: keyAEPosition)
        return location
    }

    private static func countTabs(in window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "cnte")
        e.setParam(window, forKeyword: keyDirectObject)
        e.setParam(NSAppleEventDescriptor(typeCode: code("bTab")), forKeyword: code("kocl"))
        return e
    }
}
