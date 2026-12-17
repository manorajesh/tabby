import AppKit

/// Slides a section of an open menu open or closed in place, like a disclosure triangle.
///
/// NSMenu can't animate, and its rows can't be resized smoothly through public API (each change
/// relays out the whole menu, about one frame's work). So the section's rows join the menu in one
/// change, then each frame only moves the menu window's bottom edge and a few layers: the rows below
/// the section (About, Quit) ride along on it, and the section's rows tuck under them. That needs
/// the menu's own window and the table it draws its rows with, which are AppKit internals: every
/// assumption is checked before and during a slide, and anything unexpected (a macOS update) just
/// opens or closes the section at once instead.
final class MenuSlide {
    private let menu: NSMenu
    /// The row that toggles the section; the section's rows follow it.
    private let anchor: DisclosureRow
    /// The section's rows. Set before each slide, while the section is closed.
    var items: [NSMenuItem] = []

    /// The menu window's frame with the section open, and its height with it closed.
    private var openFrame: NSRect = .zero
    private var closedHeight: CGFloat = 0
    private var slide: (from: CGFloat, to: CGFloat, start: CFTimeInterval?, duration: CFTimeInterval)?
    private var link: CADisplayLink?
    private var frames = 0
    /// While sliding: the table's rows for the section and for what follows it, with their frames
    /// when the section is open.
    private var rows: (section: [(view: NSView, frame: NSRect)], below: [(view: NSView, frame: NSRect)])?

    init(menu: NSMenu, anchor: DisclosureRow) {
        self.menu = menu
        self.anchor = anchor
    }

    var isInMenu: Bool { items.first?.menu != nil }

    /// Back to closed, with nothing in flight; for when the menu is rebuilt.
    func reset() {
        stop()
        place(lift: 0)
        rows = nil
    }

    func setExpanded(_ expanded: Bool) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
              let window = anchor.window, anchor.enclosingScrollView != nil else {
            return jump(to: expanded, reason: "reduce motion or no menu window")
        }
        if expanded, !isInMenu {
            // Add the rows at once, then put the window back to where it was to slide from there.
            closedHeight = window.frame.height
            setInMenu(true)
            openFrame = window.frame
            guard openFrame.height > closedHeight, let captured = captureRows() else {
                return jump(to: true, reason: "menu rows not as expected")
            }
            rows = captured
            guard setHeight(closedHeight) else { return jump(to: true, reason: "menu window refused its height") }
        } else if rows == nil {
            guard let captured = captureRows() else { return jump(to: expanded, reason: "menu rows not as expected") }
            rows = captured
        }
        // Mid-slide, turn around from wherever the edge is.
        slide = (window.frame.height, expanded ? openFrame.height : closedHeight, nil, expanded ? 0.2 : 0.16)
        if link == nil {
            link = anchor.displayLink(target: self, selector: #selector(step))
            // Menus track in their own run loop mode.
            link?.add(to: .main, forMode: .common)
        }
    }

    /// Opens or closes the section at once, putting back anything a slide moved.
    private func jump(to expanded: Bool, reason: String) {
        log.info("settings \(expanded ? "open" : "closed", privacy: .public) without sliding: \(reason, privacy: .public)")
        stop()
        place(lift: 0)
        rows = nil
        if isInMenu != expanded {
            setInMenu(expanded)
        } else if expanded, openFrame != .zero, let window = anchor.window, window.frame != openFrame {
            // Stopped partway open: the menu doesn't know, so give it back its full height.
            window.setFrame(openFrame, display: true)
            pinScrollToTop()
        }
        anchor.progress = expanded ? 1 : 0
    }

    @objc private func step(_ link: CADisplayLink) {
        guard var slide else { return stop() }
        // The clock starts at the first frame, so showing the rows doesn't eat into the slide.
        let start = slide.start ?? link.timestamp
        slide.start = start
        self.slide = slide
        let t = min(1, (link.targetTimestamp - start) / slide.duration)
        let eased = 1 - pow(1 - t, 4)  // ease out: quick start, soft landing
        let closing = slide.to == closedHeight
        frames += 1
        guard setHeight(slide.from + (slide.to - slide.from) * eased) else {
            return jump(to: !closing, reason: "menu window refused its height")
        }
        guard t >= 1 else { return }
        log.debug("settings slid \(closing ? "closed" : "open", privacy: .public) in \(self.frames) frames")
        frames = 0
        stop()
        if closing {
            // The rows below are already where the closed menu puts them: take the section out
            // first, so no frame ever shows them back in their open places.
            setInMenu(false)
            clearMasks()
            rows = nil
        } else {
            place(lift: 0)
            rows = nil
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
        slide = nil
    }

    /// Adds or removes all of the section's rows in one change. Hiding rows one by one makes the
    /// menu resize and redraw for each, and those in-between states can reach the screen.
    private func setInMenu(_ shown: Bool) {
        var all = menu.items.filter { !items.contains($0) }
        if shown, let i = all.firstIndex(where: { $0.view === anchor }) {
            all.insert(contentsOf: items, at: i + 1)
        }
        menu.items = all
    }

    /// The menu draws its items as rows of a table, one per visible item; finds the rows for the
    /// section and below it. Nil if the menu isn't built that way.
    private func captureRows() -> (section: [(view: NSView, frame: NSRect)], below: [(view: NSView, frame: NSRect)])? {
        guard let table = anchor.enclosingScrollView?.documentView as? NSTableView,
              let last = items.last else { return nil }
        let visible = menu.items.filter { !$0.isHidden }
        guard table.numberOfRows == visible.count, let lastIndex = visible.firstIndex(of: last) else { return nil }
        var section: [(view: NSView, frame: NSRect)] = [], below: [(view: NSView, frame: NSRect)] = []
        for (i, item) in visible.enumerated() {
            guard let row = table.rowView(atRow: i, makeIfNecessary: false) else { return nil }
            // Each item's own view must be in its row, or the rows aren't what they seem.
            if let view = item.view, !view.isDescendant(of: row) { return nil }
            row.wantsLayer = true
            row.layer?.mask = nil  // a reused row may still carry one
            if items.contains(item) { section.append((row, row.frame)) }
            else if i > lastIndex { below.append((row, row.frame)) }
        }
        guard section.count == items.count else { return nil }
        return (section, below)
    }

    /// Moves the rows below the section up by `lift`, and clips the section's rows where they meet.
    private func place(lift: CGFloat) {
        guard let rows else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cut = (rows.below.map(\.frame.minY).min() ?? .greatestFiniteMagnitude) - lift
        for (view, frame) in rows.below { view.setFrameOrigin(NSPoint(x: frame.minX, y: frame.minY - lift)) }
        for (view, frame) in rows.section {
            let shown = min(max(cut - frame.minY, 0), frame.height)
            guard let layer = view.layer else { continue }
            if shown >= frame.height {
                layer.mask = nil
            } else {
                let mask = layer.mask ?? CALayer()
                mask.backgroundColor = NSColor.black.cgColor
                // The table is flipped; keep the row's top part.
                let flipped = layer.isGeometryFlipped || view.isFlipped
                mask.frame = CGRect(x: 0, y: flipped ? 0 : frame.height - shown, width: frame.width, height: shown)
                layer.mask = mask
            }
        }
        CATransaction.commit()
    }

    private func clearMasks() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        rows?.section.forEach { $0.view.layer?.mask = nil }
        CATransaction.commit()
    }

    /// Resizes the open menu from its top edge, keeping its content pinned to the top. False if the
    /// menu didn't take the new height.
    private func pinScrollToTop() {
        guard let scroll = anchor.enclosingScrollView, let parent = scroll.superview else { return }
        var frame = scroll.frame
        frame.origin.y = parent.isFlipped ? 0 : parent.bounds.height - frame.height
        scroll.frame = frame
    }

    private func setHeight(_ height: CGFloat) -> Bool {
        guard let window = anchor.window, anchor.enclosingScrollView?.superview != nil else { return false }
        let h = height.rounded()
        window.setFrame(NSRect(x: openFrame.minX, y: openFrame.maxY - h, width: openFrame.width, height: h),
                        display: false)
        guard abs(window.frame.height - h) < 1 else { return false }
        pinScrollToTop()
        place(lift: openFrame.height - h)
        let range = openFrame.height - closedHeight
        anchor.progress = range > 0 ? min(max((h - closedHeight) / range, 0), 1) : 0
        return true
    }
}
