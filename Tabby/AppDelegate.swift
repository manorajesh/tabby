import AppKit
import ServiceManagement

@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    private let store = TabStore()
    private let bridge = SafariBridge()
    private lazy var controller = SwitchController(store: store, bridge: bridge)
    private lazy var commandBar = CommandBar(bridge: bridge, favicons: store.favicons)
    private lazy var mirror: SafariMirror = {
        let mirror = SafariMirror(bridge: bridge, store: store)
        mirror.onOpenChange = { [weak self] open in self?.keys.setCommandBarOpen(open) }
        return mirror
    }()
    private lazy var keys = KeyTap { [weak self] action in
        guard let self else { return }
        switch action {
        case .commandBar: self.toggleCommandBar()
        case .commandBarCancel: self.mirror.cancel()
        default: self.controller.handle(action)
        }
    }

    /// tabby's own search by default. `defaults write dev.mano.tabby commandBarMirrorsSafari -bool YES`
    /// switches to mirroring Safari's address bar instead (needs Accessibility).
    private func toggleCommandBar() {
        if mirror.isShown { mirror.cancel(); return }
        if commandBar.isShown { commandBar.hide(); return }
        if UserDefaults.standard.bool(forKey: "commandBarMirrorsSafari") {
            if SafariMirror.isAvailable {
                mirror.show()
                return
            }
            if !askedForAccessibility {
                askedForAccessibility = true
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue(): true] as CFDictionary)
            }
        }
        guard let frame = bridge.focusedWindow()?.frame else { return }
        commandBar.show(over: frame)
    }
    private var askedForAccessibility = false
    private var statusItem: NSStatusItem?
    private var isReady = false
    private var onboarding: OnboardingWindow?
    private var statusMenu: StatusMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tabby has no windows but must keep listening for Control-Tab.
        ProcessInfo.processInfo.disableAutomaticTermination("tabby listens for Control-Tab")

        controller.keys = keys
        store.onChange = { [weak self] in self?.stateChanged() }
        store.favicons.onLoad = { [weak self] in
            self?.controller.storeChanged()
            self?.commandBar.refreshIcons()
            self?.mirror.refreshIcons()
        }
        bridge.onFrontmostChange = { [weak self] isSafari in
            guard let self else { return }
            keys.setSafariFrontmost(isSafari)
        }
        bridge.onExtensionStateChange = { [weak self] in self?.stateChanged() }
        keys.setSafariFrontmost(NSWorkspace.shared.frontmostApplication?.bundleIdentifier == SafariBridge.bundleID)
        bridge.refreshExtensionState()
        stateChanged()

        setUpStatusItem()
        registerLoginItemOnFirstLaunch()
        showOnboardingOnFirstLaunch()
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
        }
        controller.storeChanged()
    }

    // MARK: Login item

    private func registerLoginItemOnFirstLaunch() {
        let key = "didRegisterLoginItem"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        try? SMAppService.mainApp.register()
    }

    // MARK: Menu bar

    private func setUpStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.image = Self.menuBarIcon(warning: Glass.isFallback)
        let menu = StatusMenu(bridge: bridge, isReady: { [weak self] in self?.isReady ?? false },
                              showGuide: { [weak self] in self?.showOnboarding() },
                              showAbout: { AppInfo.showAboutPanel() })
        item.menu = menu.menu
        statusMenu = menu
        statusItem = item
    }

    /// The cat, with an exclamation mark beside it when the switcher is using its fallback look.
    private static func menuBarIcon(warning: Bool) -> NSImage? {
        guard let cat = NSImage(named: "MenuBarIcon") else { return nil }
        let icon: NSImage
        if warning {
            icon = NSImage(size: NSSize(width: 26, height: 16), flipped: false) { _ in
                cat.draw(in: NSRect(x: 0, y: 0, width: 22, height: 16))
                NSColor.black.setFill()
                let w: CGFloat = 2.2, x: CGFloat = 23.2
                NSBezierPath(roundedRect: NSRect(x: x, y: 3 + w + 1.3, width: w, height: 10.5 - w - 1.3),
                             xRadius: w / 2, yRadius: w / 2).fill()
                NSBezierPath(ovalIn: NSRect(x: x, y: 3, width: w, height: w)).fill()
                return true
            }
        } else {
            icon = cat
        }
        icon.isTemplate = true
        icon.accessibilityDescription = warning ? "tabby, switcher may look off" : "tabby"
        return icon
    }
}
