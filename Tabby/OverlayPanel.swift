import AppKit
import CoreVideo
import IOSurface
import SwiftUI

/// The switcher overlay: a borderless, non-activating panel hosting the SwiftUI switcher
/// (`SwitcherView`). Built once and reused. With the Animate Switcher setting it scales and fades
/// in and out (`scale(appearing:)`); otherwise it appears and goes instantly.
///
/// The panel itself stays AppKit: SwiftUI can't make a window that never activates or takes focus
/// from Safari, and tabby isn't the active app, so pointer tracking needs an always-active
/// tracking area (`PointerView`).
final class OverlayPanel: NSPanel {
    /// Every size in the switcher, for one value of the user's size setting.
    struct Metrics: Equatable {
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
        static let shadowMargin: CGFloat = SwitcherShadow.margin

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

    private let model = SwitcherModel()
    private let host: NSHostingView<SwitcherView>
    private let pointer = PointerView()
    private(set) var isShown = false
    /// Animating away after `hide()`, with the panel still on screen.
    private(set) var isAnimating = false
    /// Whether the current showing animates (fixed until the panel has gone).
    private var animates = false
    private var generation = 0
    /// The settings preview appears and goes instantly, and lets clicks through.
    private var isPreview = false

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    private var shouldAnimate: Bool { Settings.animateSwitcher && !isPreview && !reduceMotion }

    init() {
        host = NSHostingView(rootView: SwitcherView(model: model))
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

        // The panel sizes the view, not the other way round.
        host.sizingOptions = []
        let root = NSView()
        contentView = root
        host.frame = root.bounds
        pointer.frame = root.bounds
        host.autoresizingMask = [.width, .height]
        pointer.autoresizingMask = [.width, .height]
        root.addSubview(host)
        root.addSubview(pointer)

        // Only real pointer movement selects, so a cursor resting where the overlay appears
        // doesn't override the keyboard selection.
        pointer.onMove = { [weak self] point in
            guard let self, let i = self.card(at: point), i != self.model.selected else { return }
            self.onHover?(i)
        }
        pointer.onClick = { [weak self] point in
            guard let self, let i = self.card(at: point) else { return }
            self.onClick?(i)
        }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Liquid Glass in a window without active appearance falls back to a flat frosted look
    /// (no specular rim, no refraction). The overlay never becomes key, so Safari keeps focus,
    /// but it should render like the always-active system switcher. Private AppKit hook.
    @objc(_hasActiveAppearance) func glassHasActiveAppearance() -> Bool { !Glass.simulateFallback }

    /// The card under `point` (in the pointer view, which is flipped and covers the window).
    private func card(at point: NSPoint) -> Int? {
        let m = Metrics.shadowMargin
        return model.layout.cardFrames.firstIndex { $0.offsetBy(dx: m, dy: m).contains(point) }
    }

    /// Where the pointer is: for a background app, `NSScreen.main` needn't be Safari's display.
    static var fallbackScreen: NSScreen? {
        let pointer = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(pointer) } ?? NSScreen.main
    }

    // MARK: Presenting

    func show(tabs: [TabInfo], profile: String, selected: Int, over windowFrame: NSRect, store: TabStore?) {
        let count = min(tabs.count, Metrics.maxCards)
        guard count > 0 else { return }
        let m = Metrics.current

        let screen = NSScreen.screens.first { $0.frame.intersects(windowFrame) && $0.frame.contains(NSPoint(x: windowFrame.midX, y: windowFrame.midY)) }
            ?? NSScreen.screens.max { $0.frame.intersection(windowFrame).width * $0.frame.intersection(windowFrame).height
                < $1.frame.intersection(windowFrame).width * $1.frame.intersection(windowFrame).height }
            ?? Self.fallbackScreen
        let bounds = screen?.visibleFrame ?? windowFrame
        // Fit inside the Safari window (and its screen), leaving a margin.
        let space = NSSize(width: min(windowFrame.width, bounds.width) - 48,
                           height: min(windowFrame.height, bounds.height) - 48)
        let layout = SwitcherLayout(metrics: m, count: count, grid: m.grid(count: count, in: space))
        let size = layout.size

        var origin = NSPoint(x: windowFrame.midX - size.width / 2, y: windowFrame.midY - size.height / 2)
        origin.x = min(max(origin.x, bounds.minX + 8), bounds.maxX - size.width - 8)
        origin.y = min(max(origin.y, bounds.minY + 8), bounds.maxY - size.height - 8)
        let margin = Metrics.shadowMargin

        model.layout = layout
        model.cards = (0..<count).map { i in
            SwitcherCard(tab: tabs[i], thumbnail: store?.thumbnail(profile: profile, tabID: tabs[i].id),
                         favicon: store?.favicons.image(for: tabs[i]) ?? sampleIcon(at: i, preview: store == nil))
        }
        model.lightness = lightness(of: store?.thumbnail(profile: profile, tabID: tabs[0].id))
        model.selected = max(0, min(selected, count - 1))
        if !isPreview, !isShown || isAnimating { announceSelection() }

        // Shown again while animating away: it comes back from where it is.
        let appearing = !isShown || isAnimating
        let returning = isAnimating
        generation += 1
        isAnimating = false
        if !isShown && !returning {
            animates = shouldAnimate
            // The cards come into focus as the switcher appears, as in materialize.
            model.contentBlur = animates ? Self.contentBlur : 0
        }

        setFrame(NSRect(x: origin.x - margin, y: origin.y - margin,
                        width: size.width + 2 * margin, height: size.height + 2 * margin), display: false)
        // Render before the panel appears, so its first frame is already the new switcher.
        contentView?.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        orderFrontRegardless()
        isShown = true
        ignoresMouseEvents = isPreview
        if appearing && animates { scale(appearing: true) }
    }

    /// How blurred the cards start and end, in points, as in SwiftUI's materialize.
    private static let contentBlur: CGFloat = 10
    /// The springs: in, with a little bounce; out, quicker and without.
    private static let scaleIn = (duration: 0.2, bounce: 0.1)
    private static let scaleOut = (duration: 0.14, bounce: 0.0)

    /// Scale & Fade: the switcher settles from 105% as it fades in, its glass's refraction building
    /// and its cards coming into focus; going, it grows to 103% as all of that reverses. The same
    /// directions as SwiftUI's materialize (measured: content 101.6% to 100%, blur 10 pt to 0). Core Animation springs run by the render server, and
    /// the cards' blur on the same spring in SwiftUI. Interrupted, it carries on from where it is.
    private func scale(appearing: Bool, completion: (() -> Void)? = nil) {
        guard let layer = host.layer else { completion?(); return }
        let b = layer.bounds
        func transform(_ s: CGFloat) -> CATransform3D {
            var t = CATransform3DMakeTranslation(b.midX, b.midY, 0)
            t = CATransform3DScale(t, s, s, 1)
            return CATransform3DTranslate(t, -b.midX, -b.midY, 0)
        }
        // Grown, the switcher must stay inside the panel, whose margin around it holds the shadow.
        let glass = CGSize(width: b.width - 2 * Metrics.shadowMargin, height: b.height - 2 * Metrics.shadowMargin)
        let room = 1 + 2 * (Metrics.shadowMargin - 1) / max(glass.width, glass.height, 1)
        let large = min(appearing ? 1.05 : 1.03, room)
        let running = layer.animation(forKey: "scale.opacity") != nil
        let fromOpacity = running ? layer.presentation()?.opacity ?? 1 : (appearing ? 0 : 1)
        let fromTransform = running ? layer.presentation()?.transform ?? CATransform3DIdentity
            : (appearing ? transform(large) : CATransform3DIdentity)
        let (duration, bounce) = appearing ? Self.scaleIn : Self.scaleOut
        let spring = CASpringAnimation(perceptualDuration: duration, bounce: bounce)
        func animation(_ keyPath: String, from: Any, to: Any) -> CAAnimation {
            let a = spring.copy() as! CASpringAnimation
            a.keyPath = keyPath
            a.fromValue = from
            a.toValue = to
            a.duration = a.settlingDuration
            a.fillMode = .forwards
            a.isRemovedOnCompletion = false
            return a
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock(completion)
        layer.add(animation("opacity", from: fromOpacity, to: appearing ? 1 : 0), forKey: "scale.opacity")
        layer.add(animation("transform", from: NSValue(caTransform3D: fromTransform),
                            to: NSValue(caTransform3D: appearing ? CATransform3DIdentity : transform(large))),
                  forKey: "scale.transform")
        // The glass's refraction builds from none, as the material forms.
        for backdrop in Self.backdrops(in: layer) {
            // Private: only a CAFilter is known to answer these keys (anything else would raise).
            guard let filter = backdrop.filters?.first as? NSObject,
                  NSStringFromClass(type(of: filter)) == "CAFilter", filter.responds(to: NSSelectorFromString("name")),
                  let name = filter.value(forKey: "name") as? String else { continue }
            for key in Self.refractionKeys {
                guard let own = (filter.value(forKey: key) as? NSNumber)?.doubleValue else { continue }
                let keyPath = "filters.\(name).\(key)"
                let from = running ? (backdrop.presentation()?.value(forKeyPath: keyPath) as? NSNumber)?.doubleValue ?? own
                    : (appearing ? 0 : own)
                backdrop.add(animation(keyPath, from: from, to: appearing ? own : 0), forKey: "scale." + key)
            }
        }
        CATransaction.commit()
        // Hand it to the render server now, without waiting for the rest of this run loop turn.
        CATransaction.flush()
        withAnimation(.spring(duration: duration, bounce: bounce)) {
            model.contentBlur = appearing ? 0 : Self.contentBlur
        }
    }

    private static let refractionKeys = ["inputOuterRefractionAmount", "inputOuterRefractionHeight",
                                         "inputInnerRefractionAmount", "inputInnerRefractionHeight"]

    /// The glass's backdrop layers, whose filter draws its refraction.
    private static func backdrops(in layer: CALayer) -> [CALayer] {
        var found: [CALayer] = []
        func walk(_ layer: CALayer) {
            if String(describing: type(of: layer)) == "CABackdropLayer" { found.append(layer) }
            layer.sublayers?.forEach(walk)
        }
        walk(layer)
        return found
    }

    private let examples = [("Start Page", "safari"), ("Maps", "map"), ("News", "newspaper"),
                            ("Photos", "photo"), ("Music", "music.note")]

    private func sampleIcon(at index: Int, preview: Bool) -> NSImage? {
        guard preview else { return nil }
        return NSImage(systemSymbolName: examples[index % examples.count].1, accessibilityDescription: nil)
    }

    func showPreview(over frame: NSRect) {
        isPreview = true
        level = .floating
        let tabs = (0..<Settings.historySize).map { i in
            TabInfo(id: i, title: examples[i % examples.count].0, url: "", index: i)
        }
        show(tabs: tabs, profile: "", selected: 1, over: frame, store: nil)
    }

    func refresh(tabs: [TabInfo], profile: String, store: TabStore) {
        guard isShown else { return }
        for i in 0..<min(model.cards.count, tabs.count) {
            let card = SwitcherCard(tab: tabs[i], thumbnail: store.thumbnail(profile: profile, tabID: tabs[i].id),
                                    favicon: store.favicons.image(for: tabs[i]))
            if card != model.cards[i] { model.cards[i] = card }
        }
    }

    /// The current tab's thumbnail is the page behind the overlay: 0 dark, 1 light.
    private func lightness(of page: Thumbnail?) -> CGFloat {
        page?.lightness ?? (effectiveAppearance.isDark ? 0 : 1)
    }

    /// The card in the row above `index` (or below it) nearest it across; nil with one row.
    /// Rows wrap around, top to bottom.
    func cardAbove(_ index: Int, below: Bool) -> Int? {
        let layout = model.layout
        let rows = layout.rowRanges
        guard rows.count > 1, let row = rows.firstIndex(where: { $0.contains(index) }) else { return nil }
        let frames = layout.cardFrames
        let target = rows[(row + (below ? 1 : -1) + rows.count) % rows.count]
        let x = frames[index].midX
        return target.min { abs(frames[$0].midX - x) < abs(frames[$1].midX - x) }
    }

    /// Moves the highlight to `index` instantly; no slide.
    func select(_ index: Int) {
        guard !model.cards.isEmpty else { return }
        let index = max(0, min(index, model.cards.count - 1))
        if index != model.selected {
            model.selected = index
            announceSelection()
        }
    }

    /// VoiceOver reads the selected tab, and where it is in the list, as the selection moves.
    func announceSelection(after prefix: String? = nil) {
        guard model.cards.indices.contains(model.selected) else { return }
        let card = "\(model.cards[model.selected].spoken), \(model.selected + 1) of \(model.cards.count)"
        announce(prefix.map { "\($0), \(card)" } ?? card)
    }

    /// Speaks `text` with VoiceOver, interrupting what it was saying; nothing without VoiceOver.
    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        guard animates else { finishHiding(); return }
        isAnimating = true
        // Clicks go to Safari while the switcher dissolves.
        ignoresMouseEvents = true
        generation += 1
        let current = generation
        scale(appearing: false) { [weak self] in
            guard let self, self.generation == current else { return }
            self.finishHiding()
        }
    }

    private func finishHiding() {
        isAnimating = false
        orderOut(nil)
        if let layer = host.layer {
            for animated in [layer] + Self.backdrops(in: layer) {
                for key in animated.animationKeys() ?? [] where key.hasPrefix("scale.") { animated.removeAnimation(forKey: key) }
            }
        }
        model.contentBlur = 0
        // Don't keep thumbnails alive after the store has dropped them.
        model.cards = []
    }
}

// MARK: - Model

/// Where everything goes, worked out once per show from the metrics and the grid.
struct SwitcherLayout: Equatable {
    var metrics = OverlayPanel.Metrics.current
    var rows = 0, columns = 0, count = 0
    var cardWidth: CGFloat = 0

    init() {}

    init(metrics: OverlayPanel.Metrics, count: Int, grid: (rows: Int, columns: Int, cardWidth: CGFloat)) {
        self.metrics = metrics
        self.count = count
        (rows, columns, cardWidth) = grid
    }

    var thumbHeight: CGFloat { metrics.thumbHeight(cardWidth: cardWidth) }
    var cardHeight: CGFloat { metrics.cardHeight(cardWidth: cardWidth) }
    var size: CGSize {
        CGSize(width: 2 * metrics.outerPadding + CGFloat(columns) * cardWidth,
               height: 2 * metrics.outerPadding + CGFloat(rows) * cardHeight)
    }

    /// The cards' indices, row by row.
    var rowRanges: [Range<Int>] {
        guard columns > 0 else { return [] }
        return stride(from: 0, to: count, by: columns).map { $0..<min($0 + columns, count) }
    }

    /// Each card's frame in the glass panel (top-left origin). A short last row is centred.
    var cardFrames: [CGRect] {
        (0..<count).map { i in
            let row = i / columns, column = i % columns
            let inRow = min(columns, count - row * columns)
            let rowInset = CGFloat(columns - inRow) * cardWidth / 2
            return CGRect(x: metrics.outerPadding + rowInset + CGFloat(column) * cardWidth,
                          y: metrics.outerPadding + CGFloat(row) * cardHeight, width: cardWidth, height: cardHeight)
        }
    }
}

struct SwitcherCard: Equatable {
    var title: String
    var thumbnail: Thumbnail?
    var favicon: NSImage?
    var audible = false
    var muted = false

    init(tab: TabInfo, thumbnail: Thumbnail?, favicon: NSImage?) {
        let label = tab.title.isEmpty ? (URL(string: tab.url)?.host() ?? tab.url) : tab.title
        title = label.isEmpty || label == "about:blank" ? "New Tab" : label
        self.thumbnail = thumbnail
        self.favicon = favicon
        audible = tab.audible ?? false
        muted = tab.muted ?? false
    }

    /// What VoiceOver reads for the card.
    var spoken: String { title + (muted ? ", muted" : audible ? ", playing audio" : "") }

    static func == (a: Self, b: Self) -> Bool {
        a.title == b.title && a.thumbnail === b.thumbnail && a.favicon === b.favicon && a.audible == b.audible
            && a.muted == b.muted
    }
}

@Observable final class SwitcherModel {
    var layout = SwitcherLayout()
    var cards: [SwitcherCard] = []
    var selected = 0
    /// The page behind the switcher: 0 dark, 1 light.
    var lightness: CGFloat = 0
    /// Softens the cards while Scale & Fade brings them in or takes them away.
    var contentBlur: CGFloat = 0
}

// MARK: - Views

struct SwitcherView: View {
    let model: SwitcherModel

    var body: some View {
        let layout = model.layout
        let m = layout.metrics
        let t = model.lightness
        let shape = RoundedRectangle(cornerRadius: m.outerRadius, style: .continuous)
        cards
            // One blur over all the cards, not one per piece of each card.
            .compositingGroup()
            .blur(radius: model.contentBlur)
            .background {
                SwitcherGlass(radius: m.outerRadius, tint: Glass.mix(0.5, 0.16, t)).clipShape(shape)
            }
            .padding(OverlayPanel.Metrics.shadowMargin)
            .background { SwitcherShadow(radius: m.outerRadius) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var cards: some View {
        let layout = model.layout
        let m = layout.metrics
        let t = model.lightness
        return VStack(spacing: 0) {
            ForEach(layout.rowRanges, id: \.lowerBound) { row in
                HStack(spacing: 0) {
                    ForEach(row, id: \.self) { i in
                        if i < model.cards.count {
                            CardView(card: model.cards[i], layout: layout, isSelected: i == model.selected,
                                     highlight: Glass.mix(0.28, 0.63, t))
                        }
                    }
                }
            }
        }
        .padding(m.outerPadding)
        .frame(width: layout.size.width, height: layout.size.height)
    }
}

/// One tab: page thumbnail on top, favicon and title below.
struct CardView: View, Equatable {
    let card: SwitcherCard
    let layout: SwitcherLayout
    let isSelected: Bool
    /// The highlight's white, over the panel's glass.
    let highlight: CGFloat

    var body: some View {
        let m = layout.metrics
        VStack(alignment: .leading, spacing: m.titleGap) {
            thumbnail
                .frame(height: layout.thumbHeight)
                .background {
                    // The highlight is just a white tint over the panel's frosted glass: no rim,
                    // no refraction. It wraps the thumbnail only.
                    if isSelected {
                        RoundedRectangle(cornerRadius: m.highlightRadius, style: .continuous)
                            .fill(Color.white.opacity(highlight))
                            .padding(-m.highlightInset)
                    }
                }
            HStack(spacing: m.iconTitleGap) {
                icon(card.favicon, symbolStyle: .primary)
                    .frame(width: m.iconSize, height: m.iconSize)
                // Regular weight: the AppKit switcher meant to use semibold but only ever applied
                // it at sizes other than 100%, and regular is the look people know.
                Text(card.title)
                    .font(.system(size: m.fontSize))
                    .foregroundStyle(Color(nsColor: .labelColor))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(0.3), radius: 1.5, y: 0.5)
                    .padding(.horizontal, 2)   // as an AppKit label insets its text
                    .frame(maxWidth: .infinity, alignment: .leading)
                // Playing sound, or muted: a speaker at the end of the title, as in Safari's tab bar.
                if card.muted || card.audible {
                    Image(systemName: card.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: m.iconSize * 0.85))
                        .foregroundStyle(Color(nsColor: .secondaryLabelColor))
                        .accessibilityLabel(card.muted ? "Muted" : "Playing audio")
                }
            }
            .padding(.leading, 2)
            .frame(height: m.titleHeight)
        }
        .padding([.horizontal, .top], m.cardPadding)
        .padding(.bottom, m.bottomPadding)
        .frame(width: layout.cardWidth, height: layout.cardHeight)
    }

    private var thumbnail: some View {
        let m = layout.metrics
        let shape = RoundedRectangle(cornerRadius: m.thumbRadius, style: .continuous)
        return ZStack {
            if let thumbnail = card.thumbnail {
                ThumbnailView(thumbnail: thumbnail)
            } else {
                Color(nsColor: .labelColor).opacity(0.08)
                icon(card.favicon, symbolStyle: .secondary)
                    .frame(width: m.placeholderSize, height: m.placeholderSize)
            }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5) }
    }

    private static let globe = NSImage(systemSymbolName: "globe", accessibilityDescription: nil) ?? NSImage()

    /// The favicon, or a globe in the secondary label colour. `symbolStyle` colours a favicon
    /// that is a symbol (the size preview's examples); real favicons keep their colours.
    @ViewBuilder private func icon(_ favicon: NSImage?, symbolStyle: HierarchicalShapeStyle) -> some View {
        if let favicon {
            Image(nsImage: favicon).resizable().aspectRatio(contentMode: .fit)
                .foregroundStyle(symbolStyle)
        } else {
            // As an NSImage, the symbol keeps its padding and draws at the same size as before.
            Image(nsImage: Self.globe).resizable().aspectRatio(contentMode: .fit)
                .foregroundStyle(.secondary)
        }
    }
}

/// A page's picture, in memory the window server draws from directly. As a `CGImage` in a SwiftUI
/// `Image`, each picture was in memory three times once the switcher had shown it (decoded, a copy
/// for drawing, a copy for the window server), and stayed so while the switcher was hidden.
nonisolated final class Thumbnail: Sendable {
    let surface: IOSurface
    /// 0 for a dark page, 1 for a light one.
    let lightness: CGFloat

    init?(_ image: CGImage) {
        let width = image.width, height = image.height
        // The page's own colours: the surface carries the picture's colour space.
        let space = image.colorSpace.flatMap { $0.model == .rgb ? $0 : nil } ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let surface = IOSurface(properties: [.width: width, .height: height, .bytesPerElement: 4,
                                                   .pixelFormat: kCVPixelFormatType_32BGRA]) else { return nil }
        surface.lock(options: [], seed: nil)
        defer { surface.unlock(options: [], seed: nil) }
        guard let ctx = CGContext(data: surface.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: surface.bytesPerRow, space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if let name = space.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, name) }
        self.surface = surface
        lightness = Glass.lightness(of: image)
    }
}

/// Shows a thumbnail, filling the view.
struct ThumbnailView: NSViewRepresentable {
    let thumbnail: Thumbnail

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        view.wantsLayer = true
        view.layer?.contentsGravity = .resizeAspectFill
        view.layer?.masksToBounds = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        view.layer?.contents = thumbnail.surface
    }
}

/// The panel's glass: the macOS app switcher's material, with a tint that adapts to the page.
struct SwitcherGlass: NSViewRepresentable {
    let radius: CGFloat
    let tint: CGFloat

    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        Glass.useSwitcherMaterial(view, subdued: true)
        return view
    }

    func updateNSView(_ view: NSGlassEffectView, context: Context) {
        view.cornerRadius = radius
        view.tintColor = NSColor.black.withAlphaComponent(tint)
    }
}

/// A soft drop shadow around the glass. It's a small stretchable image rendered once per corner
/// radius: drawing a blurred shadow on every show made the window server allocate fresh surfaces
/// each time (tens of MB). The interior is transparent, so the glass stays see-through.
struct SwitcherShadow: View {
    static let margin: CGFloat = 28
    let radius: CGFloat

    var body: some View {
        let inset = Self.margin + radius
        if let image = Self.image(radius: radius) {
            Image(nsImage: image)
                .resizable(capInsets: EdgeInsets(top: inset, leading: inset, bottom: inset, trailing: inset))
        }
    }

    private static var cached: (radius: CGFloat, image: NSImage)?

    /// Corners hold the whole blur; the 2pt centre row/column stretches.
    private static func image(radius: CGFloat) -> NSImage? {
        if let cached, cached.radius == radius { return cached.image }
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
        guard let cg = ctx.makeImage() else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: side, height: side))
        cached = (radius, image)
        return image
    }
}

// MARK: - Glass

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
    nonisolated static func lightness(of image: CGImage) -> CGFloat {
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

extension NSAppearance {
    nonisolated var isDark: Bool { bestMatch(from: [.darkAqua, .aqua]) == .darkAqua }
}

/// Reports pointer movement and clicks over the switcher, even though tabby isn't active. It sits
/// on top of the SwiftUI content and covers the whole panel (top-left origin).
final class PointerView: NSView {
    var onMove: ((NSPoint) -> Void)?
    var onClick: ((NSPoint) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    private func point(_ event: NSEvent) -> NSPoint { convert(event.locationInWindow, from: nil) }

    override func mouseMoved(with event: NSEvent) { onMove?(point(event)) }
    override func mouseDown(with event: NSEvent) { onClick?(point(event)) }
    // Control is held while the overlay is up, so a click may arrive as a secondary click.
    override func rightMouseDown(with event: NSEvent) { onClick?(point(event)) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

