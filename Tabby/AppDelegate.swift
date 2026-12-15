import AppKit
import ServiceManagement

@main
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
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
    private lazy var keys = KeyTap { [weak self] action in self?.controller.handle(action) }
    private var statusItem: NSStatusItem?
    private var isReady = false
    private var onboarding: OnboardingWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Tabby has no windows but must keep listening for Control-Tab.
        ProcessInfo.processInfo.disableAutomaticTermination("tabby listens for Control-Tab")

        controller.keys = keys
        store.onChange = { [weak self] in self?.stateChanged() }
        store.favicons.onLoad = { [weak self] in self?.controller.storeChanged() }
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

    @objc private func showOnboarding() {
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
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(named: "MenuBarIcon")
        icon?.isTemplate = true
        icon?.accessibilityDescription = "tabby"
        item.button?.image = icon
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        bridge.refreshExtensionState()
        let enabled = bridge.extensionEnabled

        let header = NSMenuItem(title: isReady ? "tabby is ready" : "tabby needs the Safari extension",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        menu.addItem(item(enabled ? "Safari Extension: On" : "Turn On Safari Extension…",
                          #selector(openExtensionSettings), checked: enabled))
        menu.addItem(item("Launch at Login", #selector(toggleLoginItem),
                          checked: SMAppService.mainApp.status == .enabled))
        menu.addItem(item("Setup Guide…", #selector(showOnboarding)))
        menu.addItem(.separator())
        menu.addItem(item("About tabby", #selector(showAbout)))
        menu.addItem(item("Quit tabby", #selector(NSApplication.terminate(_:)), key: "q"))

        // Counts up to 999,999 always show in full; bigger ones only while the menu is already that
        // wide, otherwise they're abbreviated ("1.234 mil") so the menu never grows for them.
        let font = NSFont.menuFont(ofSize: 0)
        let width = { (text: String) in NSAttributedString(string: text, attributes: [.font: font]).size().width }
        let limit = max(menu.items.map { width($0.title) }.max() ?? 0, width("Switched tabs 999,999 times"))
        let phrase = SwitchCounter.phrase({ "Switched tabs \($0)" }, fits: { width($0) <= limit })
        let count = NSMenuItem(title: phrase.text, action: nil, keyEquivalent: "")
        count.isEnabled = false
        menu.insertItem(count, at: 1)
    }

    private func item(_ title: String, _ action: Selector, checked: Bool = false, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = action == #selector(NSApplication.terminate(_:)) ? NSApp : self
        item.state = checked ? .on : .off
        return item
    }

    @objc private func showAbout() {
        AppInfo.showAboutPanel()
    }

    @objc private func openExtensionSettings() {
        bridge.showExtensionSettings()
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
        }
    }
}
