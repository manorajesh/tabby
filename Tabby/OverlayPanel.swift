import AppKit
import CoreVideo
import IOSurface
import SwiftUI

/// The switcher overlay: a borderless, non-activating panel hosting the SwiftUI switcher
/// (`SwitcherView`). Built once and reused. With the Animate Switcher setting it scales and fades
/// in and out (`scale(appearing:)`), and what changes while it's up moves too; otherwise it all
/// happens instantly.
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
        /// The line under the cards (`SelectionCaption`).
        var captionHeight: CGFloat { 18 * scale }
        /// The search field above the cards, and the room between them.
        var fieldHeight: CGFloat { 30 * scale }
        var fieldGap: CGFloat { 9 * scale }
        /// What's typed there.
        var fieldFont: NSFont { .systemFont(ofSize: 15 * user) }
        /// A card's height besides its thumbnail.
        var cardChrome: CGFloat { cardPadding + titleGap + titleHeight + bottomPadding }
        /// The largest thumbnail a card shows, in points.
        var maxThumbSize: CGSize {
            let w = maxCardWidth - 2 * cardPadding
            return CGSize(width: w, height: (w / thumbAspect).rounded())
        }
        /// Room around the glass for the drop shadow.
        static let shadowMargin: CGFloat = SwitcherShadow.margin
        /// The panel's room around the switcher: for the shadow, and below it for the line that comes
        /// later (above too, as the switcher is centred in the panel).
        var panelMargin: NSSize { NSSize(width: Self.shadowMargin, height: Self.shadowMargin + captionHeight) }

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
                let byHeight = ((space.height - 2 * outerPadding - captionHeight) / CGFloat(rows) - cardChrome) * thumbAspect + 2 * cardPadding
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
    /// A search (see `startTyping`): its text changed, a key other than text was pressed, or the
    /// user has turned to something else.
    var onType: ((String) -> Void)?
    var onSearchKey: ((KeyTap.Action) -> Void)?
    var onLeave: (() -> Void)?
    private var field: SearchField?
    /// How many cards there were before the search.
    private var cardsBeforeSearch = 0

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
            guard let self else { return }
            if let i = self.card(at: point) {
                self.onClick?(i)
            } else if self.field != nil,
                      !self.model.layout.contains(point, in: self.pointer.bounds.size, caption: self.model.showsCaption) {
                self.onLeave?()   // the page showing around the switcher
            }
        }
        model.onPress = { [weak self] in self?.onClick?($0) }
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Liquid Glass in a window without active appearance falls back to a flat frosted look
    /// (no specular rim, no refraction). The overlay never becomes key, so Safari keeps focus,
    /// but it should render like the always-active system switcher. Private AppKit hook.
    @objc(_hasActiveAppearance) func glassHasActiveAppearance() -> Bool { !Glass.simulateFallback }

    /// The card under `point` (in the pointer view, which is flipped and covers the window).
    private func card(at point: NSPoint) -> Int? { model.layout.card(at: point, in: pointer.bounds.size) }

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
        let (bounds, space) = Self.room(over: windowFrame)
        let layout = SwitcherLayout(metrics: m, count: count, grid: m.grid(count: count, in: space))

        // A closed tab's card leaves and the others close the gap.
        let closes = isShown && animates
        let frame = panelFrame(for: layout.size, over: windowFrame, in: bounds, growing: closes)
        if closes {
            setFrame(frame, display: false)
            contentView?.layoutSubtreeIfNeeded()
        }

        change(closes ? .spring(duration: 0.22, bounce: 0) : nil, then: closes ? fitPanel() : nil) {
            model.layout = layout
            model.cards = (0..<count).map { i in
                SwitcherCard(tab: tabs[i], thumbnail: store?.thumbnail(profile: profile, tabID: tabs[i].id),
                             favicon: store?.favicons.image(for: tabs[i]) ?? sampleIcon(at: i, preview: store == nil))
            }
            follow(page: model.cards[0].thumbnail)
            model.selected = max(0, min(selected, count - 1))
        }
        showCaptionLater()
        if !isPreview, !isShown || isAnimating { announceSelection() }
        guard !closes else { return }

        // Shown again while animating away: it comes back from where it is.
        let appearing = !isShown || isAnimating
        let returning = isAnimating
        generation += 1
        isAnimating = false
        if !isShown && !returning {
            animates = shouldAnimate
            model.animates = animates
            // The cards come into focus as the switcher appears, as in materialize.
            change { model.contentBlur = animates ? Self.contentBlur : 0 }
        }

        setFrame(frame, display: false)
        // Render before the panel appears, so its first frame is already the new switcher.
        contentView?.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        orderFrontRegardless()
        isShown = true
        ignoresMouseEvents = isPreview
        if appearing && animates { scale(appearing: true) }
    }

    /// The screen a Safari window is on, and the room for a switcher over it: inside the window (and
    /// its screen), leaving a margin.
    private static func room(over windowFrame: NSRect) -> (bounds: NSRect, space: NSSize) {
        let screen = NSScreen.screens.first { $0.frame.intersects(windowFrame) && $0.frame.contains(NSPoint(x: windowFrame.midX, y: windowFrame.midY)) }
            ?? NSScreen.screens.max { $0.frame.intersection(windowFrame).width * $0.frame.intersection(windowFrame).height
                < $1.frame.intersection(windowFrame).width * $1.frame.intersection(windowFrame).height }
            ?? Self.fallbackScreen
        let bounds = screen?.visibleFrame ?? windowFrame
        return (bounds, NSSize(width: min(windowFrame.width, bounds.width) - 48,
                               height: min(windowFrame.height, bounds.height) - 48))
    }

    /// The panel for a switcher of `size` in the middle of a Safari window. The switcher is centred
    /// in its panel; changing size, the panel is big enough for it before and after, so only the
    /// switcher itself is seen to change.
    private func panelFrame(for size: CGSize, over windowFrame: NSRect, in bounds: NSRect, growing: Bool) -> NSRect {
        var origin = NSPoint(x: windowFrame.midX - size.width / 2, y: windowFrame.midY - size.height / 2)
        origin.x = min(max(origin.x, bounds.minX + 8), bounds.maxX - size.width - 8)
        let margin = Metrics.current.panelMargin
        let caption = margin.height - margin.width
        origin.y = min(max(origin.y, bounds.minY + 8 + caption), bounds.maxY - size.height - 8)
        let frame = NSRect(origin: origin, size: size).insetBy(dx: -margin.width, dy: -margin.height)
        guard growing else { return frame }
        return frame.insetBy(dx: min(0, (frame.width - self.frame.width) / 2),
                             dy: min(0, (frame.height - self.frame.height) / 2))
    }

    // MARK: The line under the cards

    /// How long the user stays on a tab before its full title comes: longer than any quick switch.
    private static let captionDelay: TimeInterval = 0.6
    private var captionTimer: Timer?

    /// Brings the line under the cards once the selection has rested for a moment, or at once with a
    /// search (`showMatches`). Then it stays, and follows the selection.
    private func showCaptionLater() {
        captionTimer?.invalidate()
        captionTimer = nil
        guard !isPreview, !model.showsCaption else { return }
        captionTimer = .scheduledTimer(withTimeInterval: Self.captionDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShown else { return }
                self.change(self.animates ? .spring(duration: 0.35, bounce: 0) : nil) { self.model.showsCaption = true }
            }
        }
    }

    // MARK: Searching

    /// Counts the search field's moves, so only the last one brings back the real field.
    private var moves = 0

    /// Takes the keyboard for a search. The switcher stays as it is until the first `showMatches`.
    func startTyping() {
        guard isShown, field == nil else { return }
        cardsBeforeSearch = model.cards.count
        // The line under the cards comes with the search field, in one movement.
        captionTimer?.invalidate()
        captionTimer = nil
        model.isTyping = true
        let field = SearchField(level: level, behavior: collectionBehavior)
        self.field = field
        field.onType = { [weak self] in self?.onType?($0) }
        field.onKey = { [weak self] in self?.onSearchKey?($0) }
        field.onLeave = { [weak self] in self?.onLeave?() }
        field.begin()
    }

    /// Shows the search field and the `matches` of `total` tabs, as many as there's room for; returns
    /// how many that is. The switcher keeps one size while the user types, whatever matches.
    func showMatches(_ matches: [TabInfo], of total: Int, profile: String, selected: Int, over windowFrame: NSRect,
                     store: TabStore) -> Int {
        guard isShown, let field else { return 0 }
        let (bounds, space) = Self.room(over: windowFrame)
        var layout = SwitcherLayout.search(metrics: .current, total: total, before: cardsBeforeSearch, in: space)
        layout.count = min(matches.count, layout.count)
        let cards = matches.prefix(layout.count).map {
            SwitcherCard(tab: $0, thumbnail: store.thumbnail(profile: profile, tabID: $0.id), favicon: store.favicons.image(for: $0))
        }
        let resizes = layout.size != model.layout.size
        if resizes {
            setFrame(panelFrame(for: layout.size, over: windowFrame, in: bounds, growing: animates), display: false)
            contentView?.layoutSubtreeIfNeeded()
        }
        // Matches come and go at once: typing is quicker than any animation.
        let moves = resizes && animates
        if moves { carryText(on: field) }
        change(moves ? .spring(duration: 0.22, bounce: 0) : nil, then: moves ? fitPanel() : nil) {
            if model.layout != layout { model.layout = layout }
            model.showsCaption = true
            if model.cards != cards { model.cards = cards }
            model.selected = max(0, min(selected, cards.count - 1))
            model.query = field.text
            model.unseen = matches.count - cards.count
        }
        let text = layout.fieldTextFrame
        let left = frame.midX - layout.size.width / 2 + text.minX, top = frame.midY + layout.size.height / 2 - text.minY
        field.place(over: NSRect(x: left, y: top - text.height, width: text.width, height: text.height),
                    font: layout.metrics.fieldFont, ink: model.darkText ? .black : .white)
        return cards.count
    }

    /// While the search field moves, the switcher draws its text; the real field is in a panel of its
    /// own, which can't follow, and takes over once it's there.
    private func carryText(on field: SearchField) {
        moves += 1
        let move = moves
        field.isHiddenWhileMoving = true
        model.isTyping = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.24) { [weak self, weak field] in
            guard let self, let field, self.field === field, self.isShown, self.moves == move else { return }
            field.isHiddenWhileMoving = false
            self.change { self.model.isTyping = true }
        }
    }

    /// Changes the model with `animation`; without one, nothing moves, not even what has a
    /// transition of its own. `then` runs once everything has come to rest.
    private func change(_ animation: Animation? = nil, then: (() -> Void)? = nil, _ body: () -> Void) {
        var transaction = Transaction(animation: animation)
        transaction.disablesAnimations = animation == nil
        if let then { transaction.addAnimationCompletion(criteria: .removed, then) }
        withTransaction(transaction, body)
    }

    /// For when the switcher has finished changing size: makes a panel that was big enough for it
    /// before and after fit it again, or the rest would take Safari's clicks. Not if the switcher
    /// has changed again, or gone, by then.
    private func fitPanel() -> () -> Void {
        generation += 1
        let current = generation
        return { [weak self] in
            guard let self, self.isShown, self.generation == current else { return }
            let size = self.model.layout.size, margin = self.model.layout.metrics.panelMargin
            // By whole points on either side, so the switcher in its centre stays where it is.
            let dx = ((self.frame.width - size.width) / 2 - margin.width).rounded(.down)
            let dy = ((self.frame.height - size.height) / 2 - margin.height).rounded(.down)
            guard dx > 0 || dy > 0 else { return }
            self.setFrame(self.frame.insetBy(dx: max(0, dx), dy: max(0, dy)), display: false)
            self.contentView?.layoutSubtreeIfNeeded()
        }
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

    private let examples = [("Start Page", "safari", ""), ("Maps", "map", "https://maps.example.com"),
                            ("News", "newspaper", "https://news.example.com"), ("Photos", "photo", "https://photos.example.com"),
                            ("Music", "music.note", "https://music.example.com")]

    private func sampleIcon(at index: Int, preview: Bool) -> NSImage? {
        guard preview else { return nil }
        return NSImage(systemSymbolName: examples[index % examples.count].1, accessibilityDescription: nil)
    }

    func showPreview(over frame: NSRect) {
        isPreview = true
        level = .floating
        let tabs = (0..<Settings.historySize).map { i in
            TabInfo(id: i, title: examples[i % examples.count].0, url: examples[i % examples.count].2, index: i)
        }
        show(tabs: tabs, profile: "", selected: 1, over: frame, store: nil)
    }

    /// Brings the cards up to date. A picture that has just arrived fades in; `muting`, the
    /// speaker changes places with the crossed-out one.
    func refresh(tabs: [TabInfo], profile: String, store: TabStore, muting: Bool = false) {
        guard isShown else { return }
        var cards = model.cards
        for i in 0..<min(cards.count, tabs.count) {
            cards[i] = SwitcherCard(tab: tabs[i], thumbnail: store.thumbnail(profile: profile, tabID: tabs[i].id),
                                    favicon: store.favicons.image(for: tabs[i]))
        }
        guard cards != model.cards else { return }
        let newPicture = zip(cards, model.cards).contains { $0.thumbnail !== $1.thumbnail }
        let animation: Animation? = muting ? .snappy(duration: 0.25) : newPicture ? .easeOut(duration: 0.18) : nil
        change(animates ? animation : nil) {
            model.cards = cards
            if newPicture { follow(page: cards.first?.thumbnail) }
        }
    }

    /// The current tab's thumbnail is the page behind the overlay: 0 dark, 1 light. Without one the
    /// page could be either, and only white text on the darker panel reads on both.
    private func follow(page: Thumbnail?) {
        model.lightness = page?.lightness ?? 0
        model.darkText = Glass.wantsDarkText(over: model.lightness, now: isShown ? model.darkText : nil)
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
            showCaptionLater()
            announceSelection()
        }
    }

    /// VoiceOver reads the selected tab, and where it is in the list, as the selection moves.
    func announceSelection(after prefix: String? = nil) {
        if field != nil, model.cards.isEmpty { return announce(SwitcherView.noMatches) }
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
        captionTimer?.invalidate()
        captionTimer = nil
        // Safari has the keyboard back while the switcher goes; from here on it draws the text itself.
        field?.end()
        field = nil
        model.isTyping = false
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
        change {
            model.contentBlur = 0
            model.showsCaption = false
            // Don't keep thumbnails alive after the store has dropped them.
            model.cards = []
            model.layout.fieldHeight = 0
            model.query = ""
        }
    }
}

// MARK: - Model

/// Where everything goes, worked out once per show from the metrics and the grid.
struct SwitcherLayout: Equatable {
    var metrics = OverlayPanel.Metrics.current
    var rows = 0, columns = 0, count = 0
    var cardWidth: CGFloat = 0
    /// The search field's room above the cards; none outside a search.
    var fieldHeight: CGFloat = 0

    init() {}

    init(metrics: OverlayPanel.Metrics, count: Int, grid: (rows: Int, columns: Int, cardWidth: CGFloat)) {
        self.metrics = metrics
        self.count = count
        (rows, columns, cardWidth) = grid
    }

    /// A search's switcher, as wide as the one `before` it (or as five cards), with one row more if
    /// there are tabs for it and it fits: nearly always the cards stay as big as they were. `count`
    /// is how many cards it has room for.
    static func search(metrics m: OverlayPanel.Metrics, total: Int, before: Int, in space: NSSize) -> SwitcherLayout {
        let field = m.fieldHeight + m.fieldGap
        let total = min(total, OverlayPanel.Metrics.maxCards)
        let grid = m.grid(count: min(max(before, 5), total), in: NSSize(width: space.width, height: space.height - field))
        var layout = SwitcherLayout(metrics: m, count: total, grid: grid)
        layout.fieldHeight = field
        if total > grid.rows * grid.columns {
            layout.rows += 1
            if layout.size.height > space.height { layout.rows -= 1 }
        }
        layout.count = min(total, layout.rows * layout.columns)
        return layout
    }

    var isSearch: Bool { fieldHeight > 0 }
    /// The search field in the glass panel, lined up with the thumbnails.
    var fieldFrame: CGRect {
        let inset = metrics.outerPadding + metrics.cardPadding - metrics.highlightInset
        return CGRect(x: inset, y: inset, width: size.width - 2 * inset, height: metrics.fieldHeight)
    }
    /// What's typed in it, between its magnifying glass and the count of tabs that don't fit.
    var fieldTextFrame: CGRect {
        let leading = 32 * metrics.user, trailing = 76 * metrics.user
        return CGRect(x: fieldFrame.minX + leading, y: fieldFrame.minY,
                      width: fieldFrame.width - leading - trailing, height: fieldFrame.height)
    }

    var thumbHeight: CGFloat { metrics.thumbHeight(cardWidth: cardWidth) }
    var cardHeight: CGFloat { metrics.cardHeight(cardWidth: cardWidth) }
    /// Without the line that comes under the cards later, for which the glass grows downwards.
    var size: CGSize {
        CGSize(width: 2 * metrics.outerPadding + CGFloat(columns) * cardWidth,
               height: 2 * metrics.outerPadding + fieldHeight + CGFloat(rows) * cardHeight)
    }

    /// The card under `point` in a panel of size `panel`, with the switcher in its centre. While a
    /// closed card's gap closes, the cards count as already in place.
    func card(at point: CGPoint, in panel: CGSize) -> Int? {
        let dx = (panel.width - size.width) / 2, dy = (panel.height - size.height) / 2
        return cardFrames.firstIndex { $0.offsetBy(dx: dx, dy: dy).contains(point) }
    }

    /// Whether `point` is on the glass, in a panel of size `panel`, with the line under the cards or not.
    func contains(_ point: CGPoint, in panel: CGSize, caption: Bool) -> Bool {
        CGRect(x: (panel.width - size.width) / 2, y: (panel.height - size.height) / 2, width: size.width,
               height: size.height + (caption ? metrics.captionHeight : 0)).contains(point)
    }

    /// The cards' indices, row by row.
    var rowRanges: [Range<Int>] {
        guard columns > 0 else { return [] }
        return stride(from: 0, to: count, by: columns).map { $0..<min($0 + columns, count) }
    }

    /// Each card's frame in the glass panel (top-left origin). A short last row is centred,
    /// but not in a search, where the cards would move sideways with every letter.
    var cardFrames: [CGRect] {
        (0..<count).map { i in
            let row = i / columns, column = i % columns
            let inRow = min(columns, count - row * columns)
            let rowInset = isSearch ? 0 : CGFloat(columns - inRow) * cardWidth / 2
            return CGRect(x: metrics.outerPadding + rowInset + CGFloat(column) * cardWidth,
                          y: metrics.outerPadding + fieldHeight + CGFloat(row) * cardHeight, width: cardWidth, height: cardHeight)
        }
    }
}

struct SwitcherCard: Equatable, Identifiable {
    /// The tab's.
    let id: Int
    var title: String
    /// The page's site; nil without one, and when the title is the page's address already.
    var site: String?
    var thumbnail: Thumbnail?
    var favicon: NSImage?
    var audible = false
    var muted = false

    init(tab: TabInfo, thumbnail: Thumbnail?, favicon: NSImage?) {
        let label = tab.title.isEmpty ? (URL(string: tab.url)?.host() ?? tab.url) : tab.title
        id = tab.id
        title = label.isEmpty || label == "about:blank" ? "New Tab" : label
        site = Settings.site(of: tab.url)
        if let site, Settings.site(of: title.contains("://") ? title : "https://" + title) == site { self.site = nil }
        self.thumbnail = thumbnail
        self.favicon = favicon
        audible = tab.audible ?? false
        muted = tab.muted ?? false
    }

    /// What VoiceOver reads for the card.
    var spoken: String { title + (muted ? ", muted" : audible ? ", playing audio" : "") }

    /// The card's name for assistive apps, which can press it.
    func accessibilityLabel(selected: Bool) -> String {
        spoken + (site.map { ", \($0)" } ?? "") + (selected ? ", selected" : "")
    }

    static func == (a: Self, b: Self) -> Bool {
        a.id == b.id && a.title == b.title && a.site == b.site && a.thumbnail === b.thumbnail
            && a.favicon === b.favicon && a.audible == b.audible && a.muted == b.muted
    }
}

@Observable final class SwitcherModel {
    var layout = SwitcherLayout()
    var cards: [SwitcherCard] = []
    var selected = 0
    /// The page behind the switcher: 0 dark, 1 light.
    var lightness: CGFloat = 0
    /// Black text rather than white, as the panel is over a light page.
    var darkText = false
    /// Whether the line under the cards has come.
    var showsCaption = false
    /// Whether this showing of the switcher animates.
    var animates = false
    /// Softens the cards while Scale & Fade brings them in or takes them away.
    var contentBlur: CGFloat = 0
    /// What's typed in a search. The field itself shows it; the switcher draws only the empty
    /// field's hint and, once the search has ended, the text it goes away with.
    var query = ""
    /// Whether the real field is showing it.
    var isTyping = false
    /// How many matches there's no room for.
    var unseen = 0
    /// VoiceOver or another assistive app pressed card `index`.
    @ObservationIgnored var onPress: ((Int) -> Void)?
}

// MARK: - Views

struct SwitcherView: View {
    let model: SwitcherModel
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        let m = model.layout.metrics
        let shape = RoundedRectangle(cornerRadius: m.outerRadius, style: .continuous)
        let strong = contrast == .increased
        let caption = model.showsCaption ? m.captionHeight : 0
        cards(ink: model.darkText ? .black : .white, strong: strong)
            // A closed card fades where it was; the panel may be smaller there already.
            .clipShape(shape)
            // One blur over all the cards, not one per piece of each card.
            .compositingGroup()
            .blur(radius: model.contentBlur)
            .background {
                Group {
                    if strong || reduceTransparency {
                        Glass.solid(darkText: model.darkText)
                    } else {
                        SwitcherGlass(radius: m.outerRadius, tint: Glass.tint(model.lightness))
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                if strong { shape.strokeBorder(model.darkText ? .black : .white, lineWidth: 1) }
            }
            .padding(OverlayPanel.Metrics.shadowMargin)
            .background { SwitcherShadow(radius: m.outerRadius).accessibilityHidden(true) }
            // The glass grows downwards for the caption: the cards stay in the centre, where they are.
            .padding(.bottom, -caption)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The cards, each placed by the layout and known by its tab, so that one can leave and the
    /// others move to where they go, to another row as well.
    private func cards(ink: Color, strong: Bool) -> some View {
        let layout = model.layout
        return ZStack(alignment: .topLeading) {
            // Always there, so that it slides out from behind the cards with the glass's edge: a view
            // that's new appears where it ends up, and the edge would come past it.
            SearchHeader(model: model, ink: ink, strong: strong)
                .opacity(layout.isSearch ? 1 : 0)
            ForEach(Array(zip(model.cards, layout.cardFrames).enumerated()), id: \.element.0.id) { i, placed in
                let (card, frame) = placed
                CardView(card: card, layout: layout, isSelected: i == model.selected,
                         highlight: Glass.mix(0.28, 0.63, model.lightness), ink: ink, strong: strong)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(card.accessibilityLabel(selected: i == model.selected))
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { model.onPress?(i) }
                    // A card moves as one piece, the highlight it has just got included.
                    .geometryGroup()
                    .offset(x: frame.minX, y: frame.minY)
                    // A closed card shrinks about its own centre, wherever its offset puts it.
                    .transition(.scale(scale: 0.92, anchor: UnitPoint(x: frame.midX / frame.width, y: frame.midY / frame.height))
                        .combined(with: .opacity).animation(.easeOut(duration: 0.12)))
            }
        }
        .frame(width: layout.size.width, height: layout.size.height, alignment: .topLeading)
        .overlay {
            if layout.isSearch, model.cards.isEmpty {
                Text(Self.noMatches).font(.system(size: layout.metrics.fontSize)).foregroundStyle(ink)
                    .padding(.top, layout.fieldHeight)
            }
        }
        .padding(.bottom, model.showsCaption ? layout.metrics.captionHeight : 0)
        .overlay(alignment: .top) {
            if model.showsCaption, model.cards.indices.contains(model.selected) {
                SelectionCaption(card: model.cards[model.selected], layout: layout, ink: ink, animates: model.animates)
                    // It follows the glass's edge down, a little after it.
                    .transition(.opacity.combined(with: .offset(y: -6 * layout.metrics.user))
                        .animation(.easeOut(duration: 0.28).delay(0.08)))
            }
        }
        // Symbols without a colour of their own follow the page too, not the system's appearance.
        .environment(\.colorScheme, model.darkText ? .light : .dark)
    }

    static let noMatches = "No matching tabs"
}

/// The search field over the cards, but for the text being typed, which is a real text field's in a
/// panel of its own (`SearchField`).
struct SearchHeader: View {
    let model: SwitcherModel
    let ink: Color
    let strong: Bool

    var body: some View {
        let layout = model.layout, m = layout.metrics, field = layout.fieldFrame, text = layout.fieldTextFrame
        let shape = Capsule(style: .circular)
        ZStack(alignment: .leading) {
            shape.fill(ink.opacity(0.1))
                .overlay { if strong { shape.strokeBorder(ink, lineWidth: 1) } }
            Image(systemName: "magnifyingglass")
                .font(.system(size: m.fontSize, weight: .medium))
                .foregroundStyle(ink)
                .frame(width: text.minX - field.minX)
            if model.query.isEmpty || !model.isTyping {
                Text(model.query.isEmpty ? "Search open tabs" : model.query)
                    .font(Font(m.fieldFont))
                    .foregroundStyle(ink.opacity(model.query.isEmpty && !strong ? 0.8 : 1))
                    .lineLimit(1)
                    .padding(.leading, text.minX - field.minX + 2)   // as a text field insets its text
            }
            if model.unseen > 0 {
                Text("+\(model.unseen) more")
                    .font(.system(size: m.fontSize).monospacedDigit())
                    .foregroundStyle(ink.opacity(strong ? 1 : 0.7))
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .padding(.trailing, 12 * m.user)
            }
        }
        .frame(width: field.width, height: m.fieldHeight)
        // What's new in it, like "+3 more", moves along too.
        .geometryGroup()
        .offset(x: field.minX, y: field.minY)
        // The text field and the cards say it.
        .accessibilityHidden(true)
    }
}

/// The selected tab's full title and its site, under all the cards. It comes when the selection has
/// rested a moment (`showCaptionLater`) or with a search (`showMatches`), and from then on fades from
/// one tab's to the next.
struct SelectionCaption: View {
    let card: SwitcherCard
    let layout: SwitcherLayout
    let ink: Color
    let animates: Bool

    var body: some View {
        let m = layout.metrics
        let text = card.site.map { "\(card.title) · \($0)" } ?? card.title
        ZStack {
            Text(text)
                .font(.system(size: m.fontSize))
                .foregroundStyle(ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .id(text)
                // One title goes before the next one comes: over each other, neither can be read.
                .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.16).delay(0.07)),
                                        removal: .opacity.animation(.easeOut(duration: 0.08))))
        }
        .animation(animates ? .default : nil, value: text)
        .frame(width: layout.size.width - 2 * (m.outerPadding + m.cardPadding))
        // Only the text fades: placed by its centre (no width), it stays in the middle of the panel
        // while a closed card leaves.
        .transaction { $0.animation = nil }
        .frame(width: 0, height: m.captionHeight)
        .geometryGroup()
        .padding(.top, layout.size.height - m.outerPadding)
        // The cards say all of it already.
        .accessibilityHidden(true)
    }
}

/// One tab: page thumbnail on top, favicon and title below.
struct CardView: View, Equatable {
    let card: SwitcherCard
    let layout: SwitcherLayout
    let isSelected: Bool
    /// The highlight's white, over the panel's glass.
    let highlight: CGFloat
    /// The text's colour, over the panel's glass.
    let ink: Color
    /// With Increase Contrast on.
    let strong: Bool

    var body: some View {
        let m = layout.metrics
        VStack(alignment: .leading, spacing: m.titleGap) {
            thumbnail
                .frame(height: layout.thumbHeight)
                .background {
                    // The highlight is just a white tint over the panel's frosted glass: no rim,
                    // no refraction. It wraps the thumbnail only. On light glass white barely
                    // shows, so there it has a dark outline.
                    if isSelected {
                        let shape = RoundedRectangle(cornerRadius: m.highlightRadius, style: .continuous)
                        shape.fill(Color.white.opacity(highlight))
                            .overlay {
                                if strong {
                                    shape.strokeBorder(ink, lineWidth: 3 * m.user)
                                } else if ink == .black {
                                    shape.strokeBorder(ink.opacity(0.5), lineWidth: 1.5 * m.user)
                                }
                            }
                            .padding(-m.highlightInset)
                            .transition(.identity)
                    }
                }
            HStack(spacing: m.iconTitleGap) {
                icon(card.favicon, symbolStyle: .primary)
                    .frame(width: m.iconSize, height: m.iconSize)
                // Regular weight: the AppKit switcher meant to use semibold but only ever applied
                // it at sizes other than 100%, and regular is the look people know.
                Text(card.title)
                    .font(.system(size: m.fontSize))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .shadow(color: .black.opacity(ink == .black ? 0 : 0.3), radius: 1.5, y: 0.5)
                    // As the card changes size, the text is cut once, not letter by letter.
                    .transaction { $0.animation = nil }
                    .padding(.horizontal, 2)   // as an AppKit label insets its text
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .geometryGroup()
                // Playing sound, or muted: a speaker at the end of the title, as in Safari's tab bar.
                if card.muted || card.audible {
                    // Two icons that swap, not one that changes: for that SwiftUI takes 130 MB of
                    // graphics memory until the switcher closes.
                    ZStack(alignment: .leading) {
                        Image(systemName: card.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                            .id(card.muted)
                            .transition(.scale(scale: 0.6).combined(with: .opacity))
                    }
                    .font(.system(size: m.iconSize * 0.85))
                    .foregroundStyle(ink.opacity(strong ? 1 : 0.7))
                    // As wide either way, so the title stays as it is.
                    .frame(width: m.iconSize * 1.2, alignment: .leading)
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
        .overlay { shape.strokeBorder(strong ? ink.opacity(0.5) : .white.opacity(0.12), lineWidth: strong ? 1 : 0.5) }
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
        guard let layer = view.layer, layer.contents as AnyObject? !== thumbnail.surface else { return }
        // A newer picture fades in over the last one.
        if layer.contents != nil, context.transaction.animation != nil {
            let fade = CATransition()
            fade.duration = 0.18
            layer.add(fade, forKey: kCATransition)
        }
        layer.contents = thumbnail.surface
    }
}

/// The panel's glass: the macOS app switcher's material, with a tint that adapts to the page.
struct SwitcherGlass: NSViewRepresentable {
    let radius: CGFloat
    let tint: CGFloat

    func makeNSView(context: Context) -> NSGlassEffectView {
        let view = NSGlassEffectView()
        // The same glass in light and dark mode: the tint and the text on it go by the page.
        view.appearance = NSAppearance(named: .darkAqua)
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

    /// The black over the panel's glass, for a page of lightness `t`.
    static func tint(_ t: CGFloat) -> CGFloat { mix(0.5, 0.16, t) }

    /// The panel's grey over a page of lightness `t`: the calibrated ones at either end, and what
    /// the glass and its tint make of the pages in between.
    static func panel(_ t: CGFloat) -> CGFloat {
        mix(46.0 / 255 / (1 - tint(0)), 169.0 / 255 / (1 - tint(1)), t) * (1 - tint(t))
    }

    /// The panel with Reduce Transparency or Increase Contrast on, as light or dark as its glass was.
    static func solid(darkText: Bool) -> Color { Color(white: darkText ? 0.93 : 0.16) }

    /// WCAG's contrast between two greys, 1 to 21.
    static func contrast(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        func luminance(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return (max(luminance(a), luminance(b)) + 0.05) / (min(luminance(a), luminance(b)) + 0.05)
    }

    /// Whether black reads better than white on the panel. (Black itself: half-way, anything softer
    /// falls below 4.5:1.) While the switcher is up, the text keeps the colour it has `now` until
    /// the other is clearly better, or it would flicker over a page that changes.
    static func wantsDarkText(over t: CGFloat, now: Bool?) -> Bool {
        let black = contrast(panel(t), 0), white = contrast(panel(t), 1)
        guard let now else { return black > white }
        return now ? black * 1.25 > white : black > white * 1.25
    }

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
    /// The cards are in the view below: VoiceOver finds the one under the pointer all the same.
    nonisolated override func accessibilityHitTest(_ point: NSPoint) -> Any? {
        nonisolated(unsafe) var card: Any?
        MainActor.assumeIsolated { card = superview?.subviews.first?.accessibilityHitTest(point) }
        return card
    }
}

