import AppKit

/// The menu's updates row. It changes in place as tabby checks, downloads and installs, so the
/// menu stays open and shows what's happening:
///
///     Check for Updates…
///     Checking for Updates…          ◌  (spinner)
///     tabby is up to date            ✓  (soft green)
///     Update to tabby 1.4.0          ⬇  (accent)
///     Downloading tabby 1.4.0…       ◔  (progress ring)
///     Installing tabby 1.4.0…        ◌
///     Couldn't check for updates     !  (soft red)
final class UpdateRow: PressableMenuRow {
    private let label = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private let updater: Updater

    init(updater: Updater) {
        self.updater = updater
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: MenuMetrics.rowHeight))
        autoresizingMask = .width
        label.font = .menuFont(ofSize: 0)
        label.lineBreakMode = .byTruncatingTail
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        [label, spinner].forEach(addSubview)
        label.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Clicking does the next sensible thing; while busy it does nothing.
    private var isActionable: Bool {
        switch updater.state {
        case .checking, .downloading, .installing: false
        default: true
        }
    }

    func update() {
        let title: String
        switch updater.state {
        case .idle: title = "Check for Updates…"
        case .checking: title = "Checking for Updates…"
        case .upToDate: title = "tabby is up to date"
        case .available(let r): title = "Update to tabby \(r.version)"
        case .downloading(let r, _): title = "Downloading tabby \(r.version)…"
        case .installing(let r): title = "Installing tabby \(r.version)…"
        case .failed(let message): title = message
        }
        label.stringValue = title
        setAccessibilityLabel(title)
        switch updater.state {
        case .checking, .installing: spinner.startAnimation(nil)
        default: spinner.stopAnimation(nil)
        }
        // An open menu doesn't run the usual display pass: lay out and draw now, or the row would
        // keep showing its old state until the pointer moves.
        needsLayout = true
        needsDisplay = true
        window?.displayIfNeeded()
    }

    override func layout() {
        super.layout()
        let h = label.intrinsicContentSize.height
        label.frame = NSRect(x: MenuMetrics.titleX - 2, y: (bounds.height - h) / 2,
                             width: bounds.width - MenuMetrics.titleX - 40, height: h)
        spinner.frame = NSRect(x: bounds.width - MenuMetrics.right - 15, y: (bounds.height - 16) / 2, width: 16, height: 16)
    }

    // MARK: Drawing

    private static func badge(_ name: String, mark: NSColor, circle: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold).applying(.init(paletteColors: [mark, circle])))
    }
    private static let upToDate = badge("checkmark.circle.fill", mark: StatusColor.mark, circle: StatusColor.good)
    private static let failed = badge("exclamationmark.circle.fill", mark: StatusColor.mark, circle: StatusColor.bad)
    private static let available = badge("arrow.down.circle.fill", mark: .white, circle: .controlAccentColor)
    private static let selected = (
        upToDate: badge("checkmark.circle.fill", mark: .selectedContentBackgroundColor, circle: .selectedMenuItemTextColor),
        failed: badge("exclamationmark.circle.fill", mark: .selectedContentBackgroundColor, circle: .selectedMenuItemTextColor),
        available: badge("arrow.down.circle.fill", mark: .selectedContentBackgroundColor, circle: .selectedMenuItemTextColor))

    override func draw(_ dirtyRect: NSRect) {
        let on = isActionable && (enclosingMenuItem?.isHighlighted ?? false)
        if on {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: MenuMetrics.highlightInset, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        label.textColor = on ? .selectedMenuItemTextColor : (isActionable ? .labelColor : .secondaryLabelColor)

        let image: NSImage?
        switch updater.state {
        case .upToDate: image = on ? Self.selected.upToDate : Self.upToDate
        case .failed: image = on ? Self.selected.failed : Self.failed
        case .available: image = on ? Self.selected.available : Self.available
        case .downloading(_, let fraction):
            drawRing(fraction)
            return
        default: image = nil
        }
        guard let image else { return }
        let size = image.size
        image.draw(in: NSRect(x: bounds.width - MenuMetrics.right - size.width, y: (bounds.height - size.height) / 2,
                              width: size.width, height: size.height))
    }

    /// A thin progress ring in the accent colour, the size of the other badges.
    private func drawRing(_ fraction: Double) {
        let d: CGFloat = 13, line: CGFloat = 2
        let rect = NSRect(x: bounds.width - MenuMetrics.right - d, y: (bounds.height - d) / 2, width: d, height: d)
            .insetBy(dx: line / 2, dy: line / 2)
        let track = NSBezierPath(ovalIn: rect)
        track.lineWidth = line
        NSColor.labelColor.withAlphaComponent(0.15).setStroke()
        track.stroke()
        guard fraction > 0 else { return }
        let arc = NSBezierPath()
        let centre = NSPoint(x: rect.midX, y: rect.midY)
        arc.appendArc(withCenter: centre, radius: rect.width / 2, startAngle: 90,
                      endAngle: 90 - 360 * CGFloat(min(fraction, 1)), clockwise: true)
        arc.lineWidth = line
        arc.lineCapStyle = .round
        NSColor.controlAccentColor.setStroke()
        arc.stroke()
    }

    // MARK: Clicking

    override func mouseUp(with event: NSEvent) { perform() }
    override func press() { perform() }

    override func accessibilityPerformPress() -> Bool {
        perform()
        return true
    }

    private func perform() {
        switch updater.state {
        case .available: updater.install()
        case .idle, .upToDate, .failed: updater.check()
        default: break
        }
    }
}

/// A prefilled GitHub issue: a short template plus the details that help most, and nothing
/// personal (no profile names, tabs or URLs). The person sees it all before submitting.
enum BugReport {
    static func url(extensionOn: Bool, safariControl: Bool?, profileCount: Int) -> URL {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let safari = NSWorkspace.shared.urlForApplication(withBundleIdentifier: SafariBridge.bundleID)
            .flatMap(Bundle.init(url:))?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let control = safariControl.map { $0 ? "allowed" : "off" } ?? "unknown"
        let shortcuts = Settings.profileShortcuts ? "on (\(profileCount) profiles)" : "off"
        let thumbnails = !Settings.thumbnails ? "off" : Settings.hideThumbnailText ? "on, text hidden" : "on"
        let body = """
        ### What happened?


        ### What did you expect?


        ### Steps to reproduce
        1.

        ### Details
        - tabby \(AppInfo.version) (\(AppInfo.isDev ? AppInfo.devLabel : AppInfo.commit))
        - macOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion) on \(model)
        - Safari \(safari)
        - Safari extension: \(extensionOn ? "on" : "off") · Safari control: \(control) · Profile shortcuts: \(shortcuts)
        - Recent tabs: \(Settings.historySize) · Switcher size: \(Int((Settings.overlayScale * 100).rounded()))% · Animated: \(Settings.animateSwitcher ? "yes" : "no") · Glass: \(Glass.isFallback ? "fallback" : "native") · Copy link: \(Settings.copyLinkShortcut ? "on" : "off") · Clean links: \(Settings.cleanCopiedLinks ? "on" : "off")
        - Picture in Picture: \(Settings.autoPictureInPicture ? "on" : "off") · Thumbnails: \(thumbnails)
        """
        var components = URLComponents(url: AppInfo.repoURL.appending(path: "issues/new"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "labels", value: "bug"), URLQueryItem(name: "body", value: body)]
        // A literal + would arrive as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return components.url!
    }

    /// The Mac's model identifier, such as Mac16,1.
    private static var model: String {
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: size)
        sysctlbyname("hw.model", &bytes, &size, nil, 0)
        return String(decoding: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
