import AppKit

/// The menu bar menu. Settings live in a section that expands in place (the menu stays open)
/// and starts collapsed each time the menu opens.
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()

    private let bridge: SafariBridge
    private let isReady: () -> Bool
    private let extensionIsOld: () -> Bool
    private let profileNames: () -> [String]
    private let moveProfile: (Int, Int) -> Void
    /// The site of the page in front in Safari, for "No Thumbnails for…".
    private let currentSite: () -> String?
    private let showGuide: () -> Void
    private let showAbout: () -> Void
    private let updater: Updater
    private var updateRow: UpdateRow?
    private lazy var settingsRow: DisclosureRow = DisclosureRow(title: "Settings") { [weak self] expanded in
        self?.settingsSection.setExpanded(expanded)
    }
    private lazy var settingsSection: MenuSlide = MenuSlide(menu: menu, anchor: settingsRow)

    init(bridge: SafariBridge, isReady: @escaping () -> Bool, extensionIsOld: @escaping () -> Bool, profiles: @escaping () -> [String],
         moveProfile: @escaping (Int, Int) -> Void, currentSite: @escaping () -> String?,
         showGuide: @escaping () -> Void, showAbout: @escaping () -> Void, updater: Updater) {
        self.bridge = bridge
        self.updater = updater
        self.isReady = isReady
        self.extensionIsOld = extensionIsOld
        self.profileNames = profiles
        self.moveProfile = moveProfile
        self.currentSite = currentSite
        self.showGuide = showGuide
        self.showAbout = showAbout
        super.init()
        updater.onChange = { [weak self] in self?.updateRow?.update() }
        menu.delegate = self
        menu.autoenablesItems = false
        // The menu is already wide enough for the settings section: an open menu doesn't widen
        // when items are added.
        let font = NSFont.menuFont(ofSize: 0)
        let widest = ["Switched tabs 999,999 times", "Turn On Safari Extension…", "Picture in Picture on Tab Switch",
                      "Collapse Vertical Tabs with ⌘S"]
            .map { NSAttributedString(string: $0, attributes: [.font: font]).size().width }.max() ?? 0
        menu.minimumWidth = (MenuMetrics.titleX + widest + 72).rounded(.up)
    }

    /// The menu is about to open.
    var onOpen: (() -> Void)?

    func menuWillOpen(_ menu: NSMenu) {
        if menu === self.menu { onOpen?() }
    }

    /// The keys reach the highlighted row, and the row knows whether they brought it the highlight.
    func menu(_ menu: NSMenu, willHighlight item: NSMenuItem?) {
        for case let row as PressableMenuRow in menu.items.map(\.view) where row !== item?.view { row.lostHighlight() }
        guard let row = item?.view as? PressableMenuRow else { return }
        if NSApp.currentEvent?.type == .keyDown { row.isChosen = true }
        if row.window?.firstResponder !== row { row.window?.makeFirstResponder(row) }
    }

    // MARK: Building

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === self.menu else { return }   // the submenus are built with it
        menu.removeAllItems()
        bridge.refreshExtensionState()

        let ready = isReady()
        // After an update Safari keeps the old extension running until it reopens.
        let old = ready && extensionIsOld()
        let problem = old ? "needs Safari reopened" : "needs the Safari extension"
        let header = NSMenuItem(title: ready && !old ? "tabby is ready" : "tabby " + problem,
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        // The status itself in a soft green or red.
        let font = NSFont.menuFont(ofSize: 0)
        let status = NSMutableAttributedString(string: "tabby ", attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor])
        status.append(NSAttributedString(string: ready && !old ? "is " : "", attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor]))
        status.append(NSAttributedString(string: ready && !old ? "ready" : problem,
                                         attributes: [.font: font, .foregroundColor: ready && !old ? StatusColor.good : StatusColor.bad]))
        header.attributedTitle = status
        // Which build this is, so a dev build is never mistaken for a release.
        if AppInfo.isDev { header.subtitle = AppInfo.devLabel }
        menu.addItem(header)
        menu.addItem(.separator())

        settingsSection.reset()
        // The row is reused, and the menu sizes itself to its rows: keep the menu from growing a
        // little more each time it opens.
        settingsRow.setFrameSize(NSSize(width: 180, height: MenuMetrics.rowHeight))
        settingsRow.isExpanded = false
        settingsRow.progress = 0
        let settings = NSMenuItem()
        settings.view = settingsRow
        menu.addItem(settings)
        // The section's rows join the menu only while it's open. The menu's minimum width already
        // fits them: an open menu doesn't widen for items added later.
        settingsSection.items = makeSettingsItems()

        menu.addItem(.separator())
        menu.addItem(item("About tabby", #selector(about)))
        updater.menuWillOpen()
        let updates = UpdateRow(updater: updater)
        updateRow = updates
        menu.addItem(viewItem(updates))
        menu.addItem(item("Report a Bug…", #selector(reportBug)))
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit tabby", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)

        menu.insertItem(countItem(), at: 1)
        var note = 2
        if Glass.isFallback { menu.insertItem(fallbackItem(), at: note); note += 1 }
        if Settings.profileShortcuts, bridge.automationAllowed == false { menu.insertItem(automationItem(), at: note) }
    }

    /// Explains the exclamation mark when macOS won't let tabby control Safari.
    private func automationItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Safari control is off", action: #selector(guide), keyEquivalent: "")
        item.target = self
        item.subtitle = "Profile shortcuts need it. Open the setup guide."
        return item
    }

    /// Explains the exclamation mark when the switcher uses its fallback look.
    private func fallbackItem() -> NSMenuItem {
        let item = NSMenuItem(title: "Switcher may look off", action: #selector(openFallbackNote), keyEquivalent: "")
        item.target = self
        item.subtitle = "This macOS lacks glass details tabby uses."
        return item
    }

    /// "Switched tabs N times". Counts up to 999,999 always show in full; bigger ones only while
    /// the menu is already that wide, otherwise they're abbreviated ("1.234 mil") so the menu never
    /// grows for them.
    private func countItem() -> NSMenuItem {
        let font = NSFont.menuFont(ofSize: 0)
        let width = { (text: String) in NSAttributedString(string: text, attributes: [.font: font]).size().width }
        let limit = max(menu.items.map { width($0.title) }.max() ?? 0, width("Switched tabs 999,999 times"))
        let phrase = SwitchCounter.phrase({ "Switched tabs \($0)" }, fits: { width($0) <= limit })
        let count = NSMenuItem(title: phrase.text, action: nil, keyEquivalent: "")
        count.isEnabled = false
        return count
    }

    private var preview: OverlayPanel?
    private var previewFrame: NSRect = .zero

    private func previewSize(_ tracking: Bool) {
        preview?.hide()
        preview = nil
        guard tracking else { return }
        // At the very top of a screen the pointer is on its frame's edge, which `contains` leaves out.
        guard let screen = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) })
            ?? NSScreen.main else { return }
        previewFrame = screen.visibleFrame
        if let frame = bridge.focusedWindow()?.frame, screen.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) {
            previewFrame = frame
        }
        preview = OverlayPanel()
        preview?.showPreview(over: previewFrame)
    }

    private func refreshPreview() { preview?.showPreview(over: previewFrame) }

    func menuDidClose(_ menu: NSMenu) {
        for case let row as PressableMenuRow in menu.items.map(\.view) { row.lostHighlight() }
        guard menu === self.menu else { return }
        previewSize(false)
        settingsSection.reset()
    }

    private func makeSettingsItems() -> [NSMenuItem] {
        let enabled = bridge.extensionEnabled
        let history = SliderRow(
            title: "Recent tabs", range: Double(Settings.historyRange.lowerBound)...Double(Settings.historyRange.upperBound),
            value: Double(Settings.historySize), ticks: Settings.historyRange.count, topInset: 6,
            format: { "\(Int($0))" }, onChange: { [weak self] value in
                let old = Settings.historySize
                Settings.historySize = Int(value.rounded())
                if old != Settings.historySize { self?.refreshPreview() }
            })
        history.onTracking = { [weak self] in self?.previewSize($0) }
        let size = SliderRow(
            title: "Switcher size", range: Settings.overlayScaleRange, value: Settings.overlayScale, ticks: 0,
            step: 0.01, detent: 1, keyStep: 0.05, format: { "\(Int(($0 * 100).rounded()))%" }, onChange: { [weak self] value in
                let old = Settings.overlayScale
                Settings.overlayScale = value
                if old != Settings.overlayScale { self?.refreshPreview() }
            })
        size.onTracking = { [weak self] in self?.previewSize($0) }
        let profiles = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profiles.submenu = makeProfilesMenu()
        let thumbnails = NSMenuItem(title: "Thumbnails", action: nil, keyEquivalent: "")
        thumbnails.submenu = makeThumbnailsMenu()
        return [
            viewItem(history),
            viewItem(size),
            profiles,
            thumbnails,
            viewItem(SwitchRow(title: "Animate Switcher", isOn: Settings.animateSwitcher) { on in
                Settings.animateSwitcher = on
                return on
            }),
            viewItem(SwitchRow(title: "Copy Link with ⇧⌘C", isOn: Settings.copyLinkShortcut) { on in
                Settings.copyLinkShortcut = on
                return on
            }),
            viewItem(SwitchRow(title: "Collapse Vertical Tabs with ⌘S", isOn: Settings.verticalTabsShortcut) {
                [weak self] on in
                Settings.verticalTabsShortcut = on
                if on, !SafariBridge.accessibilityAllowed {
                    self?.menu.cancelTracking()
                    SafariBridge.askForAccessibility()
                }
                return on
            }),
            // On its own: the action in the Shortcuts app copies links without the shortcut.
            viewItem(SwitchRow(title: "Copy Links Without Tracking", isOn: Settings.cleanCopiedLinks) { on in
                Settings.cleanCopiedLinks = on
                return on
            }),
            viewItem(SwitchRow(title: "Picture in Picture on Tab Switch", isOn: Settings.autoPictureInPicture) {
                [weak self] on in
                Settings.autoPictureInPicture = on
                self?.bridge.sendHello()
                return on
            }),
            viewItem(SwitchRow(title: "Launch at Login", isOn: LoginItem.isEnabled,
                               onChange: { [weak self] in self?.setLoginItem($0) ?? false })),
            viewItem(SwitchRow(title: "Check for Updates Daily", isOn: Settings.automaticUpdateChecks) { [weak self] on in
                Settings.automaticUpdateChecks = on
                self?.updater.start()
                return on
            }),
            viewItem(StatusMenuRow(title: enabled ? "Safari Extension" : "Turn On Safari Extension…", isGood: enabled) {
                [weak self] in
                self?.menu.cancelTracking()
                self?.bridge.showExtensionSettings()
            }),
            item("Setup Guide…", #selector(guide)),
        ]
    }

    /// Page thumbnails: whether they're taken, whether their text is hidden, and the sites
    /// that never get one.
    private func makeThumbnailsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        var hide: SwitchRow?
        menu.addItem(viewItem(SwitchRow(title: "Page Thumbnails", isOn: Settings.thumbnails) { [weak self] on in
            Settings.thumbnails = on
            hide?.isEnabled = on
            self?.bridge.sendHello()
            return on
        }))
        let hideRow = SwitchRow(title: "Hide Text in Thumbnails", isOn: Settings.hideThumbnailText) { [weak self] on in
            Settings.hideThumbnailText = on
            self?.bridge.sendHello()
            return on
        }
        hideRow.isEnabled = Settings.thumbnails
        hide = hideRow
        menu.addItem(viewItem(hideRow))
        menu.addItem(.separator())
        let sites = Settings.sitesWithoutThumbnails
        if let site = currentSite(), !sites.contains(where: { site == $0 || site.hasSuffix("." + $0) }) {
            let add = NSMenuItem(title: "No Thumbnails for \(site)", action: #selector(addSiteWithoutThumbnails(_:)), keyEquivalent: "")
            add.target = self
            add.representedObject = site
            menu.addItem(add)
        }
        if sites.isEmpty {
            let none = NSMenuItem(title: "Every Site Gets a Thumbnail", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        } else {
            let title = NSMenuItem(title: "No thumbnails for (click to allow):", action: nil, keyEquivalent: "")
            title.isEnabled = false
            menu.addItem(title)
            for site in sites {
                let item = NSMenuItem(title: site, action: #selector(removeSiteWithoutThumbnails(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = site
                item.indentationLevel = 1
                menu.addItem(item)
            }
        }
        return menu
    }

    @objc private func addSiteWithoutThumbnails(_ item: NSMenuItem) {
        guard let site = item.representedObject as? String else { return }
        Settings.sitesWithoutThumbnails += [site]
        bridge.sendHello()
    }

    @objc private func removeSiteWithoutThumbnails(_ item: NSMenuItem) {
        guard let site = item.representedObject as? String else { return }
        Settings.sitesWithoutThumbnails.removeAll { $0 == site }
        bridge.sendHello()
    }

    /// The shortcuts switch, then the profiles in shortcut order, dragged to reorder.
    private func makeProfilesMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        let names = Array(profileNames().prefix(9))
        var list: ProfileOrderView?
        if names.count > 1 {
            list = ProfileOrderView(names: names) { [weak self] from, to in self?.moveProfile(from, to) }
            list?.isDimmed = !Settings.profileShortcuts
        }
        menu.addItem(viewItem(SwitchRow(title: "Profile Shortcuts", isOn: Settings.profileShortcuts) { on in
            Settings.profileShortcuts = on
            list?.isDimmed = !on
            return on
        }))
        menu.addItem(.separator())
        if let list {
            menu.addItem(viewItem(list))
        } else {
            let none = NSMenuItem(title: names.isEmpty ? "No profiles found yet" : "Only one profile so far",
                                  action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        return menu
    }

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = view
        if let row = view as? SwitchRow { item.isEnabled = row.isEnabled }
        return item
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    // MARK: Actions

    @objc private func about() { showAbout() }
    @objc private func guide() { showGuide() }
    @objc private func reportBug() {
        NSWorkspace.shared.open(BugReport.url(extensionOn: bridge.extensionEnabled, safariControl: bridge.automationAllowed,
                                              profileCount: profileNames().count))
    }
    @objc private func openFallbackNote() { NSWorkspace.shared.open(AppInfo.repoURL.appending(path: "issues")) }

    /// Returns whether tabby now opens at login.
    private func setLoginItem(_ on: Bool) -> Bool { LoginItem.setEnabled(on) }
}
