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
    private lazy var keys = KeyTap { [weak self] action in self?.controller.handle(action) }
    private var statusItem: NSStatusItem?
    private var isReady = false
    private var onboarding: OnboardingWindow?
    private var statusMenu: StatusMenu?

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
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let icon = NSImage(named: "MenuBarIcon")
        icon?.isTemplate = true
        icon?.accessibilityDescription = "tabby"
        item.button?.image = icon
        let menu = StatusMenu(bridge: bridge, isReady: { [weak self] in self?.isReady ?? false },
                              showGuide: { [weak self] in self?.showOnboarding() },
                              showAbout: { AppInfo.showAboutPanel() })
        item.menu = menu.menu
        statusMenu = menu
        statusItem = item
    }
}
