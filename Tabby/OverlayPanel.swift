import AppKit

/// The switcher overlay: a borderless, non-activating panel with a Liquid Glass background and
/// a frosted-tint highlight around the selected thumbnail. Built once and reused.
final class OverlayPanel: NSPanel {
    /// Every size in the switcher, for one value of the user's size setting.
    struct Metrics {
        /// What 100% looks like; the size setting multiplies it.
        static let baseScale: CGFloat = 1.21
        /// The most cards the switcher can show (the history setting's upper bound).
        static let maxCards = Settings.historyRange.upperBound
        static var current: Metrics { Metrics(user: CGFloat(Settings.overlayScale)) }

        /// The size setting (1 = 100%).
        let user: CGFloat
        var scale: CGFloat { Self.baseScale * user }

        // Spacing follows Arc's switcher: cards sit edge to edge, each with generous padding
        // around its thumbnail and a roomy title row; the panel keeps a wide margin.
        var outerPadding: CGFloat { 13.5 * scale }
        var cardPadding: CGFloat { 10.5 * scale }
        var maxCardWidth: CGFloat { 158 * scale }
        /// Cards shrink below their full size to fit the Safari window, down to this.
        var minCardWidth: CGFloat { 2 * cardPadding + 48 * user }
        let thumbAspect: CGFloat = 1.5
        var titleGap: CGFloat { 10 * scale }
        var titleHeight: CGFloat { 16 * scale }
        var bottomPadding: CGFloat { 9 * scale }
        var outerRadius: CGFloat { 22 * scale }
        /// The highlight is a tinted rounded rect hugging the selected thumbnail.
        var highlightRadius: CGFloat { 16 * user }
        var highlightInset: CGFloat { 7 * user }
        /// Concentric with the highlight.
        var thumbRadius: CGFloat { highlightRadius - highlightInset }
        // At 100%, title and favicon match Arc's on-screen sizes (13pt).
        var fontSize: CGFloat { 13 * user }
        var iconSize: CGFloat { 13 * user }
        var placeholderSize: CGFloat { 24 * scale }
        var iconTitleGap: CGFloat { 6.5 * user }
        /// A card's height besides its thumbnail.
        var cardChrome: CGFloat { cardPadding + titleGap + titleHeight + bottomPadding }
        /// The largest thumbnail a card shows, in points.
        var maxThumbSize: CGSize {
            let w = maxCardWidth - 2 * cardPadding
            return CGSize(width: w, height: (w / thumbAspect).rounded())
        }
        /// Room around the glass for the drop shadow.
        static let shadowMargin: CGFloat = ShadowView.shadowMargin

        func thumbHeight(cardWidth: CGFloat) -> CGFloat { ((cardWidth - 2 * cardPadding) / thumbAspect).rounded() }
        func cardHeight(cardWidth: CGFloat) -> CGFloat { cardChrome + thumbHeight(cardWidth: cardWidth) }

        /// Rows, columns and card width for `count` cards inside `space`: one row (like Arc) while
        /// cards stay at least 80% of full size, otherwise as few rows as keep them that big, or
        /// failing that the arrangement with the biggest cards.
        func grid(count: Int, in space: NSSize) -> (rows: Int, columns: Int, cardWidth: CGFloat) {
            var best = (rows: 1, columns: count, cardWidth: CGFloat(0))
            for rows in 1...max(count, 1) {
                let columns = Int((Double(count) / Double(rows)).rounded(.up))
                guard (rows - 1) * columns < count else { continue }   // no empty rows
                let byWidth = (space.width - 2 * outerPadding) / CGFloat(columns)
                let byHeight = ((space.height - 2 * outerPadding) / CGFloat(rows) - cardChrome) * thumbAspect + 2 * cardPadding
                let width = min(maxCardWidth, byWidth, byHeight).rounded(.down)
                if width >= 0.8 * maxCardWidth { best = (rows, columns, width); break }
                if width > best.cardWidth + 0.5 { best = (rows, columns, width) }
            }
            best.cardWidth = max(best.cardWidth, minCardWidth)
            return best
        }
    }

    var onClick: ((Int) -> Void)?
    /// The pointer moved onto card `index`.
    var onHover: ((Int) -> Void)?

    private let shadow = ShadowView()
    private let content = FlippedView()
    private let background = NSGlassEffectView()
    private let host = CardHost()
    private let highlight = NSView()
    private var cards: [TabCardView] = []
    private(set) var isShown = false
    private var count = 0
    private var selected = 0
    private var metrics = Metrics.current

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        becomesKeyOnlyIfNeeded = true
        acceptsMouseMovedEvents = true

        // The drop shadow sits behind everything; inside `content`, the background glass, the
        // highlight and the cards are siblings, back to front.
        let root = FlippedView()
        contentView = root
        root.addSubview(shadow)
        root.addSubview(content)

        // The panel is the macOS app switcher's frosted glass; its tint adapts to the page behind
        // (see `adaptGlass`).
        Glass.useSwitcherMaterial(background, subdued: true)
        content.addSubview(background)

        // The highlight is just a white tint over the panel's frosted glass: no rim, no
        // refraction. It wraps the thumbnail only.
        highlight.wantsLayer = true
        highlight.layer?.cornerCurve = .continuous
        content.addSubview(highlight)
        content.addSubview(host)

        for i in 0..<Metrics.maxCards {
            let card = TabCardView()
            card.onClick = { [weak self] in self?.onClick?(i) }
            cards.append(card)
            host.addSubview(card)
        }
        // Only real pointer movement selects, so a cursor resting where the overlay appears
        // doesn't override the keyboard selection.
        host.onMove = { [weak self] point in
            guard let self, let i = self.cards.prefix(self.count).firstIndex(where: { $0.frame.contains(point) }),
                  i != self.selected else { return }
            self.onHover?(i)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Liquid Glass in a window without active appearance falls back to a flat frosted look
    /// (no specular rim, no refraction). The overlay never becomes key, so Safari keeps focus,
    /// but it should render like the always-active system switcher. Private AppKit hook.
    @objc(_hasActiveAppearance) func glassHasActiveAppearance() -> Bool { !Glass.simulateFallback }

    // MARK: Presenting

    func show(tabs: [TabInfo], profile: String, selected: Int, over windowFrame: NSRect, store: TabStore?) {
        count = min(tabs.count, Metrics.maxCards)
        guard count > 0 else { return }
        let m = Metrics.current
        metrics = m

        let screen = NSScreen.screens.first { $0.frame.intersects(windowFrame) && $0.frame.contains(NSPoint(x: windowFrame.midX, y: windowFrame.midY)) }
            ?? NSScreen.main
        let bounds = screen?.visibleFrame ?? windowFrame
        // Fit inside the Safari window (and its screen), leaving a margin.
        let space = NSSize(width: min(windowFrame.width, bounds.width) - 48,
                           height: min(windowFrame.height, bounds.height) - 48)
        let grid = m.grid(count: count, in: space)
        let cardWidth = grid.cardWidth
        let thumbHeight = m.thumbHeight(cardWidth: cardWidth)
        let cardHeight = m.cardHeight(cardWidth: cardWidth)
        let size = NSSize(width: 2 * m.outerPadding + CGFloat(grid.columns) * cardWidth,
                          height: 2 * m.outerPadding + CGFloat(grid.rows) * cardHeight)

        var origin = NSPoint(x: windowFrame.midX - size.width / 2, y: windowFrame.midY - size.height / 2)
        origin.x = min(max(origin.x, bounds.minX + 8), bounds.maxX - size.width - 8)
        origin.y = min(max(origin.y, bounds.minY + 8), bounds.maxY - size.height - 8)
        let margin = Metrics.shadowMargin

        for (i, card) in cards.enumerated() {
            guard i < count else { card.isHidden = true; continue }
            card.isHidden = false
            let row = i / grid.columns, column = i % grid.columns
            // A short last row is centred.
            let inRow = min(grid.columns, count - row * grid.columns)
            let rowInset = CGFloat(grid.columns - inRow) * cardWidth / 2
            card.frame = NSRect(x: m.outerPadding + rowInset + CGFloat(column) * cardWidth,
                                y: m.outerPadding + CGFloat(row) * cardHeight, width: cardWidth, height: cardHeight)
            card.layout(metrics: m, thumbHeight: thumbHeight)
            card.configure(tab: tabs[i], thumbnail: store?.thumbnail(profile: profile, tabID: tabs[i].id),
                           favicon: store?.favicons.image(for: tabs[i]) ?? sampleIcon(at: i, preview: store == nil))
        }

        setFrame(NSRect(x: origin.x - margin, y: origin.y - margin,
                        width: size.width + 2 * margin, height: size.height + 2 * margin), display: false)
        shadow.radius = m.outerRadius
        shadow.frame = NSRect(x: 0, y: 0, width: size.width + 2 * margin, height: size.height + 2 * margin)
        content.frame = NSRect(x: margin, y: margin, width: size.width, height: size.height)
        background.cornerRadius = m.outerRadius
        background.frame = NSRect(origin: .zero, size: size)
        host.frame = NSRect(origin: .zero, size: size)
        highlight.layer?.cornerRadius = m.highlightRadius
        adaptGlass(to: store?.thumbnail(profile: profile, tabID: tabs[0].id))
        select(selected)
        orderFrontRegardless()
        isShown = true
    }

    private let examples = [("Start Page", "safari"), ("Maps", "map"), ("News", "newspaper"),
                            ("Photos", "photo"), ("Music", "music.note")]

    private func sampleIcon(at index: Int, preview: Bool) -> NSImage? {
        guard preview else { return nil }
        return NSImage(systemSymbolName: examples[index % examples.count].1, accessibilityDescription: nil)
    }

    func showPreview(over frame: NSRect) {
        ignoresMouseEvents = true
        level = .floating
        let tabs = (0..<Settings.historySize).map { i in
            TabInfo(id: i, title: examples[i % examples.count].0, url: "", index: i)
        }
        show(tabs: tabs, profile: "", selected: 1, over: frame, store: nil)
    }

    func refresh(tabs: [TabInfo], profile: String, store: TabStore) {
        guard isShown else { return }
        for i in 0..<min(count, tabs.count) {
            cards[i].configure(tab: tabs[i], thumbnail: store.thumbnail(profile: profile, tabID: tabs[i].id),
                               favicon: store.favicons.image(for: tabs[i]))
        }
    }

    /// Matches the app switcher, which dims more over dark content and lightens its selection
    /// more over light content. The current tab's thumbnail is the page behind the overlay.
    private func adaptGlass(to page: CGImage?) {
        let t = page.map(Glass.lightness) ?? (effectiveAppearance.isDark ? 0 : 1)
        background.tintColor = NSColor.black.withAlphaComponent(Glass.mix(0.5, 0.16, t))
        // Lightens the panel to the switcher's selection brightness (117 dark, 225 light).
        highlight.layer?.backgroundColor = NSColor.white.withAlphaComponent(Glass.mix(0.28, 0.63, t)).cgColor
    }

    /// Moves the highlight to `index` instantly; no slide.
    func select(_ index: Int) {
        guard count > 0 else { return }
        selected = max(0, min(index, count - 1))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let card = cards[selected]
        highlight.frame = content.convert(card.thumbFrame, from: card)
            .insetBy(dx: -metrics.highlightInset, dy: -metrics.highlightInset)
        CATransaction.commit()
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        orderOut(nil)
        // Don't keep thumbnails alive after the store has dropped them.
        cards.forEach { $0.clear() }
    }
}

/// The app switcher's glass. Calibrated against screenshots of the real switcher (macOS 27.3):
/// over dark content its panel/highlight measure 46/117, over light content 169/225 (sRGB grey).
enum Glass {
    /// The switcher's material: lightly frosted, with refraction and a specular rim (in an
    /// active-appearance window). AppKit only exposes it through a private variant; if that goes
    /// away, clear glass with the same tints is a close fallback.
    /// `subdued` blurs the backdrop a little more (used for the panel, as the switcher's does).
    static func useSwitcherMaterial(_ view: NSGlassEffectView, subdued: Bool = false) {
        if !simulateFallback, view.responds(to: NSSelectorFromString("set_variant:")) {
            view.setValue(9, forKey: "_variant")
            if subdued, view.responds(to: NSSelectorFromString("set_subduedState:")) {
                view.setValue(1, forKey: "_subduedState")
            }
        } else {
            view.style = .clear
        }
    }

    /// Private AppKit details the switcher's look depends on that this macOS doesn't have. Any
    /// missing one means a fallback look, which the menu bar icon and menu point out.
    static let missingPrivateAPIs: [String] = {
        var missing: [String] = []
        let checks: [(NSObject.Type, String)] = [
            (NSGlassEffectView.self, "set_variant:"),
            (NSGlassEffectView.self, "set_subduedState:"),
            (NSWindow.self, "_hasActiveAppearance"),
        ]
        for (cls, selector) in checks where !cls.instancesRespond(to: NSSelectorFromString(selector)) {
            missing.append("\(cls).\(selector)")
        }
        if !missing.isEmpty { log.error("glass fallback, missing: \(missing, privacy: .public)") }
        return missing
    }()

    /// Set `simulateGlassFallback` in tabby's defaults to preview the fallback.
    static let simulateFallback = UserDefaults.standard.bool(forKey: "simulateGlassFallback")
    static let isFallback = simulateFallback || !missingPrivateAPIs.isEmpty

    static func mix(_ dark: CGFloat, _ light: CGFloat, _ t: CGFloat) -> CGFloat { dark + (light - dark) * t }

    /// 0 for dark pages, 1 for light ones, from the middle of the page (where the overlay sits).
    static func lightness(of image: CGImage) -> CGFloat {
        let w = 16, h = 10
        var px = [UInt8](repeating: 0, count: w * h)
        guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return 0.5 }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var sum = 0
        for y in 2..<8 { for x in 0..<w { sum += Int(px[y * w + x]) } }
        let mean = CGFloat(sum) / CGFloat(6 * w) / 255
        // Calibration backdrops averaged 0.2 (dark) and 0.9 (light).
        return min(max((mean - 0.2) / 0.7, 0), 1)
    }
}

private extension NSAppearance {
    var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// Holds the cards and reports pointer movement over them, even though Tabby isn't active.
final class CardHost: FlippedView {
    var onMove: ((NSPoint) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func mouseMoved(with event: NSEvent) {
        onMove?(convert(event.locationInWindow, from: nil))
    }
}

/// A soft drop shadow around the glass. It's a small stretchable image rendered once: drawing
/// a blurred shadow on every show made the window server allocate fresh surfaces each time
/// (tens of MB). The interior is transparent, so the glass stays see-through.
final class ShadowView: NSView {
    private static let margin: CGFloat = 28

    /// The glass's corner radius; the shadow image is redrawn only when it changes.
    var radius: CGFloat = 22 {
        didSet { if radius != oldValue { needsDisplay = true } }
    }
    private var cached: (radius: CGFloat, image: CGImage)?

    /// Corners hold the whole blur; the 2pt centre row/column stretches.
    private static func image(radius: CGFloat) -> CGImage? {
        let inset = margin + radius
        let side = 2 * inset + 2
        let scale: CGFloat = 2
        let px = Int(side * scale)
        guard let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        let rect = CGRect(x: margin, y: margin, width: side - 2 * margin, height: side - 2 * margin)
        let shape = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let outside = CGMutablePath()
        outside.addRect(CGRect(x: 0, y: 0, width: side, height: side))
        outside.addPath(shape)
        ctx.addPath(outside)
        ctx.clip(using: .evenOdd)
        ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 24,
                      color: NSColor.black.withAlphaComponent(0.32).cgColor)
        ctx.addPath(shape)
        ctx.setFillColor(NSColor.black.cgColor)
        ctx.fillPath()
        return ctx.makeImage()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        if cached?.radius != radius, let image = Self.image(radius: radius) { cached = (radius, image) }
        guard let layer, let image = cached?.image else { return }
        let side = CGFloat(image.width) / 2
        let inset = Self.margin + radius
        layer.contents = image
        layer.contentsScale = 2
        layer.contentsCenter = CGRect(x: inset / side, y: inset / side,
                                      width: (side - 2 * inset) / side, height: (side - 2 * inset) / side)
    }

    static var shadowMargin: CGFloat { margin }
}

/// One tab: page thumbnail on top, favicon and title below.
final class TabCardView: NSView {
    var onClick: (() -> Void)?

    private let thumb = NSView()
    private let placeholder = NSImageView()
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        thumb.wantsLayer = true
        thumb.layer?.cornerCurve = .continuous
        thumb.layer?.masksToBounds = true
        thumb.layer?.contentsGravity = .resizeAspectFill
        thumb.layer?.minificationFilter = .trilinear
        thumb.layer?.borderWidth = 0.5
        thumb.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        addSubview(thumb)

        placeholder.imageScaling = .scaleProportionallyUpOrDown
        placeholder.contentTintColor = .secondaryLabelColor
        thumb.addSubview(placeholder)

        icon.imageScaling = .scaleProportionallyUpOrDown
        addSubview(icon)

        title.textColor = .labelColor
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 3
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        title.shadow = shadow
        title.lineBreakMode = .byTruncatingTail
        title.maximumNumberOfLines = 1
        title.cell?.truncatesLastVisibleLine = true
        addSubview(title)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    var thumbFrame: NSRect { thumb.frame }

    func layout(metrics m: OverlayPanel.Metrics, thumbHeight: CGFloat) {
        let padding = m.cardPadding, titleHeight = m.titleHeight
        if title.font?.pointSize != m.fontSize { title.font = .systemFont(ofSize: m.fontSize, weight: .semibold) }
        thumb.layer?.cornerRadius = m.thumbRadius
        let width = bounds.width - 2 * padding
        thumb.frame = NSRect(x: padding, y: padding, width: width, height: thumbHeight)
        let p = m.placeholderSize
        placeholder.frame = NSRect(x: (width - p) / 2, y: (thumbHeight - p) / 2, width: p, height: p)
        let rowY = padding + thumbHeight + m.titleGap
        let iconSize = m.iconSize
        icon.frame = NSRect(x: padding + 2, y: rowY + (titleHeight - iconSize) / 2, width: iconSize, height: iconSize)
        let titleX = icon.frame.maxX + m.iconTitleGap
        let titleSize = title.intrinsicContentSize.height
        title.frame = NSRect(x: titleX, y: rowY + (titleHeight - titleSize) / 2,
                             width: bounds.width - titleX - padding, height: titleSize)
    }

    func configure(tab: TabInfo, thumbnail: CGImage?, favicon: NSImage?) {
        let fallback = NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
        let label = tab.title.isEmpty ? (URL(string: tab.url)?.host() ?? tab.url) : tab.title
        title.stringValue = label.isEmpty || label == "about:blank" ? "New Tab" : label
        icon.image = favicon ?? fallback
        icon.contentTintColor = favicon == nil ? .secondaryLabelColor : nil

        thumb.layer?.contents = thumbnail
        thumb.layer?.backgroundColor = thumbnail == nil
            ? NSColor.labelColor.withAlphaComponent(0.08).cgColor : NSColor.clear.cgColor
        placeholder.isHidden = thumbnail != nil
        placeholder.image = favicon ?? fallback
    }

    func clear() {
        thumb.layer?.contents = nil
        icon.image = nil
        placeholder.image = nil
    }

    override func mouseDown(with event: NSEvent) { onClick?() }
    // Control is held while the overlay is up, so a click may arrive as a secondary click.
    override func rightMouseDown(with event: NSEvent) { onClick?() }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
