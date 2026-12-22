import AppKit

/// Where a search in the switcher is typed: a see-through panel over the switcher's field, which has
/// the keyboard. The switcher itself never takes it, so when a search ends, Safari has the keyboard
/// back at once, not after the switcher has faded out. Made for one search and dropped after it.
///
/// A non-activating panel can have the keyboard while Safari stays the active app, and a real text
/// field works with every input method.
final class SearchField: NSPanel, NSTextFieldDelegate {
    /// The text changed.
    var onType: ((String) -> Void)?
    /// A key that moves, switches or leaves.
    var onKey: ((KeyTap.Action) -> Void)?
    /// The keyboard has gone elsewhere, or a mouse button was pressed in another app's window.
    var onLeave: (() -> Void)?

    private let field = NSTextField()
    private var clicks: Any?
    /// Control is still down from opening the search, and the "/" may be too.
    private var isControlLeft = true
    private var hasTyped = false
    /// The text `onType` last heard of.
    private var reported = ""

    var text: String { field.stringValue }

    init(level: NSWindow.Level, behavior: NSWindow.CollectionBehavior) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 200, height: 24),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        self.level = level
        collectionBehavior = behavior
        // White text, whatever the system's appearance: what's selected has to be dark.
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        // Clicks go to the switcher under it.
        ignoresMouseEvents = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.delegate = self
        field.setAccessibilityLabel("Search open tabs")
        contentView = field
    }

    override var canBecomeKey: Bool { true }

    /// Takes the keyboard. Nothing shows until the field has a place.
    func begin() {
        alphaValue = 0
        orderFrontRegardless()
        makeKey()
        makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            // Names and addresses aren't prose: no corrections, suggestions or spelling marks.
            editor.isContinuousSpellCheckingEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.inlinePredictionType = .no
        }
        clicks = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in
            guard let self, !Self.isInFront(of: self.level, at: NSEvent.mouseLocation) else { return }
            self.onLeave?()
        }
    }

    /// Whether what a click at `point` hits is in front of the switcher: an input method's
    /// candidates, the accents of a held key or the emoji picker, all of them part of typing.
    private static func isInFront(of level: NSWindow.Level, at point: NSPoint) -> Bool {
        let number = CGWindowID(NSWindow.windowNumber(at: point, belowWindowWithWindowNumber: 0))
        let found = CGWindowListCopyWindowInfo(.optionIncludingWindow, number) as? [[CFString: Any]]
        return (found?.first?[kCGWindowLayer] as? Int).map { $0 >= level.rawValue } ?? false
    }

    /// Puts the text's line over `frame`, on the screen.
    func place(over frame: NSRect, font: NSFont, ink: NSColor) {
        field.font = font
        field.textColor = ink
        (field.currentEditor() as? NSTextView)?.insertionPointColor = ink
        let height = field.intrinsicContentSize.height
        setFrame(NSRect(x: frame.minX, y: frame.midY - height / 2, width: frame.width, height: height), display: true)
        isPlaced = true
        showIfPlaced()
    }

    /// Set while the switcher moves its own picture of the field. Typing goes on.
    var isHiddenWhileMoving = false { didSet { showIfPlaced() } }
    private var isPlaced = false

    private func showIfPlaced() { alphaValue = isPlaced && !isHiddenWhileMoving ? 1 : 0 }

    func end() {
        (onType, onKey, onLeave) = (nil, nil, nil)
        if let clicks { NSEvent.removeMonitor(clicks) }
        clicks = nil
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        // Not in the middle of AppKit's own change of key window.
        DispatchQueue.main.async { [weak self] in self?.onLeave?() }
    }

    // MARK: Keys

    /// Typing starts while Control is still on its way up: until it's let go, a letter counts as
    /// typed without it. A "/" still held down doesn't repeat into the field.
    override func sendEvent(_ event: NSEvent) {
        // Control may have been let go before this panel had the keyboard to hear of it.
        if event.type == .keyDown, !event.modifierFlags.contains(.control) { isControlLeft = false }
        switch event.type {
        case .keyDown where event.isARepeat && !hasTyped: return
        case .keyDown:
            hasTyped = true
            super.sendEvent(isControlLeft ? Self.withoutControl(event) : event)
            // Text an input method is still composing is searched for as well, but isn't a change
            // the field tells of.
            report()
        case .flagsChanged:
            if !event.modifierFlags.contains(.control) { isControlLeft = false }
            super.sendEvent(event)
        default: super.sendEvent(event)
        }
    }

    static func withoutControl(_ event: NSEvent) -> NSEvent {
        guard event.modifierFlags.contains(.control) else { return event }
        let flags = event.modifierFlags.subtracting(.control)
        // Not a changed copy of its CGEvent: a text field takes no notice of one.
        return NSEvent.keyEvent(
            with: event.type, location: event.locationInWindow, modifierFlags: flags, timestamp: event.timestamp,
            windowNumber: event.windowNumber, context: nil, characters: event.characters(byApplyingModifiers: flags) ?? "",
            charactersIgnoringModifiers: event.charactersIgnoringModifiers ?? "", isARepeat: event.isARepeat,
            keyCode: event.keyCode) ?? event
    }

    /// tabby has no Edit menu to give these their meaning.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard let action = Self.editing(for: event) else { return false }
        return firstResponder?.tryToPerform(action, with: nil) ?? false
    }

    /// By the letter typed with Command held: a Russian or Greek layout has a Latin one for shortcuts.
    static func editing(for event: NSEvent) -> Selector? {
        guard event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return nil }
        return switch event.characters {
        case "v": #selector(NSText.paste(_:))
        case "c": #selector(NSText.copy(_:))
        case "x": #selector(NSText.cut(_:))
        case "a": #selector(NSText.selectAll(_:))
        default: nil
        }
    }

    func controlTextDidChange(_ notification: Notification) { report() }

    private func report() {
        // An accent typed ahead of its letter (´ and then a) isn't anything to search for yet.
        if let editor = field.currentEditor() as? NSTextView, editor.hasMarkedText(),
           !Self.hasLetter((editor.string as NSString).substring(with: editor.markedRange())) { return }
        let text = text
        guard text != reported else { return }
        reported = text
        onType?(text)
    }

    /// ˆ and ˇ count as letters to Unicode, but are accents here.
    static func hasLetter(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && $0.properties.generalCategory != .modifierLetter }
    }

    /// Keys the input method didn't take for itself.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard let action = Self.action(for: command) else { return false }
        onKey?(action)
        return true
    }

    static func action(for command: Selector) -> KeyTap.Action? {
        switch command {
        case #selector(NSResponder.moveLeft(_:)): .move(.left)
        case #selector(NSResponder.moveRight(_:)): .move(.right)
        case #selector(NSResponder.moveUp(_:)): .move(.up)
        case #selector(NSResponder.moveDown(_:)): .move(.down)
        case #selector(NSResponder.insertTab(_:)): .step(reverse: false, isRepeat: false)
        case #selector(NSResponder.insertBacktab(_:)): .step(reverse: true, isRepeat: false)
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)): .commit
        case #selector(NSResponder.cancelOperation(_:)): .cancel
        default: nil
        }
    }
}
