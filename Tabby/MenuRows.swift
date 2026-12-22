import AppKit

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
    static let good = NSColor(name: nil) { @Sendable appearance in
        appearance.isDark ? NSColor(srgbRed: 0.45, green: 0.74, blue: 0.52, alpha: 0.9)
            : NSColor(srgbRed: 0.22, green: 0.55, blue: 0.32, alpha: 0.9)
    }
    static let bad = NSColor(name: nil) { @Sendable appearance in
        appearance.isDark ? NSColor(srgbRed: 0.86, green: 0.47, blue: 0.44, alpha: 0.9)
            : NSColor(srgbRed: 0.72, green: 0.27, blue: 0.24, alpha: 0.9)
    }
}

/// A menu row that Return or Space presses while the keyboard has it highlighted, as they do an
/// ordinary menu item. The menu makes the highlighted row first responder.
class PressableMenuRow: NSView {
    func press() {}

    override var acceptsFirstResponder: Bool { true }
    override var focusRingType: NSFocusRingType { get { .none } set {} }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case 36, 76, 49: press()   // Return, Enter, Space
        default: super.keyDown(with: event)
        }
    }
}

/// A clickable menu row with a status symbol on the right, lined up with the switches: a soft
/// green check when all's well, a soft red mark when something needs doing.
final class StatusMenuRow: PressableMenuRow {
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
        label.setAccessibilityElement(false)
        setAccessibilityElement(true)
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
    override func press() { onClick() }

    override func accessibilityPerformPress() -> Bool {
        onClick()
        return true
    }
}

/// A menu row that expands or collapses a section in place, like a disclosure triangle.
/// Clicking a custom-view item doesn't close the menu.
final class DisclosureRow: PressableMenuRow {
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
        label.setAccessibilityElement(false)
        setAccessibilityElement(true)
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
    override func press() { toggle() }

    /// VoiceOver (and other assistive apps) can open and close the section too.
    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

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
    let slider = TrackingSlider()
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
        slider.setAccessibilityLabel(title)
        slider.setAccessibilityValueDescription(format(initial))
        value.setAccessibilityElement(false)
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
        slider.setAccessibilityValueDescription(format(v))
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
final class SwitchRow: PressableMenuRow {
    private let title = NSTextField(labelWithString: "")
    private let toggle = MenuSwitch()
    /// Applies the change and returns the resulting state.
    private let onChange: (Bool) -> Bool
    /// Off, the row is dimmed and nothing flips its switch.
    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1 : 0.45
            toggle.isEnabled = isEnabled
        }
    }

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

    override func press() {
        guard isEnabled else { return }
        toggle.state = onChange(toggle.state != .on) ? .on : .off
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
        guard isEnabled, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        state = state == .on ? .off : .on
        sendAction(action, to: target)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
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
            MainActor.assumeIsolated { d.chip.isLifted = false }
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
