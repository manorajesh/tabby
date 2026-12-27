import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Collapses Safari's vertical tabs to icons and opens them again (Safari 27.3 and later). Safari has
/// no command for it, only the divider beside the tabs, which Accessibility can move. Let go
/// anywhere, the divider settles by itself: at the icons' width, or at the narrowest Safari allows
/// with titles or wider.
nonisolated enum VerticalTabs {
    enum Outcome { case toggled, found, noVerticalTabs, failed }

    /// Icons alone are 52 points wide, and with titles the tabs are never under 210.
    static let widestCollapsed: CGFloat = 130
    static let defaultWidth: CGFloat = 210
    private static let widthKey = "verticalTabsWidth"

    /// One at a time: a second press waits, and finds the tabs as the first left them.
    private static let queue = DispatchQueue(label: "dev.mano.tabby.vertical-tabs", qos: .userInteractive)

    /// Where the divider goes for tabs now `width` wide, and the width to open them to next time.
    static func toggle(width: CGFloat, remembered: CGFloat) -> (divider: CGFloat, remembered: CGFloat) {
        guard width > widestCollapsed else { return (max(remembered, defaultWidth), remembered) }
        return (0, width)
    }

    /// Toggles the tabs of Safari's front window, off the main thread: each step is a call to Safari.
    static func toggle(pid: pid_t) async -> Outcome { await reach(pid: pid, toggling: true) }

    /// `.found` if Safari's front window has vertical tabs, with no sheet over it.
    static func look(pid: pid_t) async -> Outcome { await reach(pid: pid, toggling: false) }

    private static func reach(pid: pid_t, toggling: Bool) async -> Outcome {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: reachNow(pid: pid, toggling: toggling)) }
        }
    }

    private static func reachNow(pid: pid_t, toggling: Bool) -> Outcome {
        // An unanswered call isn't a window without vertical tabs.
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
        func role(_ element: AXUIElement) -> String? { value(kAXRoleAttribute, of: element) as? String }

        guard let window = value(kAXFocusedWindowAttribute, of: AXUIElementCreateApplication(pid)),
              CFGetTypeID(window) == AXUIElementGetTypeID() else { return stalled ? .failed : .noVerticalTabs }
        let parts = children(window as! AXUIElement)
        // A sheet, such as Save As, has the keyboard.
        guard !parts.contains(where: { role($0) == kAXSheetRole }),
              let split = parts.first(where: { role($0) == kAXSplitGroupRole }) else { return stalled ? .failed : .noVerticalTabs }
        // Only vertical tabs sit beside the page, with their divider right after them.
        let panes = children(split)
        guard let tabs = panes.firstIndex(where: { (value(kAXIdentifierAttribute, of: $0) as? String)?.hasPrefix("TabBar?") == true }),
              panes.indices.contains(tabs + 1), role(panes[tabs + 1]) == kAXSplitterRole
        else { return stalled ? .failed : .noVerticalTabs }
        guard toggling else { return .found }

        var size = CGSize.zero
        guard let sizeValue = value(kAXSizeAttribute, of: panes[tabs]), CFGetTypeID(sizeValue) == AXValueGetTypeID(),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return .failed }
        let next = toggle(width: size.width, remembered: UserDefaults.standard.double(forKey: widthKey))
        UserDefaults.standard.set(next.remembered, forKey: widthKey)
        let status = AXUIElementSetAttributeValue(panes[tabs + 1], kAXValueAttribute as CFString, next.divider as CFNumber)
        if status != .success { log.error("vertical tabs: \(status.rawValue)") }
        return status == .success || status == .cannotComplete ? .toggled : .failed
    }

    /// Gives Safari the Command-S tabby took, for the page or Save As. Sent to the process itself, it
    /// doesn't come back as tabby's hot key.
    static func passOnCommandS(key: Int, to pid: pid_t) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: down)
            event?.flags = .maskCommand
            event?.postToPid(pid)
        }
    }
}
