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
    private var settingsItems: [NSMenuItem] = []
    private lazy var settingsRow = DisclosureRow(title: "Settings") { [weak self] expanded in
        self?.setSettingsExpanded(expanded)
    }

    init(bridge: SafariBridge, isReady: @escaping () -> Bool, profiles: @escaping () -> [String],
         moveProfile: @escaping (Int, Int) -> Void,
         showGuide: @escaping () -> Void, showAbout: @escaping () -> Void) {
        self.bridge = bridge
        self.isReady = isReady
        self.profileNames = profiles
        self.moveProfile = moveProfile
        self.showGuide = showGuide
        self.showAbout = showAbout
        super.init()
        menu.delegate = self
        menu.autoenablesItems = false
        // No item uses a checkmark, so titles keep one position that custom rows can match. The
        // menu is already wide enough for the settings section: an open menu doesn't widen when
        // items are added.
        let font = NSFont.menuFont(ofSize: 0)
        let widest = ["Turn On Safari Extension…", "Switched tabs 999,999 times"]
            .map { NSAttributedString(string: $0, attributes: [.font: font]).size().width }.max() ?? 0
        menu.minimumWidth = (MenuMetrics.titleX + MenuMetrics.indent + widest + 72).rounded(.up)
    }

    // MARK: Building

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        bridge.refreshExtensionState()

        let header = NSMenuItem(title: isReady() ? "tabby is ready" : "tabby needs the Safari extension",
                                action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())

        settingsRow.isExpanded = false
        let settings = NSMenuItem()
        settings.view = settingsRow
        menu.addItem(settings)
        // The section is built up front but hidden: an open menu sizes its titles from the items
        // it had when it opened, so adding them later would truncate them.
        settingsItems = makeSettingsItems()
        settingsItems.forEach { $0.isHidden = true; menu.addItem($0) }

        menu.addItem(.separator())
        menu.addItem(item("About tabby", #selector(about)))
        let quit = NSMenuItem(title: "Quit tabby", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)

        menu.insertItem(countItem(), at: 1)
        if Glass.isFallback { menu.insertItem(fallbackItem(), at: 2) }
    }

    /// Explains the exclamation mark on the menu bar icon.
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

    private func setSettingsExpanded(_ expanded: Bool) {
        settingsItems.forEach { $0.isHidden = !expanded }
    }

    private func makeSettingsItems() -> [NSMenuItem] {
        let enabled = bridge.extensionEnabled
        let history = SliderRow(
            title: "Recent tabs", range: Double(Settings.historyRange.lowerBound)...Double(Settings.historyRange.upperBound),
            value: Double(Settings.historySize), ticks: Settings.historyRange.count, topInset: 6,
            format: { "\(Int($0))" }, onChange: { Settings.historySize = Int($0.rounded()) })
        let size = SliderRow(
            title: "Switcher size", range: Settings.overlayScaleRange, value: Settings.overlayScale, ticks: 0,
            detent: 1, format: { "\(Int(($0 * 100).rounded()))%" }, onChange: { Settings.overlayScale = $0 })
        let names = profileNames()
        let profiles = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profiles.indentationLevel = 1
        func shortcuts(_ names: [String]) -> String {
            names.isEmpty ? "None found yet"
                : names.prefix(9).enumerated().map { "⌃\($0.offset + 1) \($0.element)" }.joined(separator: "   ")
        }
        profiles.subtitle = shortcuts(names)
        // Reordering, in a submenu so the menu stays short.
        if names.count > 1 {
            let order = NSMenu()
            order.autoenablesItems = false
            order.addItem(viewItem(ProfileOrderView(names: Array(names.prefix(9))) { [weak self, weak profiles] from, to in
                self?.moveProfile(from, to)
                profiles?.subtitle = shortcuts(self?.profileNames() ?? [])
            }))
            profiles.submenu = order
        } else {
            profiles.isEnabled = false
        }
        return [
            viewItem(history),
            viewItem(size),
            profiles,
            item(enabled ? "Safari Extension: On" : "Turn On Safari Extension…", #selector(openExtensionSettings),
                 indent: true),
            viewItem(SwitchRow(title: "Launch at Login", isOn: SMAppService.mainApp.status == .enabled,
                               onChange: { [weak self] in self?.setLoginItem($0) ?? false })),
            item("Setup Guide…", #selector(guide), indent: true),
        ]
    }

    private func viewItem(_ view: NSView) -> NSMenuItem {
        let item = NSMenuItem()
        item.view = view
        return item
    }

    private func item(_ title: String, _ action: Selector, indent: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.indentationLevel = indent ? 1 : 0
        return item
    }

    // MARK: Actions

    @objc private func about() { showAbout() }
    @objc private func guide() { showGuide() }
    @objc private func openExtensionSettings() { bridge.showExtensionSettings() }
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
private enum MenuMetrics {
    /// Inset of the selection highlight from the menu's edges.
    static let highlightInset: CGFloat = 5
    /// Where item text starts; a label's frame sits 2pt left of its text.
    static let titleX: CGFloat = 16
    /// Extra inset for indentation level 1.
    static let indent: CGFloat = 12
    /// Right margin, matching key equivalents.
    static let right: CGFloat = 16
    static let rowHeight: CGFloat = 24
}

/// A menu row that expands or collapses a section in place, like a disclosure triangle.
/// Clicking a custom-view item doesn't close the menu.
final class DisclosureRow: NSView {
    var isExpanded = false {
        didSet { chevron.image = NSImage(systemSymbolName: isExpanded ? "chevron.down" : "chevron.right",
                                         accessibilityDescription: nil) }
    }
    private let label = NSTextField(labelWithString: "")
    private let chevron = NSImageView()
    private let onToggle: (Bool) -> Void

    init(title: String, onToggle: @escaping (Bool) -> Void) {
        self.onToggle = onToggle
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: MenuMetrics.rowHeight))
        autoresizingMask = .width
        label.stringValue = title
        label.font = .menuFont(ofSize: 0)
        chevron.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        addSubview(label)
        addSubview(chevron)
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
        chevron.frame = NSRect(x: bounds.width - MenuMetrics.right - 12, y: (bounds.height - 14) / 2, width: 14, height: 14)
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
        chevron.contentTintColor = on ? .selectedMenuItemTextColor : .secondaryLabelColor
    }

    override func mouseUp(with event: NSEvent) { toggle() }

    func toggle() {
        isExpanded.toggle()
        onToggle(isExpanded)
        needsDisplay = true
    }
}

/// A labelled slider inside the menu, with its current value on the right. With tick marks it
/// clicks (on a Force Touch trackpad) at each tick; with a `detent` it sticks there and clicks
/// on arrival.
final class SliderRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")
    private let slider = NSSlider()
    private let format: (Double) -> String
    private let onChange: (Double) -> Void
    private let topInset: CGFloat
    private let detent: Double?
    private var lastValue: Double
    private var atDetent: Bool

    /// The slider snaps to the detent within `catchRadius` of it and lets go past `releaseRadius`,
    /// so it takes a deliberate drag to leave.
    private static let catchRadius = 0.03, releaseRadius = 0.07

    init(title: String, range: ClosedRange<Double>, value initial: Double, ticks: Int, topInset: CGFloat = 0,
         detent: Double? = nil, format: @escaping (Double) -> String, onChange: @escaping (Double) -> Void) {
        self.format = format
        self.onChange = onChange
        self.topInset = topInset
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
        let x = MenuMetrics.titleX + MenuMetrics.indent, right = MenuMetrics.right
        let h = title.intrinsicContentSize.height
        let top = 4 + topInset
        title.frame = NSRect(x: x - 2, y: top, width: bounds.width - x - right - 50, height: h)
        value.frame = NSRect(x: bounds.width - right - 50 + 2, y: top, width: 50, height: h)
        slider.frame = NSRect(x: x - 4, y: top + h + 3, width: bounds.width - x - right + 8, height: 18)
    }

    @objc private func changed() {
        var v = slider.doubleValue
        if let detent {
            let distance = abs(v - detent)
            if atDetent ? distance < Self.releaseRadius : distance < Self.catchRadius {
                if !atDetent { Self.click() }
                atDetent = true
                v = detent
                slider.doubleValue = v
            } else {
                atDetent = false
            }
        } else if slider.allowsTickMarkValuesOnly, v != lastValue {
            Self.click()
        }
        guard v != lastValue else { return }
        lastValue = v
        value.stringValue = format(v)
        onChange(v)
    }

    private static func click() {
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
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
        let x = MenuMetrics.titleX + MenuMetrics.indent
        let h = title.intrinsicContentSize.height
        title.frame = NSRect(x: x - 2, y: (bounds.height - h) / 2, width: bounds.width - x - 60, height: h)
        let size = toggle.intrinsicContentSize
        toggle.frame = NSRect(x: bounds.width - MenuMetrics.right - size.width, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height)
    }

    @objc private func flipped() {
        toggle.state = onChange(toggle.state == .on) ? .on : .off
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

/// Profiles in shortcut order (⌃1, ⌃2, …), each with buttons to move it up or down. Clicks don't
/// close the menu, so a profile can be moved several places at once.
final class ProfileOrderView: NSView {
    private var names: [String]
    private let onMove: (Int, Int) -> Void
    private var rows: [(key: NSTextField, name: NSTextField, up: NSButton, down: NSButton)] = []
    private static let rowHeight: CGFloat = 26

    init(names: [String], onMove: @escaping (Int, Int) -> Void) {
        self.names = names
        self.onMove = onMove
        super.init(frame: NSRect(x: 0, y: 0, width: 200, height: CGFloat(names.count) * Self.rowHeight + 8))
        for i in names.indices {
            let key = NSTextField(labelWithString: "⌃\(i + 1)")
            key.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
            key.textColor = .secondaryLabelColor
            let name = NSTextField(labelWithString: "")
            name.font = .menuFont(ofSize: 0)
            name.lineBreakMode = .byTruncatingTail
            let up = button("chevron.up", "Move up", #selector(shiftUp(_:)), tag: i)
            let down = button("chevron.down", "Move down", #selector(shiftDown(_:)), tag: i)
            [key, name, up, down].forEach(addSubview)
            rows.append((key, name, up, down))
        }
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    private func button(_ symbol: String, _ label: String, _ action: Selector, tag: Int) -> NSButton {
        let b = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: self, action: action)
        b.isBordered = false
        b.symbolConfiguration = .init(pointSize: 11, weight: .semibold)
        b.contentTintColor = .secondaryLabelColor
        b.tag = tag
        return b
    }

    private func refresh() {
        for (i, row) in rows.enumerated() {
            row.name.stringValue = names[i]
            row.up.isEnabled = i > 0
            row.down.isEnabled = i < names.count - 1
            row.up.setAccessibilityLabel("Move \(names[i]) up")
            row.down.setAccessibilityLabel("Move \(names[i]) down")
        }
    }

    @objc private func shiftUp(_ sender: NSButton) { move(sender.tag, by: -1) }
    @objc private func shiftDown(_ sender: NSButton) { move(sender.tag, by: 1) }

    private func move(_ i: Int, by step: Int) {
        let j = i + step
        guard names.indices.contains(i), names.indices.contains(j) else { return }
        names.swapAt(i, j)
        onMove(i, j)
        refresh()
    }

    override func layout() {
        super.layout()
        let x = MenuMetrics.titleX
        for (i, row) in rows.enumerated() {
            let y = 4 + CGFloat(i) * Self.rowHeight
            let h = row.name.intrinsicContentSize.height
            row.key.frame = NSRect(x: x - 2, y: y + (Self.rowHeight - h) / 2, width: 30, height: h)
            row.down.frame = NSRect(x: bounds.width - MenuMetrics.right - 20, y: y + 3, width: 20, height: 20)
            row.up.frame = NSRect(x: row.down.frame.minX - 24, y: y + 3, width: 20, height: 20)
            row.name.frame = NSRect(x: x + 30, y: y + (Self.rowHeight - h) / 2, width: row.up.frame.minX - x - 36, height: h)
        }
    }
}

