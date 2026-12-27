import AppKit
import ServiceManagement

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        // Hosting unit tests: no hot keys, menu bar item, login item or setup guide.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            app.setActivationPolicy(.prohibited)
            app.run()
            return
        }
        // Turned off last time, but not yet with macOS: a login still opened tabby.
        if LoginItem.finishTurningOffAtLaunch() { exit(0) }
        // Launch at Login is a launch agent, which brings tabby back after a crash; a copy opened any
        // other way hands over to it, so the running copy is always the one launchd watches.
        LoginItem.migrate()
        registerLoginItemOnFirstLaunch()
        if LoginItem.handOffToAgent() || LoginItem.anotherCopyStays() { exit(0) }

        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private let store = TabStore()
    private var lastKeyRequest = Date.distantPast
    let bridge = SafariBridge()
    private lazy var controller = SwitchController(store: store, bridge: bridge)
    private(set) lazy var profiles = ProfileSwitcher(store: store, bridge: bridge)
    private lazy var keys = KeyTap { [weak self] action in
        switch action {
        case .profile(let number): self?.profiles.switchTo(number: number)
        case .copyLink: self?.copyLink()
        case .copyMarkdownLink: self?.copyLink(asMarkdown: true)
        case .toggleVerticalTabs(let key): self?.toggleVerticalTabs(key: key)
        default: self?.controller.handle(action)
        }
    }
    private var statusItem: NSStatusItem?
    private var isReady = false
    private var onboarding: OnboardingWindow?
    private var statusMenu: StatusMenu?
    private let updater = Updater()
    private var toast: CopyToast?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tabby has no windows but must keep listening for Control-Tab.
        ProcessInfo.processInfo.disableAutomaticTermination("tabby listens for Control-Tab")
        // Opened for an action from the Shortcuts app, tabby starts out hidden, and a hidden app's
        // switcher and messages never show.
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        // Mission Control's arrow keys, if a switch was cut short last time.
        SystemShortcuts.resume()

        controller.keys = keys
        // Turning profile shortcuts off brings back any window they hid.
        settingsObservation = Settings.observe { [weak self] _ in
            if !Settings.profileShortcuts { self?.profiles.restoreHiddenWindows() }
            self?.updateStatusIcon()
        }
        store.onChange = { [weak self] in self?.stateChanged() }
        bridge.onFrontmostChange = { [weak self] isSafari in
            guard let self else { return }
            keys.setSafariFrontmost(isSafari)
            if isSafari { updater.checkIfDue() }
        }
        // Timers stand still while the Mac sleeps.
        let workspace = NSWorkspace.shared
        wakeObservation = workspace.notificationCenter.addObserver(of: workspace, for: .didWake) {
            [weak self] _ in self?.updater.checkIfDue()
        }
        sleepObservation = workspace.notificationCenter.addObserver(of: workspace, for: .willSleep) {
            [weak self] _ in self?.controller.endSearch()
        }
        bridge.onExtensionStateChange = { [weak self] in self?.stateChanged() }
        // Windows hidden for profile shortcuts come back when Safari reopens: hide them again.
        bridge.onLaunch = { [weak self] in self?.profiles.safariLaunched() }
        bridge.onQuit = { [weak self] in self?.store.forgetSession() }
        bridge.handlerKeys = { [weak self] in self?.store.handlerKeys ?? [:] }
        bridge.recentTabs = { [weak self] in self?.store.recentForHello() ?? [:] }
        store.onRecentWanted = { [weak self] in self?.bridge.sendHello() }
        // Any process can post the notification behind this: answer at most every two seconds.
        store.onNeedKey = { [weak self] in
            guard let self, -lastKeyRequest.timeIntervalSinceNow > 2 else { return }
            lastKeyRequest = Date()
            bridge.sendHello()
        }
        bridge.sendHello()
        profiles.onFailure = { [weak self] message, frame in self?.say(message, over: frame) }
        bridge.onControlNeeded = { [weak self] shortcut in
            self?.say(.needsSafariControl(for: shortcut), over: self?.bridge.focusedWindow()?.frame)
        }
        // The Shortcuts app and Spotlight list the profiles by name.
        profiles.onListChange = { TabbyShortcuts.updateAppShortcutParameters() }
        TabbyShortcuts.updateAppShortcutParameters()
        profiles.pruneHiddenWindows()
        bridge.onAutomationChange = { [weak self] in self?.updateStatusIcon() }
        bridge.mayPromptForAutomation = { [weak self] in self?.onboarding?.hasReachedSafariControl ?? true }
        let safariInFront = workspace.frontmostApplication?.bundleIdentifier == SafariBridge.bundleID
        keys.setSafariFrontmost(safariInFront)
        bridge.refreshExtensionState()
        stateChanged()

        setUpStatusItem()
        updater.start()
        showOnboardingOnFirstLaunch()
        // Now that it's known whether the setup guide is open.
        if safariInFront { bridge.checkAutomationPermission() }
    }

    /// No Safari window stays hidden after tabby quits.
    func applicationWillTerminate(_ notification: Notification) {
        profiles.restoreHiddenWindowsBeforeQuitting()
        SystemShortcuts.resume()
        LoginItem.finishTurningOff()
    }

    /// Opening Tabby again while it runs (from Finder or Spotlight) brings up the setup guide.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showOnboarding()
        return false
    }

    // MARK: Setup guide

    private func showOnboardingOnFirstLaunch() {
        let key = "didShowOnboarding"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        showOnboarding()
    }

    private func showOnboarding() {
        if onboarding == nil {
            onboarding = OnboardingWindow(bridge: bridge) { [weak self] in
                // Free the window once closed; Tabby otherwise has no windows.
                DispatchQueue.main.async { self?.onboarding = nil }
            }
        }
        onboarding?.present()
    }

    /// Control-Tab is only taken over once the extension is on and has reported tabs, so
    /// Safari's own Control-Tab keeps working until then.
    private func stateChanged() {
        let ready = store.hasState && bridge.extensionEnabled
        if ready != isReady {
            isReady = ready
            log.info("ready=\(ready) (state: \(self.store.hasState), extension: \(self.bridge.extensionEnabled))")
            keys.setReady(ready)
            updateStatusIcon()
        }
        controller.storeChanged()
        profiles.storeChanged()
        updateStatusIcon()
    }

    /// Shows a message over Safari's window. An action from the Shortcuts app can run while another
    /// app is in front, which the pill would only be in the way of: that reports in its own place.
    private func say(_ message: CopyToast.Message, over frame: NSRect?) {
        guard bridge.isFrontmost else { return }
        if toast == nil { toast = CopyToast() }
        toast?.show(message, over: frame)
    }

    // MARK: Vertical tabs

    /// Command-S. The vertical tabs move at once, and the page in front gets the key too: if it turns
    /// out to use it, the tabs go back. A site that used it last time is asked first instead. In a
    /// window without vertical tabs the key is only Safari's and the page's.
    private func toggleVerticalTabs(key: Int) {
        guard let pid = bridge.safariPID else { return }
        // Pressed again before the page has answered: that press is for the tabs alone.
        if askingPage {
            if !tabsWait { tabsMoved.toggle(); Task.immediate { _ = await VerticalTabs.toggle(pid: pid) } }
            return
        }
        askingPage = true
        Task.immediate {
            defer { askingPage = false }
            let window = bridge.focusedWindow()
            let context = isReady ? store.context(windowTitle: window?.title) : nil
            let site = context?.tabs.first.flatMap { Settings.site(of: $0.url) }
            tabsWait = site.map(sitesUsingCommandS.contains) ?? false
            tabsMoved = !tabsWait
            switch tabsWait ? await VerticalTabs.look(pid: pid) : await VerticalTabs.toggle(pid: pid) {
            case .noVerticalTabs:
                if bridge.isFrontmost { VerticalTabs.passOnCommandS(key: key, to: pid) }
                return
            case .failed: return
            case .found, .toggled: break
            }
            var answer: Shared.CommandSAnswer?
            if let context, await page.listen(profile: context.profile, windowId: context.windowId), bridge.isFrontmost {
                answer = await page.press { VerticalTabs.passOnCommandS(key: key, to: pid) }
            }
            log.debug("Command-S: \(answer?.rawValue ?? "no answer", privacy: .public)")
            // Only a page that says so has used it: no answer means nothing.
            let used = answer == .used
            if let site {
                if used { sitesUsingCommandS.insert(site) } else { sitesUsingCommandS.remove(site) }
            }
            if used { say(.pageUsedCommandS, over: window?.frame) }
            if tabsWait ? !used : used && tabsMoved { _ = await VerticalTabs.toggle(pid: pid) }
        }
    }

    private lazy var page = PageCommandS()
    private var askingPage = false
    /// The tabs stay put until the page has answered.
    private var tabsWait = false
    /// Whether the tabs are now the other way than before the press the page was asked about.
    private var tabsMoved = false
    /// Sites that used Command-S when it was last pressed there. Only in memory.
    private var sitesUsingCommandS: Set<String> = []

    // MARK: Copy link

    /// Shift-Command-C: copies the current page's URL and confirms with a toast. Safari's own
    /// answer is exact; when it can't be asked, the extension's last report of the window is used.
    /// Option-Shift-Command-C copies `[title](url)` instead.
    private func copyLink(asMarkdown: Bool = false) {
        let window = bridge.focusedWindow()
        let context = store.context(windowTitle: window?.title)
        let tab = context?.tabs.first
        Task.immediate {
            let answer = await bridge.currentPage(title: asMarkdown)
            let copied = copy(FrontPage.toCopy(safari: answer, reported: tab), asMarkdown: asMarkdown, over: window?.frame)
            guard copied == nil else { return }
            // Without Safari control, a page the extension can't see may well have an address.
            let unknown = bridge.controlIsOff && (tab?.url ?? "").isEmpty
            say(unknown ? .needsSafariControl(for: asMarkdown ? "⌥⇧⌘C" : "⇧⌘C") : .noAddress, over: window?.frame)
        }
    }

    /// Copies the page's link and says so. Returns what was copied, nil for a page without an address.
    func copy(_ page: FrontPage, asMarkdown: Bool, over frame: NSRect?) -> String? {
        guard let address = page.url, !address.isEmpty,
              !address.hasPrefix("safari-resource:"), !address.hasPrefix("favorites:") else { return nil }
        let url = Settings.cleanCopiedLinks ? LinkCleaner.clean(address) : address
        let text = asMarkdown ? MarkdownLink.make(title: page.title ?? "", url: url) : url
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if !asMarkdown { pasteboard.setString(url, forType: .URL) }
        if url == address { say(asMarkdown ? .markdown : .url, over: frame) }
        else { say(asMarkdown ? .cleanMarkdown : .cleanURL, over: frame) }
        return text
    }

    // MARK: Login item

    private static func registerLoginItemOnFirstLaunch() {
        let key = "didRegisterLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        LoginItem.setEnabled(true)
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        updateStatusIcon()
        let menu = StatusMenu(bridge: bridge, isReady: { [weak self] in self?.isReady ?? false },
                              extensionIsOld: { [weak self] in self?.extensionIsOld ?? false },
                              profiles: { [weak self] in
                                  self?.profiles.profiles.map { $0.name ?? "unnamed" } ?? [] },
                              moveProfile: { [weak self] in self?.profiles.moveProfile(from: $0, to: $1) },
                              currentSite: { [weak self] in
                                  guard let self else { return nil }
                                  let tab = store.context(windowTitle: bridge.focusedWindow()?.title)?.tabs.first
                                  return tab.flatMap { Settings.site(of: $0.url) } },
                              showGuide: { [weak self] in self?.showOnboarding() },
                              showAbout: { AppInfo.showAboutPanel() }, updater: updater)
        // A search holds no key, so nothing else would end it.
        menu.onOpen = { [weak self] in self?.controller.endSearch() }
        item.menu = menu.menu
        statusMenu = menu
    }

    /// What needs the user's attention, as the menu explains it; the menu bar icon shows an
    /// exclamation mark while there's anything.
    private var issues: [String] {
        var issues: [String] = []
        if !isReady { issues.append("needs the Safari extension") }
        else if extensionIsOld { issues.append("reopen Safari to finish updating") }
        if Glass.isFallback { issues.append("switcher may look off") }
        if Settings.profileShortcuts, bridge.automationAllowed == false { issues.append("Safari control is off") }
        return issues
    }

    private func updateStatusIcon() {
        guard let button = statusItem?.button else { return }
        let issues = issues
        let warning = !issues.isEmpty
        if warning != showsWarning || button.image == nil {
            showsWarning = warning
            button.image = Self.menuBarIcon(warning: warning)
        }
        var description = warning ? "tabby, " + issues.joined(separator: ", ") : "tabby"
        if AppInfo.isDev { description += ", dev build" }
        button.image?.accessibilityDescription = description
    }

    /// Safari is still running the extension of the tabby that was installed before.
    private var extensionIsOld: Bool {
        store.hasExtension(otherThan: AppInfo.version, since: SafariBridge.safariStart)
    }

    private var showsWarning = false
    private var settingsObservation: NotificationCenter.ObservationToken?
    private var wakeObservation: NotificationCenter.ObservationToken?
    private var sleepObservation: NotificationCenter.ObservationToken?

    /// The cat, with an exclamation mark beside it when something needs attention, and a small dot
    /// at its lower right on a dev build.
    private static func menuBarIcon(warning: Bool) -> NSImage? {
        guard let cat = NSImage(named: "MenuBarIcon") else { return nil }
        let dev = AppInfo.isDev
        let icon: NSImage
        if warning || dev {
            let width: CGFloat = 22 + (warning ? 4 : 0) + (dev ? 5.5 : 0)
            icon = NSImage(size: NSSize(width: width, height: 16), flipped: false) { _ in
                cat.draw(in: NSRect(x: 0, y: 0, width: 22, height: 16))
                NSColor.black.setFill()
                var x: CGFloat = 23.2
                if warning {
                    let w: CGFloat = 2.2
                    NSBezierPath(roundedRect: NSRect(x: x, y: 3 + w + 1.3, width: w, height: 10.5 - w - 1.3),
                                 xRadius: w / 2, yRadius: w / 2).fill()
                    NSBezierPath(ovalIn: NSRect(x: x, y: 3, width: w, height: w)).fill()
                    x += 4
                }
                if dev {
                    NSBezierPath(ovalIn: NSRect(x: x, y: 1, width: 4, height: 4)).fill()
                }
                return true
            }
        } else {
            icon = cat
        }
        icon.isTemplate = true
        return icon
    }
}

/// `[title](url)`, safe to paste into Markdown: brackets in the title are escaped, and a URL with
/// spaces or parentheses goes in angle brackets. A page without a title shows its URL.
enum MarkdownLink {
    static func make(title: String, url: String) -> String {
        var text = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { text = url }
        text = text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "\n", with: " ")
        let needsBrackets = url.contains { " ()<>".contains($0) }
        let target = needsBrackets
            ? "<" + url.replacingOccurrences(of: "<", with: "%3C").replacingOccurrences(of: ">", with: "%3E") + ">"
            : url
        return "[\(text)](\(target))"
    }
}
