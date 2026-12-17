import AppKit
import ServiceManagement

/// The menu bar menu. Settings live in a section that expands in place (the menu stays open)
/// and starts collapsed each time the menu opens.
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()

    private let bridge: SafariBridge
    private let isReady: () -> Bool
    private let profileNames: () -> [String]
    private let moveProfile: (Int, Int) -> Void
    private let showGuide: () -> Void
    private let showAbout: () -> Void
    private let updater: Updater
    private var updateRow: UpdateRow?
    private var settingsItems: [NSMenuItem] = []
    private lazy var settingsRow = DisclosureRow(title: "Settings") { [weak self] expanded in
        self?.setSettingsExpanded(expanded)
    }
    /// The menu window's frame with the section open, and its height with it closed.
    private var openFrame: NSRect = .zero
    private var closedHeight: CGFloat = 0
    private var slide: (from: CGFloat, to: CGFloat, start: CFTimeInterval?, duration: CFTimeInterval)?
    private var slideLink: CADisplayLink?
    /// While sliding: the menu's own rows for the section and for what follows it (the separator,
    /// About and Quit), with their frames when the section is open.
    private var slidingRows: (section: [(view: NSView, frame: NSRect)], below: [(view: NSView, frame: NSRect)])?

    init(bridge: SafariBridge, isReady: @escaping () -> Bool, profiles: @escaping () -> [String],
         moveProfile: @escaping (Int, Int) -> Void,
         showGuide: @escaping () -> Void, showAbout: @escaping () -> Void, updater: Updater) {
        self.bridge = bridge
        self.updater = updater
        self.isReady = isReady
        self.profileNames = profiles
        self.moveProfile = moveProfile
        self.showGuide = showGuide
        self.showAbout = showAbout
        super.init()
        updater.onChange = { [weak self] in self?.updateRow?.update() }
        menu.delegate = self
        menu.autoenablesItems = false
        // The menu is already wide enough for the settings section: an open menu doesn't widen
        // when items are added.
        let font = NSFont.menuFont(ofSize: 0)
        let widest = ["Switched tabs 999,999 times", "Turn On Safari Extension…"]
            .map { NSAttributedString(string: $0, attributes: [.font: font]).size().width }.max() ?? 0
        menu.minimumWidth = (MenuMetrics.titleX + widest + 72).rounded(.up)
    }

    // MARK: Building

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        bridge.refreshExtensionState()

        let ready = isReady()
        let header = NSMenuItem(title: ready ? "tabby is ready" : "tabby needs the Safari extension",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        // The status itself in a soft green or red.
        let font = NSFont.menuFont(ofSize: 0)
        let status = NSMutableAttributedString(string: "tabby ", attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor])
        status.append(NSAttributedString(string: ready ? "is " : "", attributes: [.font: font, .foregroundColor: NSColor.disabledControlTextColor]))
        status.append(NSAttributedString(string: ready ? "ready" : "needs the Safari extension",
                                         attributes: [.font: font, .foregroundColor: ready ? StatusColor.good : StatusColor.bad]))
        header.attributedTitle = status
        // Which build this is, so a dev build is never mistaken for a release.
        if AppInfo.isDev { header.subtitle = AppInfo.devLabel }
        menu.addItem(header)
        menu.addItem(.separator())

        stopSlide()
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
        settingsItems = makeSettingsItems()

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

    // MARK: Sliding the settings open

    private var sectionInMenu: Bool { settingsItems.first?.menu != nil }

    /// Adds or removes all of the section's rows in one change. Hiding rows one by one makes the
    /// menu resize and redraw for each, and those in-between states can reach the screen.
    private func setSectionInMenu(_ shown: Bool) {
        var items = menu.items.filter { !settingsItems.contains($0) }
        if shown, let i = items.firstIndex(where: { $0.view === settingsRow }) {
            items.insert(contentsOf: settingsItems, at: i + 1)
        }
        menu.items = items
    }

    /// Slides the section open or closed by moving the menu's bottom edge, with the rows below the
    /// section (About, Quit) riding along on it and the section's rows tucking under them. The rows
    /// join the menu at the start of opening and leave at the end of closing, each in one change,
    /// so the menu lays itself out once and each frame only moves the window's edge and a few
    /// layers: about a millisecond of work.
    private func setSettingsExpanded(_ expanded: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window = settingsRow.window, settingsRow.enclosingScrollView != nil else {
            stopSlide()
            restoreRows()
            setSectionInMenu(expanded)
            settingsRow.progress = expanded ? 1 : 0
            return
        }
        if expanded, !sectionInMenu {
            // Add the rows at once, then put the window back to where it was to slide from there.
            closedHeight = window.frame.height
            setSectionInMenu(true)
            openFrame = window.frame
            slidingRows = captureRows()
            setMenuHeight(closedHeight)
        } else if slidingRows == nil {
            slidingRows = captureRows()
        }
        // Mid-slide, turn around from wherever the edge is.
        let from = window.frame.height
        slide = (from, expanded ? openFrame.height : closedHeight, nil, expanded ? 0.2 : 0.16)
        if slideLink == nil {
            slideLink = settingsRow.displayLink(target: self, selector: #selector(slideStep))
            // Menus track in their own run loop mode.
            slideLink?.add(to: .main, forMode: .common)
        }
    }

    @objc private func slideStep(_ link: CADisplayLink) {
        guard var slide else { return stopSlide() }
        // The clock starts at the first frame, so showing the rows doesn't eat into the slide.
        let start = slide.start ?? link.timestamp
        slide.start = start
        self.slide = slide
        let t = min(1, (link.targetTimestamp - start) / slide.duration)
        let eased = 1 - pow(1 - t, 4)  // ease out: quick start, soft landing
        setMenuHeight(slide.from + (slide.to - slide.from) * eased)
        if t >= 1 {
            stopSlide()
            if slide.to == closedHeight {
                // The rows below are already where the closed menu puts them: take the section out
                // first, so no frame ever shows them back in their open places.
                setSectionInMenu(false)
                clearMasks()
                slidingRows = nil
            } else {
                restoreRows()
            }
        }
    }

    private func stopSlide() {
        slideLink?.invalidate()
        slideLink = nil
        slide = nil
    }

    /// The menu draws its items as rows of a table; finds the rows for the section and below it.
    private func captureRows() -> (section: [(view: NSView, frame: NSRect)], below: [(view: NSView, frame: NSRect)])? {
        guard let table = settingsRow.enclosingScrollView?.documentView as? NSTableView,
              let last = settingsItems.last else { return nil }
        let visible = menu.items.filter { !$0.isHidden }
        guard table.numberOfRows == visible.count, let lastIndex = visible.firstIndex(of: last) else { return nil }
        var section: [(view: NSView, frame: NSRect)] = [], below: [(view: NSView, frame: NSRect)] = []
        for (i, item) in visible.enumerated() {
            guard let row = table.rowView(atRow: i, makeIfNecessary: false) else { return nil }
            row.wantsLayer = true
            row.layer?.mask = nil  // a reused row may still carry one
            if settingsItems.contains(item) { section.append((row, row.frame)) }
            else if i > lastIndex { below.append((row, row.frame)) }
        }
        return (section, below)
    }

    /// Moves the rows below the section up by `lift`, and clips the section's rows where they meet.
    private func placeRows(lift: CGFloat) {
        guard let rows = slidingRows else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cut = (rows.below.map(\.frame.minY).min() ?? .greatestFiniteMagnitude) - lift
        for (view, frame) in rows.below { view.setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY - lift)) }
        for (view, frame) in rows.section {
            let shown = min(max(cut - frame.minY, 0), frame.height)
            guard let layer = view.layer else { continue }
            if shown >= frame.height {
                layer.mask = nil
            } else {
                let mask = layer.mask ?? CALayer()
                mask.backgroundColor = NSColor.black.cgColor
                // The table is flipped; keep the row's top part.
                let flipped = layer.isGeometryFlipped || view.isFlipped
                mask.frame = CGRect(x: 0, y: flipped ? 0 : frame.height - shown, width: frame.width, height: shown)
                layer.mask = mask
            }
        }
        CATransaction.commit()
    }

    private func restoreRows() {
        placeRows(lift: 0)
        slidingRows = nil
    }

    private func clearMasks() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        slidingRows?.section.forEach { $0.view.layer?.mask = nil }
        CATransaction.commit()
    }

    /// Resizes the open menu from its top edge, keeping its content pinned to the top.
    private func setMenuHeight(_ height: CGFloat) {
        guard let window = settingsRow.window, let scroll = settingsRow.enclosingScrollView,
              let parent = scroll.superview else { return }
        let h = height.rounded()
        window.setFrame(NSRect(x: openFrame.minX, y: openFrame.maxY - h, width: openFrame.width, height: h),
                        display: false)
        var frame = scroll.frame
        frame.origin.y = parent.isFlipped ? 0 : parent.bounds.height - frame.height
        scroll.frame = frame
        placeRows(lift: openFrame.height - h)
        let range = openFrame.height - closedHeight
        settingsRow.progress = range > 0 ? min(max((h - closedHeight) / range, 0), 1) : 0
    }

    private var preview: OverlayPanel?
    private var previewFrame: NSRect = .zero

    private func previewSize(_ tracking: Bool) {
        guard tracking else {
            preview?.hide()
            preview = nil
            return
        }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) else { return }
        previewFrame = screen.visibleFrame
        if let frame = bridge.focusedWindow()?.frame, screen.frame.contains(NSPoint(x: frame.midX, y: frame.midY)) {
            previewFrame = frame
        }
        preview = OverlayPanel()
        preview?.showPreview(over: previewFrame)
    }

    private func refreshPreview() { preview?.showPreview(over: previewFrame) }

    func menuDidClose(_ menu: NSMenu) {
        previewSize(false)
        stopSlide()
        restoreRows()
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
        history.slider.onTracking = { [weak self] in self?.previewSize($0) }
        let size = SliderRow(
            title: "Switcher size", range: Settings.overlayScaleRange, value: Settings.overlayScale, ticks: 0,
            step: 0.01, detent: 1, format: { "\(Int(($0 * 100).rounded()))%" }, onChange: { [weak self] value in
                let old = Settings.overlayScale
                Settings.overlayScale = value
                if old != Settings.overlayScale { self?.refreshPreview() }
            })
        size.slider.onTracking = { [weak self] in self?.previewSize($0) }
        let animations = NSMenuItem(title: "Switcher Animation", action: nil, keyEquivalent: "")
        animations.submenu = makeAnimationsMenu()
        let profiles = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profiles.submenu = makeProfilesMenu()
        return [
            viewItem(history),
            viewItem(size),
            animations,
            profiles,
            viewItem(SwitchRow(title: "Copy Link with ⇧⌘C", isOn: Settings.copyLinkShortcut) { on in
                Settings.copyLinkShortcut = on
                return on
            }),
            viewItem(SwitchRow(title: "Launch at Login", isOn: SMAppService.mainApp.status == .enabled,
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

    /// The shortcuts switch, then the profiles in shortcut order, dragged to reorder.
    /// One switch per animation, only one on at a time; turning the current one off means none.
    private func makeAnimationsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var rows: [SwitcherAnimation: SwitchRow] = [:]
        for animation in SwitcherAnimation.allCases {
            let row = SwitchRow(title: animation.title, isOn: Settings.switcherAnimation == animation) { on in
                Settings.switcherAnimation = on ? animation : .none
                for (other, row) in rows where other != animation { row.isOn = other == Settings.switcherAnimation }
                return Settings.switcherAnimation == animation
            }
            rows[animation] = row
            menu.addItem(viewItem(row))
            if animation == .none { menu.addItem(.separator()) }
        }
        return menu
    }

    private func makeProfilesMenu() -> NSMenu {
        let menu = NSMenu()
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
    private func setLoginItem(_ on: Bool) -> Bool {
        let service = SMAppService.mainApp
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
        }
        return service.status == .enabled
    }
}

// MARK: - Custom rows

/// Horizontal metrics of standard menu items (measured on macOS 27), so custom rows line up.
enum MenuMetrics {
    /// Inset of the selection highlight from the menu's edges.
    static let highlightInset: CGFloat = 5
    /// Where item text starts; a label's frame sits 2pt left of its text. No item uses a
    /// checkmark, so the menu has no checkmark column and titles keep this one position.
    static let titleX: CGFloat = 16
    /// Right margin, matching key equivalents.
    static let right: CGFloat = 16
    static let rowHeight: CGFloat = 24
}

/// Status tints: the system green and red, softened and a little dim, so they read as status
/// rather than alarm.
enum StatusColor {
    static let good = NSColor(name: nil) { appearance in
        appearance.isDark ? NSColor(srgbRed: 0.45, green: 0.74, blue: 0.52, alpha: 0.9)
            : NSColor(srgbRed: 0.22, green: 0.55, blue: 0.32, alpha: 0.9)
    }
    static let bad = NSColor(name: nil) { appearance in
        appearance.isDark ? NSColor(srgbRed: 0.86, green: 0.47, blue: 0.44, alpha: 0.9)
            : NSColor(srgbRed: 0.72, green: 0.27, blue: 0.24, alpha: 0.9)
    }
}

/// A clickable menu row with a status symbol on the right, lined up with the switches: a soft
/// green check when all's well, a soft red mark when something needs doing.
final class StatusMenuRow: NSView {
    private let label = NSTextField(labelWithString: "")
    private let isGood: Bool
    private let onClick: () -> Void

    init(title: String, isGood: Bool, onClick: @escaping () -> Void) {
        self.isGood = isGood
        self.onClick = onClick
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: MenuMetrics.rowHeight))
        autoresizingMask = .width
        label.stringValue = title
        label.font = .menuFont(ofSize: 0)
        addSubview(label)
        setAccessibilityRole(.button)
        setAccessibilityLabel(isGood ? "\(title), on" : title)
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The mark is light on the tinted circle (or the highlight's colour on white, when highlighted).
    private static func symbol(_ good: Bool, mark: NSColor, circle: NSColor) -> NSImage? {
        NSImage(systemSymbolName: good ? "checkmark.circle.fill" : "exclamationmark.circle.fill",
                accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold)
                .applying(.init(paletteColors: [mark, circle])))
    }
    private static let mark = NSColor.white.withAlphaComponent(0.92)
    private static let good = symbol(true, mark: mark, circle: StatusColor.good)
    private static let bad = symbol(false, mark: mark, circle: StatusColor.bad)
    private static let selectedGood = symbol(true, mark: .selectedContentBackgroundColor, circle: .selectedMenuItemTextColor)
    private static let selectedBad = symbol(false, mark: .selectedContentBackgroundColor, circle: .selectedMenuItemTextColor)

    override func layout() {
        super.layout()
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: MenuMetrics.titleX - 2, y: (bounds.height - h) / 2,
                             width: bounds.width - MenuMetrics.titleX - 40, height: h)
    }

    override func draw(_ dirtyRect: NSRect) {
        let on = enclosingMenuItem?.isHighlighted ?? false
        if on {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: MenuMetrics.highlightInset, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        label.textColor = on ? .selectedMenuItemTextColor : .labelColor
        guard let image = on ? (isGood ? Self.selectedGood : Self.selectedBad) : (isGood ? Self.good : Self.bad) else { return }
        let size = image.size
        image.draw(in: NSRect(x: bounds.width - MenuMetrics.right - size.width, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height))
    }

    override func mouseUp(with event: NSEvent) { onClick() }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

/// A menu row that expands or collapses a section in place, like a disclosure triangle.
/// Clicking a custom-view item doesn't close the menu.
final class DisclosureRow: NSView {
    var isExpanded = false { didSet { setAccessibilityExpanded(isExpanded) } }
    /// 0 closed … 1 open; turns the chevron from pointing right to pointing down.
    var progress: CGFloat = 0 { didSet { if progress != oldValue { needsDisplay = true } } }
    private let label = NSTextField(labelWithString: "")
    private static let chevron = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
    /// One image per colour, so turning the chevron doesn't re-render the symbol every frame.
    private static let plainChevron = chevron?.withSymbolConfiguration(.init(paletteColors: [.secondaryLabelColor]))
    private static let selectedChevron = chevron?.withSymbolConfiguration(.init(paletteColors: [.selectedMenuItemTextColor]))
    private let onToggle: (Bool) -> Void

    init(title: String, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: MenuMetrics.rowHeight))
        autoresizingMask = .width
        label.stringValue = title
        label.font = .menuFont(ofSize: 0)
        addSubview(label)
        isExpanded = false
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: MenuMetrics.titleX - 2, y: (bounds.height - h) / 2,
                             width: bounds.width - MenuMetrics.titleX - 30, height: h)
    }

    private var highlighted: Bool { enclosingMenuItem?.isHighlighted ?? false }

    override func draw(_ dirtyRect: NSRect) {
        let on = highlighted
        if on {
            let rect = bounds.insetBy(dx: MenuMetrics.highlightInset, dy: 0)
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
        }
        label.textColor = on ? .selectedMenuItemTextColor : .labelColor
        drawChevron(on ? Self.selectedChevron : Self.plainChevron)
    }

    /// Drawn rather than a subview, so it can turn freely without being clipped.
    private func drawChevron(_ symbol: NSImage?) {
        guard let symbol else { return }
        let size = symbol.size
        NSGraphicsContext.saveGraphicsState()
        let turn = NSAffineTransform()
        turn.translateX(by: bounds.width - MenuMetrics.right - 5, yBy: bounds.midY)
        turn.rotate(byDegrees: -90 * progress)
        turn.concat()
        symbol.draw(in: NSRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height))
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseUp(with event: NSEvent) { toggle() }

    func toggle() {
        isExpanded.toggle()
        onToggle(isExpanded)
        needsDisplay = true
    }
}

final class TrackingSlider: NSSlider {
    var onTracking: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTracking?(true)
        defer { onTracking?(false) }
        super.mouseDown(with: event)
    }
}

/// A labelled slider inside the menu, with its current value on the right. With tick marks it
/// clicks (on a Force Touch trackpad) at each tick; with a `step` it moves in those steps and
/// ticks lightly at each; with a `detent` it sticks there and clicks on arrival.
final class SliderRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")
    fileprivate let slider = TrackingSlider()
    private let format: (Double) -> String
    private let onChange: (Double) -> Void
    private let topInset: CGFloat
    private let detent: Double?
    private let step: Double?
    private var lastValue: Double
    private var atDetent: Bool

    /// The slider snaps to the detent within `catchRadius` of it and lets go past `releaseRadius`,
    /// so it takes a deliberate drag to leave.
    private static let catchRadius = 0.03, releaseRadius = 0.07

    init(title: String, range: ClosedRange<Double>, value initial: Double, ticks: Int, topInset: CGFloat = 0,
         step: Double? = nil, detent: Double? = nil, format: @escaping (Double) -> String,
         onChange: @escaping (Double) -> Void) {
        self.format = format
        self.onChange = onChange
        self.topInset = topInset
        self.step = step
        self.detent = detent
        lastValue = initial
        atDetent = detent == initial
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 48 + topInset))
        autoresizingMask = .width

        self.title.stringValue = title
        self.title.font = .menuFont(ofSize: 0)
        value.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        value.textColor = .secondaryLabelColor
        value.alignment = .right
        slider.minValue = range.lowerBound
        slider.maxValue = range.upperBound
        slider.doubleValue = initial
        slider.controlSize = .small
        slider.isContinuous = true
        if ticks > 1 {
            slider.numberOfTickMarks = ticks
            slider.allowsTickMarkValuesOnly = true
        }
        slider.target = self
        slider.action = #selector(changed)
        value.stringValue = format(initial)
        [self.title, value, slider].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        let x = MenuMetrics.titleX, right = MenuMetrics.right
        let h = title.intrinsicContentSize.height
        let top = 4 + topInset
        title.frame = NSRect(x: x - 2, y: top, width: bounds.width - x - right - 50, height: h)
        value.frame = NSRect(x: bounds.width - right - 50 + 2, y: top, width: 50, height: h)
        slider.frame = NSRect(x: x - 4, y: top + h + 3, width: bounds.width - x - right + 8, height: 18)
    }

    @objc private func changed() {
        var v = slider.doubleValue
        if let step { v = (v / step).rounded() * step }
        var clicked = false
        if let detent {
            let distance = abs(v - detent)
            if atDetent ? distance < Self.releaseRadius : distance < Self.catchRadius {
                if !atDetent { Self.click(); clicked = true }
                atDetent = true
                v = detent
                slider.doubleValue = v
            } else {
                atDetent = false
            }
        } else if slider.allowsTickMarkValuesOnly, v != lastValue {
            Self.click()
            clicked = true
        }
        guard abs(v - lastValue) > 1e-9 else { return }
        if step != nil, !clicked { Self.tick() }
        lastValue = v
        value.stringValue = format(v)
        onChange(v)
    }

    private static func click() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    /// The lightest pattern AppKit offers, for fine steps.
    private static func tick() {
        NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
    }
}

/// A labelled switch inside the menu; flipping it doesn't close the menu.
final class SwitchRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let toggle = MenuSwitch()
    /// Applies the change and returns the resulting state.
    private let onChange: (Bool) -> Bool

    init(title: String, isOn: Bool, onChange: @escaping (Bool) -> Bool) {
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: MenuMetrics.rowHeight + 4))
        autoresizingMask = .width
        self.title.stringValue = title
        self.title.font = .menuFont(ofSize: 0)
        toggle.state = isOn ? .on : .off
        toggle.target = self
        toggle.action = #selector(flipped)
        toggle.setAccessibilityLabel(title)
        [self.title, toggle].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let x = MenuMetrics.titleX
        let h = title.intrinsicContentSize.height
        title.frame = NSRect(x: x - 2, y: (bounds.height - h) / 2, width: bounds.width - x - 60, height: h)
        let size = toggle.intrinsicContentSize
        toggle.frame = NSRect(x: bounds.width - MenuMetrics.right - size.width, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height)
    }

    @objc private func flipped() {
        toggle.state = onChange(toggle.state == .on) ? .on : .off
    }

    var isOn: Bool {
        get { toggle.state == .on }
        set { toggle.state = newValue ? .on : .off }
    }
}

/// A small switch that shows the accent colour when on. NSSwitch draws grey in a menu: a menu
/// never counts as an active window, and AppKit has no public way to tint the switch.
final class MenuSwitch: NSControl {
    var state: NSControl.StateValue = .off {
        didSet { needsDisplay = true; setAccessibilityValue(state == .on) }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilitySubrole(.switch)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { NSSize(width: 28, height: 16) }

    override func draw(_ dirtyRect: NSRect) {
        let on = state == .on
        let track = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = track.height / 2
        (on ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.13)).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()

        let d = track.height - 3
        let knob = NSRect(x: on ? track.maxX - 1.5 - d : track.minX + 1.5, y: track.minY + 1.5, width: d, height: d)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
        shadow.shadowBlurRadius = 1.5
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: knob).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        state = state == .on ? .off : .on
        sendAction(action, to: target)
    }

    override func accessibilityPerformPress() -> Bool {
        state = state == .on ? .off : .on
        sendAction(action, to: target)
        return true
    }
}

/// Profiles in shortcut order (⌃1, ⌃2, …). Drag a name up or down to give it another number, as in
/// a reorderable list: the numbers stay put, the names move, and the menu stays open.
final class ProfileOrderView: NSView {
    private var names: [String]
    private let onMove: (Int, Int) -> Void
    private var keys: [NSTextField] = []
    /// Name rows in their current order; `chips[i]` sits in slot i.
    private var chips: [ProfileChip] = []
    private var drag: (chip: ProfileChip, from: Int, at: Int, offset: CGFloat)?
    private static let rowHeight: CGFloat = 28
    private static let top: CGFloat = 4
    /// Where names start, after the ⌃ numbers.
    static let nameX = MenuMetrics.titleX + 28

    /// While profile shortcuts are off the list still works, but reads as inactive.
    var isDimmed = false { didSet { alphaValue = isDimmed ? 0.45 : 1 } }

    init(names: [String], onMove: @escaping (Int, Int) -> Void) {
        self.names = names
        self.onMove = onMove
        super.init(frame: NSRect(x: 0, y: 0, width: 220, height: CGFloat(names.count) * Self.rowHeight + 2 * Self.top))
        autoresizingMask = .width
        wantsLayer = true
        for name in names {
            let chip = ProfileChip(name: name)
            chip.onAccessibilityMove = { [weak self, weak chip] step in
                guard let self, let chip, let i = self.chips.firstIndex(where: { $0 === chip }) else { return false }
                return self.move(from: i, to: i + step)
            }
            addSubview(chip)
            chips.append(chip)
        }
        // The numbers stay on top, so a lifted name shows the number it would take.
        for i in names.indices {
            let key = NSTextField(labelWithString: "⌃\(i + 1)")
            key.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            key.textColor = .secondaryLabelColor
            addSubview(key)
            keys.append(key)
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// A row's full width, inset like the menu's own highlight.
    private func slot(_ i: Int) -> NSRect {
        NSRect(x: MenuMetrics.highlightInset, y: Self.top + CGFloat(i) * Self.rowHeight,
               width: bounds.width - 2 * MenuMetrics.highlightInset, height: Self.rowHeight)
    }

    override func layout() {
        super.layout()
        for (i, key) in keys.enumerated() {
            let h = key.intrinsicContentSize.height
            key.frame = NSRect(x: MenuMetrics.titleX - 2, y: slot(i).midY - h / 2, width: 28, height: h)
        }
        for (i, chip) in chips.enumerated() where chip !== drag?.chip { chip.frame = slot(i) }
    }

    // MARK: Dragging

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard beginDrag(at: point) else { return }
        NSCursor.closedHand.push()
        // Menus track the mouse themselves; follow it here until the button comes up.
        while let next = window?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            dragged(to: convert(next.locationInWindow, from: nil))
        }
        NSCursor.pop()
        endDrag()
    }

    @discardableResult
    func beginDrag(at point: NSPoint) -> Bool {
        guard let from = chips.firstIndex(where: { $0.frame.contains(point) }) else { return false }
        let chip = chips[from]
        drag = (chip, from, from, point.y - chip.frame.minY)
        chip.isLifted = true
        // Above the other names, still under the numbers.
        addSubview(chip, positioned: .below, relativeTo: keys.first)
        return true
    }

    func dragged(to point: NSPoint) {
        guard var d = drag else { return }
        let y = min(max(point.y - d.offset, slot(0).minY), slot(chips.count - 1).minY)
        d.chip.frame.origin.y = y
        let target = min(max(Int(((y - Self.top) / Self.rowHeight).rounded()), 0), chips.count - 1)
        if target != d.at {
            chips.remove(at: d.at)
            chips.insert(d.chip, at: target)
            d.at = target
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.18
                ctx.allowsImplicitAnimation = true
                for (i, chip) in chips.enumerated() where chip !== d.chip { chip.animator().frame = slot(i) }
            }
        }
        drag = d
    }

    func endDrag() {
        guard let d = drag else { return }
        drag = nil
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            d.chip.animator().frame = slot(d.at)
        } completionHandler: {
            d.chip.isLifted = false
        }
        if d.at != d.from {
            names.insert(names.remove(at: d.from), at: d.at)
            onMove(d.from, d.at)
        }
    }

    /// VoiceOver's Move Up / Move Down.
    private func move(from: Int, to: Int) -> Bool {
        guard chips.indices.contains(from), chips.indices.contains(to), from != to else { return false }
        chips.insert(chips.remove(at: from), at: to)
        names.insert(names.remove(at: from), at: to)
        onMove(from, to)
        needsLayout = true
        return true
    }
}

/// One draggable name: the profile's name and a grip, lifted onto a soft card while dragged.
final class ProfileChip: NSView {
    var onAccessibilityMove: ((Int) -> Bool)?
    var isLifted = false { didSet { updateLift() } }
    private let label = NSTextField(labelWithString: "")
    private let grip = NSImageView()

    init(name: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.cornerCurve = .continuous
        label.stringValue = name
        label.font = .menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        grip.image = NSImage(systemSymbolName: "line.3.horizontal", accessibilityDescription: nil)
        grip.symbolConfiguration = .init(pointSize: 12, weight: .regular)
        grip.contentTintColor = .tertiaryLabelColor
        [label, grip].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(name)
        setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: "Move up") { [weak self] in self?.onAccessibilityMove?(-1) ?? false },
            NSAccessibilityCustomAction(name: "Move down") { [weak self] in self?.onAccessibilityMove?(1) ?? false },
        ])
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    /// The lifted name sits on the same soft fill as a highlighted menu row, and its grip brightens.
    private func updateLift() {
        layer?.backgroundColor = isLifted ? NSColor.labelColor.withAlphaComponent(0.1).cgColor : nil
        grip.contentTintColor = isLifted ? .secondaryLabelColor : .tertiaryLabelColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateLift()
    }

    override func layout() {
        super.layout()
        // Frames are in the row's own space, which starts at the highlight inset.
        let inset = MenuMetrics.highlightInset
        let h = label.intrinsicContentSize.height
        let gripWidth: CGFloat = 16
        grip.frame = NSRect(x: bounds.width - (MenuMetrics.right - inset) - gripWidth, y: (bounds.height - 14) / 2,
                            width: gripWidth, height: 14)
        let x = ProfileOrderView.nameX - inset - 2
        label.frame = NSRect(x: x, y: (bounds.height - h) / 2, width: grip.frame.minX - x - 8, height: h)
    }
}
