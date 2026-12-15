import AppKit

/// Command-T as Arc's command bar, with Safari doing the searching. tabby covers the page, lets
/// Safari open its real new tab, and mirrors Safari's own address field and suggestion list
/// (Top Hits, Siri Suggestions, search suggestions, history, bookmarks, iCloud and open tabs, all
/// with Safari's ranking) into the glass bar in the middle of the window. Typing, arrows, Tab,
/// Return and Switch to Tab are Safari's own; Safari's popup and Start Page stay under the cover.
///
/// Reads Safari's interface through Accessibility, so it needs that permission.
final class SafariMirror: NSObject {
    private let bridge: SafariBridge
    private let store: TabStore
    private let panel = CommandPanel()
    private let cover = CoverPanel()
    private let queue = DispatchQueue(label: "dev.mano.tabby.mirror", qos: .userInteractive)

    private var timer: DispatchSourceTimer?
    private var app: AXUIElement?
    private var window: AXUIElement?
    private var field: AXUIElement?
    private var pid: pid_t = 0
    /// Last thing shown, to skip identical updates.
    private var shown: Snapshot?
    private var results: [CommandBar.Result] = []
    private var images: [String: NSImage] = [:]
    private var openedAt = Date.distantPast
    private var sawFocus = false
    private var lastChange = Date.distantPast
    private var maxHeight: CGFloat = 600

    private(set) var isShown = false
    /// Escape belongs to the bar while it's open.
    var onOpenChange: ((Bool) -> Void)?

    init(bridge: SafariBridge, store: TabStore) {
        self.bridge = bridge
        self.store = store
        super.init()
        panel.onClickRow = { [weak self] i in self?.choose(i) }
        cover.onClick = { [weak self] in self?.cancel() }
    }

    static var isAvailable: Bool { AXIsProcessTrusted() }
    static var debug = false

    // MARK: Opening and closing

    func show() {
        guard let pid = bridge.safariPID else { return }
        let start = DispatchTime.now()
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        guard let window = AX.element(app, kAXFocusedWindowAttribute), let frame = AX.frame(window) else { return }
        // The toolbar's address field; the same element serves the new tab.
        let toolbar = AX.child(of: window, role: kAXToolbarRole)
        guard let field = toolbar.flatMap({ AX.find(in: $0, depth: 2, where: { $0.identifier == "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD" }) })
        else { return }
        self.pid = pid
        self.app = app
        self.window = window
        self.field = field

        // The page area, below the toolbar (the web view itself reaches under it). The cover goes
        // there first, so neither the Start Page nor Safari's popup is ever seen.
        let toolbarBottom = toolbar.flatMap(AX.frame)?.maxY ?? frame.minY + 52
        var content = AX.child(of: window, role: kAXSplitGroupRole)
            .flatMap { AX.child(of: $0, role: kAXTabGroupRole) }
            .flatMap { AX.children($0).first }
            .flatMap(AX.frame) ?? frame
        content = CGRect(x: content.minX, y: toolbarBottom, width: content.width, height: frame.maxY - toolbarBottom)
        let windowFrame = Self.cocoa(frame)
        cover.present(over: Self.cocoa(content))
        let title = AX.string(window, kAXTitleAttribute)
        if let thumb = currentThumbnail(title: title) {
            DispatchQueue.global(qos: .userInteractive).async { [cover] in
                let frosted = CoverPanel.frosted(thumb)
                DispatchQueue.main.async { if self.isShown { cover.setImage(frosted) } }
            }
        }
        maxHeight = max(300, windowFrame.height * 0.75)
        panel.presentMirror(over: windowFrame)
        panel.setMirrorText("", selection: NSRange(location: 0, length: 0))
        panel.show([], selected: 0, maxHeight: maxHeight, icons: { _ in nil })

        isShown = true
        shown = nil
        sawFocus = false
        openedAt = Date()
        lastChange = Date()
        onOpenChange?(true)
        // Safari's own Command-T: a real new tab with its address field focused.
        Self.postKey(17, flags: .maskCommand, to: pid)
        startPolling()
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        log.info("mirror bar shown in \(ms, privacy: .public)ms")
    }

    /// Esc, Command-T again, or a click outside the bar: close it and the new tab.
    func cancel() {
        guard isShown else { return }
        hide()
        bridge.closeFrontTabIfNew()
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        timer?.cancel()
        timer = nil
        panel.orderOut(nil)
        cover.orderOut(nil)
        cover.clear()
        results = []
        images.removeAll()
        app = nil
        window = nil
        field = nil
        onOpenChange?(false)
    }

    func refreshIcons() {
        guard isShown else { return }
        panel.show(results, selected: selectedIndex, maxHeight: maxHeight, icons: icon)
    }

    // MARK: Mirroring

    private struct Snapshot: Equatable {
        var text = ""
        var selection = NSRange(location: 0, length: 0)
        var focused = false
        var rows: [Row] = []
    }

    struct Row: Equatable {
        var kind: String
        var title: String
        var subtitle: String?
        var isHeader = false
        var isSelected = false
        var imageKey: String?
    }

    private var selectedIndex: Int { results.indices.first { results[$0].isSelected } ?? 0 }

    /// Reads Safari about 30 times a second while the bar is open, slowing down once nothing has
    /// changed for a while (suggestions arrive from the network a little after each keystroke).
    private func startPolling() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(30), repeating: .milliseconds(30), leeway: .milliseconds(5))
        // Quiet for a while (about 1.5 s with no change): only the field is watched, five times a
        // second. Safari changes the field's text as the selection moves, so a change there
        // brings back full reads.
        var quiet = 0
        var lastField: (String, NSRange, Bool)?
        var lastRows: [Row] = []
        timer.setEventHandler { [weak self] in
            guard let self, let app = self.app, let field = self.field else { return }
            quiet += 1
            if quiet > 50 {
                guard quiet % 5 == 0 else { return }
                let state = Self.fieldState(field)
                if let last = lastField, last == state { return }
                quiet = 0
            }
            var newImages: [String: NSImage] = [:]
            let snapshot = Self.read(app: app, field: field, images: &newImages)
            let fieldNow = (snapshot.text, snapshot.selection, snapshot.focused)
            if let last = lastField, last != fieldNow || snapshot.rows != lastRows { quiet = 0 }
            lastField = fieldNow
            lastRows = snapshot.rows
            DispatchQueue.main.async { self.apply(snapshot, images: newImages) }
        }
        self.timer = timer
        timer.resume()
    }

    private func apply(_ snapshot: Snapshot, images newImages: [String: NSImage]) {
        guard isShown else { return }
        if Self.debug { print(String(format: "%.2f", Date().timeIntervalSince(openedAt)), "focused", snapshot.focused, "text", snapshot.text, "rows", snapshot.rows.map { $0.kind + ($0.imageKey != nil ? "+img" : "") }.joined(separator: ",")) }
        // Safari is done once its field lets go: Return opened something, or Switch to Tab.
        if snapshot.focused { sawFocus = true }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != pid
            || (sawFocus && !snapshot.focused)
            || (!sawFocus && Date().timeIntervalSince(openedAt) > 1.5) {
            hide()
            return
        }
        images.merge(newImages) { a, _ in a }
        guard snapshot != shown else { return }
        lastChange = Date()
        if snapshot.text != shown?.text || snapshot.selection != shown?.selection {
            panel.setMirrorText(snapshot.text, selection: snapshot.selection)
        }
        if snapshot.rows != shown?.rows {
            results = snapshot.text.isEmpty ? [] : snapshot.rows.map(result)
            panel.show(results, selected: selectedIndex, maxHeight: maxHeight, icons: icon)
        }
        shown = snapshot
    }

    private static func fieldState(_ field: AXUIElement) -> (String, NSRange, Bool) {
        let text = AX.string(field, kAXValueAttribute) ?? ""
        return (text, AX.range(field, kAXSelectedTextRangeAttribute) ?? NSRange(location: text.utf16.count, length: 0),
                AX.bool(field, kAXFocusedAttribute))
    }

    /// Safari's field and list, read on the mirror queue.
    private static func read(app: AXUIElement, field: AXUIElement, images: inout [String: NSImage]) -> Snapshot {
        var s = Snapshot()
        (s.text, s.selection, s.focused) = fieldState(field)
        guard s.focused, let table = popupTable(app) else { return s }

        // Section headers and rows, in on-screen order.
        var items: [(y: CGFloat, row: Row)] = []
        for section in AX.children(table) {
            for child in AX.children(section) {
                let a = AX.Attributes(child)
                if a.role == kAXStaticTextRole, let header = a.description, !header.isEmpty {
                    items.append((a.y, Row(kind: "header", title: header, isHeader: true)))
                    continue
                }
                guard let kind = a.identifier, let rowElement = AX.children(child).first,
                      let cell = AX.children(rowElement).first else { continue }
                let c = AX.Attributes(cell)
                var texts: [String] = []
                var image: NSImage?
                // Plain rows label their title and subtitle; Safari reuses rows, so the text
                // inside an unused subtitle can be stale. Rich rows (Siri) only have text.
                let labels = AX.children(cell).map(AX.Attributes.init)
                if !labels.isEmpty, labels.allSatisfy({ $0.role == "AXUnknown" }) {
                    texts = labels.compactMap { $0.description?.replacingOccurrences(of: "\u{200E}", with: "")
                        .trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    var ignored: [String] = []
                    collect(cell, depth: 0, texts: &ignored, image: &image)
                } else {
                    collect(cell, depth: 0, texts: &texts, image: &image)
                }
                guard let title = texts.first else { continue }
                let rest = labels.allSatisfy({ $0.role == "AXUnknown" }) ? texts.dropFirst().joined(separator: " ") : texts.dropFirst().joined()
                var row = Row(kind: kind, title: title, subtitle: rest.isEmpty ? nil : rest, isSelected: c.selected)
                if let image {
                    row.imageKey = kind + title
                    images[row.imageKey!] = image
                }
                items.append((a.y, row))
            }
        }
        s.rows = items.sorted { $0.y < $1.y }.map(\.row)
        return s
    }

    private static func popupTable(_ app: AXUIElement) -> AXUIElement? {
        for child in AX.children(app) where AX.string(child, kAXRoleAttribute) == kAXScrollAreaRole {
            if let table = AX.children(child).first, AX.string(table, "AXIdentifier") == "CompletionListTableView" {
                return table
            }
        }
        return nil
    }

    /// Visible text and the first picture inside a row. Safari's own pictures (Siri Suggestions)
    /// come as PNG data.
    private static func collect(_ e: AXUIElement, depth: Int, texts: inout [String], image: inout NSImage?) {
        guard depth < 6 else { return }
        for child in AX.children(e) {
            let role = AX.string(child, kAXRoleAttribute)
            if role == kAXStaticTextRole, let v = AX.string(child, kAXValueAttribute) {
                let clean = v.replacingOccurrences(of: "\u{200E}", with: "")
                if !clean.trimmingCharacters(in: .whitespaces).isEmpty {
                    // Separators like " · " keep their spaces; titles don't.
                    texts.append(texts.isEmpty ? clean.trimmingCharacters(in: .whitespaces) : clean)
                }
            } else if role == kAXImageRole, image == nil,
                      let data = (AX.value(child, "AXImageData") as? [Data])?.first ?? AX.value(child, "AXImageData") as? Data {
                image = NSImage(data: data)
            }
            collect(child, depth: depth + 1, texts: &texts, image: &image)
        }
    }

    // MARK: Rows

    private func result(_ row: Row) -> CommandBar.Result {
        if row.isHeader { return .header(row.title) }
        var r = CommandBar.Result(action: .none, title: row.title, subtitle: row.subtitle?.trimmingCharacters(in: .whitespaces))
        r.isSelected = row.isSelected
        r.mirrorKind = row.kind
        r.imageKey = row.imageKey
        if row.kind == "SwitchToTab" { r.accessory = "Switch to Tab" }
        if let host = Self.host(in: row) { r.iconURL = "https://\(host)/" }
        return r
    }

    /// The site a row is about, from its subtitle ("github.com", "en.wikipedia.org • Visited…",
    /// "louvre.fr/en").
    private static func host(in row: Row) -> String? {
        guard row.kind != "SearchSuggestion", let subtitle = row.subtitle else { return nil }
        let first = subtitle.components(separatedBy: " • ").first?.trimmingCharacters(in: .whitespaces) ?? ""
        let host = first.split(separator: "/").first.map(String.init) ?? first
        return host.contains(".") && !host.contains(" ") ? host : nil
    }

    private func icon(for r: CommandBar.Result) -> NSImage? {
        if let key = r.imageKey, let image = images[key] { return image }
        if let url = r.iconURL {
            let tab = TabInfo(id: 0, title: "", url: url, favIconUrl: nil, index: 0)
            if let image = store.favicons.image(for: tab) { return image }
            store.favicons.prefetch(for: tab)
        }
        let symbol: String
        switch r.mirrorKind {
        case "SearchSuggestion": symbol = (r.subtitle ?? "").hasSuffix("ago") ? "clock" : "magnifyingglass"
        case "HistoryCompletionItem": symbol = "clock"
        case let kind? where kind.contains("Bookmark"): symbol = "book"
        case "SwitchToTab": symbol = "square.on.square"
        default: symbol = "globe"
        }
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }

    // MARK: Choosing with the mouse

    /// A click on a row: move Safari's selection there with the arrow keys, then Return, so Safari
    /// opens it exactly as it would have.
    private func choose(_ i: Int) {
        guard results.indices.contains(i), !results[i].isHeader else { return }
        let selectable = results.indices.filter { !results[$0].isHeader }
        guard let target = selectable.firstIndex(of: i) else { return }
        let current = selectable.firstIndex(of: selectedIndex) ?? 0
        let steps = target - current
        for _ in 0..<abs(steps) { Self.postKey(steps > 0 ? 125 : 126, to: pid) }
        Self.postKey(36, to: pid)
    }

    private static func postKey(_ code: CGKeyCode, flags: CGEventFlags = [], to pid: pid_t) {
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            e.postToPid(pid)
        }
    }

    // MARK: Cover

    /// The page the user is looking at, from the extension's last capture of the current tab.
    private func currentThumbnail(title: String?) -> CGImage? {
        guard let context = store.context(windowTitle: title), let tab = context.tabs.first else { return nil }
        return store.thumbnail(profile: context.profile, tabID: tab.id)
    }

    /// Accessibility rects use a top-left origin on the primary display; Cocoa uses bottom-left.
    static func cocoa(_ r: CGRect) -> NSRect {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: r.minX, y: primaryHeight - r.minY - r.height, width: r.width, height: r.height)
    }
}

// MARK: - Cover

/// Sits over Safari's page while the bar is open: the page as last captured, frosted and dimmed,
/// so Safari's new tab and suggestion popup underneath are never seen. A click on it closes the bar.
final class CoverPanel: NSPanel {
    var onClick: (() -> Void)?
    private let imageLayer = CALayer()
    private let dimLayer = CALayer()
    private static let context = CIContext(options: [.cacheIntermediates: false])

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = true
        hasShadow = false
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = NSView()
        view.wantsLayer = true
        view.layer?.addSublayer(imageLayer)
        view.layer?.addSublayer(dimLayer)
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.masksToBounds = true
        contentView = view
    }

    override var canBecomeKey: Bool { false }
    override func mouseDown(with event: NSEvent) { onClick?() }

    func present(over frame: NSRect) {
        setFrame(frame, display: false)
        let dark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = CGRect(origin: .zero, size: frame.size)
        dimLayer.frame = imageLayer.frame
        imageLayer.contents = nil
        contentView?.layer?.backgroundColor = (dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.96, alpha: 1)).cgColor
        dimLayer.backgroundColor = NSColor.black.withAlphaComponent(dark ? 0.3 : 0.12).cgColor
        CATransaction.commit()
        orderFrontRegardless()
    }

    func clear() { imageLayer.contents = nil }

    func setImage(_ image: CGImage?) {
        guard let image else { return }
        let fade = CABasicAnimation(keyPath: "contents")
        fade.duration = 0.12
        imageLayer.add(fade, forKey: "contents")
        imageLayer.contents = image
    }

    /// The capture is about a third of the screen's resolution, so it's blurred on purpose rather
    /// than shown soft; that also hides any change on the page since it was taken.
    static func frosted(_ image: CGImage) -> CGImage? {
        let input = CIImage(cgImage: image)
        guard let blur = CIFilter(name: "CIGaussianBlur", parameters: [kCIInputImageKey: input.clampedToExtent(),
                                                                       kCIInputRadiusKey: 10]),
              let output = blur.outputImage?.cropped(to: input.extent) else { return nil }
        return context.createCGImage(output, from: input.extent)
    }
}

// MARK: - Accessibility helpers

enum AX {
    static func value(_ e: AXUIElement, _ attribute: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(e, attribute as CFString, &v) == .success ? v : nil
    }

    static func element(_ e: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let v = value(e, attribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    static func string(_ e: AXUIElement, _ attribute: String) -> String? { value(e, attribute) as? String }
    static func bool(_ e: AXUIElement, _ attribute: String) -> Bool { (value(e, attribute) as? Bool) ?? false }
    static func children(_ e: AXUIElement) -> [AXUIElement] { (value(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }

    static func range(_ e: AXUIElement, _ attribute: String) -> NSRange? {
        guard let v = value(e, attribute), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var r = CFRange()
        return AXValueGetValue(v as! AXValue, .cfRange, &r) ? NSRange(location: r.location, length: r.length) : nil
    }

    static func frame(_ e: AXUIElement) -> CGRect? {
        var p = CGPoint.zero, s = CGSize.zero
        guard let pv = value(e, kAXPositionAttribute), let sv = value(e, kAXSizeAttribute),
              AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
        return CGRect(origin: p, size: s)
    }

    /// The attributes the mirror needs from one element, in a single round trip.
    struct Attributes {
        var role: String?
        var identifier: String?
        var description: String?
        var selected = false
        var y: CGFloat = 0

        init(_ e: AXUIElement) {
            let names = [kAXRoleAttribute, "AXIdentifier", kAXDescriptionAttribute, kAXSelectedAttribute, kAXPositionAttribute] as CFArray
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(e, names, [], &values) == .success,
                  let list = values as? [AnyObject], list.count == 5 else { return }
            role = list[0] as? String
            identifier = list[1] as? String
            description = list[2] as? String
            selected = (list[3] as? Bool) ?? false
            var p = CGPoint.zero
            if CFGetTypeID(list[4]) == AXValueGetTypeID(), AXValueGetValue(list[4] as! AXValue, .cgPoint, &p) { y = p.y }
        }
    }

    static func child(of e: AXUIElement, role: String) -> AXUIElement? {
        children(e).first { string($0, kAXRoleAttribute) == role }
    }

    static func find(in e: AXUIElement, depth: Int, where match: (Attributes) -> Bool) -> AXUIElement? {
        for child in children(e) {
            if match(Attributes(child)) { return child }
            if depth > 0, let found = find(in: child, depth: depth - 1, where: match) { return found }
        }
        return nil
    }
}
