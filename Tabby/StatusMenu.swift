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

    func menuDidClose(_ menu: NSMenu) { previewSize(false) }

    private func makeSettingsItems() -> [NSMenuItem] {
        let enabled = bridge.extensionEnabled
        let history = SliderRow(
            title: "Recent tabs", range: Double(Settings.historyRange.lowerBound)...Double(Settings.historyRange.upperBound),
            value: Double(Settings.historySize), ticks: Settings.historyRange.count, topInset: 6,
            format: { "\(Int($0))" }, onChange: { Settings.historySize = Int($0.rounded()) })
        let size = SliderRow(
            title: "Switcher size", range: Settings.overlayScaleRange, value: Settings.overlayScale, ticks: 0,
            detent: 1, format: { "\(Int(($0 * 20).rounded()) * 5)%" }, onChange: { [weak self] value in
                let old = Settings.overlayScale
                Settings.overlayScale = value
                guard let self, old != Settings.overlayScale else { return }
                preview?.showPreview(over: previewFrame)
            })
        size.slider.onTracking = { [weak self] in self?.previewSize($0) }
        let profiles = NSMenuItem(title: "Profiles", action: nil, keyEquivalent: "")
        profiles.indentationLevel = 1
        profiles.submenu = makeProfilesMenu()
        return [
            viewItem(history),
            viewItem(size),
            profiles,
            viewItem(SwitchRow(title: "Launch at Login", isOn: SMAppService.mainApp.status == .enabled,
                               onChange: { [weak self] in self?.setLoginItem($0) ?? false })),
            item(enabled ? "Safari Extension: On" : "Turn On Safari Extension…", #selector(openExtensionSettings),
                 indent: true),
            item("Setup Guide…", #selector(guide), indent: true),
        ]
    }

    /// The shortcuts switch, then the profiles in shortcut order, dragged to reorder.
    private func makeProfilesMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let names = Array(profileNames().prefix(9))
        var list: ProfileOrderView?
        if names.count > 1 {
            list = ProfileOrderView(names: names) { [weak self] from, to in self?.moveProfile(from, to) }
            list?.isDimmed = !Settings.profileShortcuts
        }
        menu.addItem(viewItem(SwitchRow(title: "Profile Shortcuts", isOn: Settings.profileShortcuts, indent: false) { on in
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

final class TrackingSlider: NSSlider {
    var onTracking: ((Bool) -> Void)?

    override func mouseDown(with event: NSEvent) {
        onTracking?(true)
        defer { onTracking?(false) }
        super.mouseDown(with: event)
    }
}

/// A labelled slider inside the menu, with its current value on the right. With tick marks it
/// clicks (on a Force Touch trackpad) at each tick; with a `detent` it sticks there and clicks
/// on arrival.
final class SliderRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let value = NSTextField(labelWithString: "")
    fileprivate let slider = TrackingSlider()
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
    private let indented: Bool

    init(title: String, isOn: Bool, indent: Bool = true, onChange: @escaping (Bool) -> Bool) {
        self.onChange = onChange
        self.indented = indent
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
        let x = MenuMetrics.titleX + (indented ? MenuMetrics.indent : 0)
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
