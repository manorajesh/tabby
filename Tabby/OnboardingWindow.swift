import AppKit

/// The first-launch guide: turns on the Safari extension, website access and Safari control,
/// one step at a time, with each permission's live state. Also reachable from the menu bar.
final class OnboardingWindow: NSWindowController, NSWindowDelegate {
    enum Step: Int, CaseIterable { case welcome, safariExtension, safariControl, profiles, done }

    private let bridge: SafariBridge
    private let onClose: () -> Void
    private var step = Step.welcome
    /// Whether the page that explains Safari control has been shown: macOS's prompt for it waits
    /// for that.
    private(set) var hasReachedSafariControl = false
    private var refreshTask: Task<Void, Never>?
    private var automation = SafariBridge.AutomationState.notAsked

    private let body = NSStackView()
    private let backButton = NSButton(title: "Back", target: nil, action: nil)
    private let nextButton = NSButton(title: "Continue", target: nil, action: nil)
    private let dots = NSStackView()

    init(bridge: SafariBridge, onClose: @escaping () -> Void) {
        self.bridge = bridge
        self.onClose = onClose
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 470),
                              styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        buildFrame()
        show(.welcome)
    }

    required init?(coder: NSCoder) { fatalError() }

    func present() {
        window?.center()
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
        startRefreshing()
    }

    func windowWillClose(_ notification: Notification) {
        refreshTask?.cancel()
        refreshTask = nil
        onClose()
    }

    // MARK: Layout

    private func buildFrame() {
        guard let content = window?.contentView else { return }
        body.orientation = .vertical
        body.alignment = .centerX
        body.spacing = 14
        body.translatesAutoresizingMaskIntoConstraints = false

        backButton.target = self
        backButton.action = #selector(back)
        backButton.bezelStyle = .push
        nextButton.target = self
        nextButton.action = #selector(next)
        nextButton.bezelStyle = .push
        nextButton.keyEquivalent = "\r"

        dots.orientation = .horizontal
        dots.spacing = 6
        let footer = NSStackView(views: [backButton, NSView(), dots, NSView(), nextButton])
        footer.distribution = .fill
        footer.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(body)
        content.addSubview(footer)
        // Each page sits in the middle of the space between the title bar and the buttons.
        let area = NSLayoutGuide()
        content.addLayoutGuide(area)
        NSLayoutConstraint.activate([
            area.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
            area.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -12),
            area.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 44),
            area.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -44),
            body.centerYAnchor.constraint(equalTo: area.centerYAnchor),
            body.centerXAnchor.constraint(equalTo: area.centerXAnchor),
            body.topAnchor.constraint(greaterThanOrEqualTo: area.topAnchor),
            body.leadingAnchor.constraint(greaterThanOrEqualTo: area.leadingAnchor),
            body.widthAnchor.constraint(lessThanOrEqualTo: area.widthAnchor),
            footer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
            backButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
            nextButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 90),
        ])
    }

    private func show(_ newStep: Step) {
        step = newStep
        if step.rawValue >= Step.safariControl.rawValue { hasReachedSafariControl = true }
        body.arrangedSubviews.forEach { $0.removeFromSuperview() }
        switch step {
        case .welcome: welcomePage()
        case .safariExtension: extensionPage()
        case .safariControl: controlPage()
        case .profiles: profilesPage()
        case .done: donePage()
        }
        backButton.isHidden = step == .welcome
        nextButton.title = step == .done ? "Done" : "Continue"
        dots.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for s in Step.allCases {
            let dot = NSView()
            dot.wantsLayer = true
            dot.layer?.cornerRadius = 3.5
            dot.layer?.backgroundColor = (s == step ? NSColor.controlAccentColor : NSColor.tertiaryLabelColor).cgColor
            dot.widthAnchor.constraint(equalToConstant: 7).isActive = true
            dot.heightAnchor.constraint(equalToConstant: 7).isActive = true
            dots.addArrangedSubview(dot)
        }
        refresh()
    }

    @objc private func back() {
        if let prev = Step(rawValue: step.rawValue - 1) { show(prev) }
    }

    @objc private func next() {
        if let following = Step(rawValue: step.rawValue + 1) { show(following) } else { close() }
    }

    // MARK: Pages

    private func welcomePage() {
        let icon = NSImageView(image: AppInfo.icon)
        icon.widthAnchor.constraint(equalToConstant: 112).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 112).isActive = true
        body.addArrangedSubview(icon)
        body.addArrangedSubview(title("Welcome to tabby"))
        body.addArrangedSubview(text(
            "Give Safari Arc’s shortcuts. Press Control-Tab to return to your last tab "
            + "or Control-1 through Control-9 to switch profiles in place."))
        body.addArrangedSubview(text("Setup takes about a minute.", secondary: true))
    }

    private let extensionRow = StatusRow()
    private let previewsRow = StatusRow()

    private func extensionPage() {
        body.addArrangedSubview(symbol("puzzlepiece.extension"))
        body.addArrangedSubview(title("Turn on the Safari extension"))
        body.addArrangedSubview(text(
            "tabby's extension keeps track of your recent tabs and their previews. It never leaves your Mac."))
        body.addArrangedSubview(steps([
            "Click Open Safari Settings.",
            "Tick the box next to tabby.",
            "Click Edit Websites… and set tabby to Allow, so it can show tab previews.",
        ]))
        body.addArrangedSubview(button("Open Safari Settings", #selector(openExtensionSettings)))
        body.addArrangedSubview(rows([extensionRow, previewsRow]))
        body.addArrangedSubview(text(
            "Don't see tabby in the list? In Safari Settings → Advanced, turn on “Show features for web "
            + "developers”, then turn on Developer → “Allow unsigned extensions”.", secondary: true, small: true))
    }

    private let controlRow = StatusRow()
    private lazy var controlButton = button("Allow Safari Control", #selector(askAutomation))

    private func controlPage() {
        body.addArrangedSubview(symbol("bolt.fill"))
        body.addArrangedSubview(title("Let tabby control Safari"))
        body.addArrangedSubview(text(
            "Safari control lets tabby switch profiles and makes tab switching faster. "
            + "If you skip this step, you can still switch tabs with the extension."))
        body.addArrangedSubview(controlButton)
        body.addArrangedSubview(rows([controlRow]))
    }

    private func profilesPage() {
        body.addArrangedSubview(symbol("person.2"))
        body.addArrangedSubview(title("Use profiles like Arc spaces"))
        body.addArrangedSubview(text(
            "If you use Safari profiles, press Control-1 through Control-9 to switch between them, "
            + "and Control-0 to go back to the one before. "
            + "Your tabs stay open in each profile’s window."))
        body.addArrangedSubview(steps([
            "In Safari Settings → Profiles, enable tabby for each profile you use.",
            "Open a website in each profile so tabby can recognize it.",
            "In tabby → Settings → Profiles, drag names to assign shortcuts or turn Profile Shortcuts off.",
        ]))
        body.addArrangedSubview(text("Turning shortcuts off brings back hidden windows.", secondary: true))
    }

    /// The steps whose permission still isn't on. Both can be skipped, so the last page says so.
    /// While Safari is closed macOS can't say whether tabby may control it: an unknown (nil) answer
    /// then doesn't count as off.
    static func missing(extensionOn: Bool, safariControl: Bool?, safariIsOpen: Bool) -> [Step] {
        (extensionOn ? [] : [.safariExtension]) + (safariControl ?? !safariIsOpen ? [] : [.safariControl])
    }

    private var missing: [Step] {
        Self.missing(extensionOn: bridge.extensionEnabled, safariControl: bridge.automationAllowed,
                     safariIsOpen: SafariBridge.safariStart > 0)
    }
    /// What the last page was built with.
    private var shownMissing: [Step] = []

    private func donePage() {
        shownMissing = missing
        body.addArrangedSubview(symbol(missing.isEmpty ? "checkmark.circle" : "exclamationmark.circle"))
        body.addArrangedSubview(title(missing.isEmpty ? "You're all set" : "Almost there"))
        if !missing.isEmpty {
            let list = NSStackView(views: missing.map(missingRow))
            list.orientation = .vertical
            list.alignment = .leading
            body.addArrangedSubview(list)
        }
        body.addArrangedSubview(text(
            "In Safari, hold Control and press Tab. Press Tab again to move along, Shift-Tab to go back, "
            + "and let go of Control to switch. Esc cancels."))
        body.addArrangedSubview(text(
            "As in Arc, Shift-Command-C copies the page's link, and a playing video follows you to other tabs."))
        let login = NSButton(checkboxWithTitle: "Open tabby at login", target: self, action: #selector(toggleLogin(_:)))
        login.state = LoginItem.isEnabled ? .on : .off
        body.addArrangedSubview(login)
        body.addArrangedSubview(text("tabby lives in the menu bar. This guide is there too.", secondary: true))
    }

    /// What's off and what that costs, with a way back to its page.
    private func missingRow(_ step: Step) -> NSView {
        let status = StatusRow()
        status.set(false, step == .safariExtension ? "The Safari extension is off. Control-Tab needs it."
                   : "Safari control is off. Switching profiles needs it.")
        let back = NSButton(title: "Set Up…", target: self, action: #selector(goToStep(_:)))
        back.bezelStyle = .push
        back.controlSize = .small
        back.tag = step.rawValue
        back.setAccessibilityLabel(step == .safariExtension ? "Set up the Safari extension" : "Set up Safari control")
        let row = NSStackView(views: [status, back])
        row.spacing = 10
        return row
    }

    @objc private func goToStep(_ sender: NSButton) {
        if let step = Step(rawValue: sender.tag) { show(step) }
    }

    // MARK: Actions and live state

    @objc private func openExtensionSettings() { bridge.showExtensionSettings() }

    @objc private func askAutomation() {
        if automation == .denied {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                NSWorkspace.shared.open(url)
            }
            return
        }
        bridge.automationState(ask: true) { [weak self] state in
            self?.automation = state
            self?.refresh()
        }
    }

    @objc private func toggleLogin(_ sender: NSButton) {
        sender.state = LoginItem.setEnabled(sender.state == .on) ? .on : .off
    }

    private func startRefreshing() {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(1))) != nil {
                guard !Task.isCancelled, let self else { return }
                self.refreshFromSafari()
            }
        }
    }

    private func refreshFromSafari() {
        bridge.refreshExtensionState()
        bridge.automationState(ask: false) { [weak self] state in
            self?.automation = state
            self?.refresh()
        }
    }

    private func refresh() {
        if step == .done, missing != shownMissing { return show(.done) }
        let on = bridge.extensionEnabled
        extensionRow.set(on, on ? "Extension is on" : "Extension is off")
        let previews = TabStore.hasReceivedPreview
        previewsRow.set(previews, previews ? "Tab previews are working"
                        : on ? "Waiting for a tab preview: allow websites, then switch tabs in Safari"
                        : "Tab previews need website access")
        switch automation {
        case .allowed: controlRow.set(true, "tabby can control Safari")
        case .denied: controlRow.set(false, "Not allowed. Turn on Safari under tabby in Automation settings.")
        case .notAsked: controlRow.set(false, "Not allowed yet")
        }
        controlButton.title = automation == .denied ? "Open Automation Settings" : "Allow Safari Control"
        controlButton.isEnabled = automation != .allowed
    }

    // MARK: Building blocks

    private func title(_ string: String) -> NSTextField {
        let label = NSTextField(labelWithString: string)
        label.font = .systemFont(ofSize: 22, weight: .bold)
        return label
    }

    private func text(_ string: String, secondary: Bool = false, small: Bool = false) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: string)
        label.alignment = .center
        label.font = .systemFont(ofSize: small ? NSFont.smallSystemFontSize : NSFont.systemFontSize)
        label.textColor = secondary ? .secondaryLabelColor : .labelColor
        label.preferredMaxLayoutWidth = 430
        return label
    }

    private func symbol(_ name: String) -> NSImageView {
        let view = NSImageView(image: NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
        view.symbolConfiguration = .init(pointSize: 40, weight: .regular)
        view.contentTintColor = .controlAccentColor
        return view
    }

    private func steps(_ lines: [String]) -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        for (i, line) in lines.enumerated() {
            let label = NSTextField(wrappingLabelWithString: "\(i + 1).  \(line)")
            label.preferredMaxLayoutWidth = 400
            stack.addArrangedSubview(label)
        }
        return stack
    }

    private func rows(_ rows: [StatusRow]) -> NSView {
        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        return stack
    }

    private func button(_ title: String, _ action: Selector) -> NSButton {
        let button = NSButton(title: title, target: self, action: action)
        button.bezelStyle = .push
        button.controlSize = .large
        return button
    }
}

/// A check or empty circle with a line of text.
private final class StatusRow: NSStackView {
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")

    init() {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .firstBaseline
        spacing = 6
        label.preferredMaxLayoutWidth = 380
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        addArrangedSubview(icon)
        addArrangedSubview(label)
    }

    required init?(coder: NSCoder) { fatalError() }

    func set(_ ok: Bool, _ text: String) {
        icon.image = NSImage(systemSymbolName: ok ? "checkmark.circle.fill" : "circle", accessibilityDescription: nil)
        icon.contentTintColor = ok ? .systemGreen : .tertiaryLabelColor
        label.stringValue = text
        label.textColor = ok ? .labelColor : .secondaryLabelColor
    }
}
