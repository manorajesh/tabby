import AppKit
import ServiceManagement

/// The menu bar menu. Settings live in a section that expands in place (the menu stays open)
/// and starts collapsed each time the menu opens.
final class StatusMenu: NSObject, NSMenuDelegate {
    let menu = NSMenu()

    private let bridge: SafariBridge
    private let isReady: () -> Bool
    private let showGuide: () -> Void
    private let showAbout: () -> Void
    private var settingsItems: [NSMenuItem] = []
    private lazy var settingsRow = DisclosureRow(title: "Settings") { [weak self] expanded in
        self?.setSettingsExpanded(expanded)
    }

    init(bridge: SafariBridge, isReady: @escaping () -> Bool,
         showGuide: @escaping () -> Void, showAbout: @escaping () -> Void) {
        self.bridge = bridge
        self.isReady = isReady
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
            value: Double(Settings.historySize), ticks: Settings.historyRange.count,
            format: { "\(Int($0))" }, onChange: { Settings.historySize = Int($0.rounded()) })
        let size = SliderRow(
            title: "Switcher size", range: Settings.overlayScaleRange, value: Settings.overlayScale, ticks: 0,
            format: { "\(Int(($0 * 100).rounded()))%" }, onChange: { Settings.overlayScale = $0 })
        return [
            viewItem(history),
            viewItem(size),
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

/// A labelled slider inside the menu, with its current value on the right.
final class SliderRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")
    private let slider = NSSlider()
    private let format: (Double) -> String
    private let onChange: (Double) -> Void

    init(title: String, range: ClosedRange<Double>, value initial: Double, ticks: Int,
         format: @escaping (Double) -> String, onChange: @escaping (Double) -> Void) {
        self.format = format
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: 48))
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
        title.frame = NSRect(x: x - 2, y: 4, width: bounds.width - x - right - 50, height: h)
        value.frame = NSRect(x: bounds.width - right - 50 + 2, y: 4, width: 50, height: h)
        slider.frame = NSRect(x: x - 4, y: 4 + h + 3, width: bounds.width - x - right + 8, height: 18)
    }

    @objc private func changed() {
        value.stringValue = format(slider.doubleValue)
        onChange(slider.doubleValue)
    }
}

/// A labelled switch inside the menu; flipping it doesn't close the menu.
final class SwitchRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let toggle = NSSwitch()
    /// Applies the change and returns the resulting state.
    private let onChange: (Bool) -> Bool

    init(title: String, isOn: Bool, onChange: @escaping (Bool) -> Bool) {
        self.onChange = onChange
        super.init(frame: NSRect(x: 0, y: 0, width: 240, height: MenuMetrics.rowHeight + 4))
        autoresizingMask = .width
        self.title.stringValue = title
        self.title.font = .menuFont(ofSize: 0)
        toggle.controlSize = .mini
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
