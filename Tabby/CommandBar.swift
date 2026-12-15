import AppKit

/// Command-T in Safari opens this instead of a new tab, like Arc's command bar, with what Safari's
/// own address bar would offer: Top Hits from Safari's history and bookmarks (completed inline),
/// your search engine's suggestions as Safari gets them, open tabs to switch to, tabs open on your
/// other devices, and more bookmarks, Reading List and history. Return opens the pick in a new tab, or switches to it if it's open;
/// Esc closes the bar and leaves everything as it was.
///
/// Safari's history and bookmarks need Full Disk Access; without it the bar uses the history
/// tabby's extension keeps.
final class CommandBar: NSObject, NSTextFieldDelegate, NSWindowDelegate {
    private let bridge: SafariBridge
    private let favicons: FaviconCache
    private let panel = CommandPanel()
    private let suggestions = SearchSuggestions()
    private let library = SafariLibrary()
    private let libraryQueue = DispatchQueue(label: "dev.mano.tabby.library", qos: .userInitiated)
    private var usesSafariLibrary = false
    private var engine = SearchEngine.google

    private var results: [Result] = []
    private var selected = 0
    private var openTabs: [SafariBridge.OpenTab] = []
    private var bookmarks: [SafariLibrary.Page] = []
    private var cloudTabs: [SafariLibrary.CloudTab] = []
    private var ownHistory: [SafariLibrary.Page] = []
    /// History and bookmarks matching `pagesQuery`.
    private var pages: [SafariLibrary.Page] = []
    private var pagesQuery = ""
    private var lastTyped = ""
    private var growing = false
    private var completion: String?
    private var maxHeight: CGFloat = 600

    private(set) var isShown = false

    init(bridge: SafariBridge, favicons: FaviconCache) {
        self.bridge = bridge
        self.favicons = favicons
        super.init()
        panel.delegate = self
        panel.field.delegate = self
        panel.onClickRow = { [weak self] i in self?.open(i) }
        suggestions.onResults = { [weak self] query in
            guard let self, query == self.query else { return }
            self.update()
        }
    }

    /// What was typed (without an inline completion).
    private var query: String {
        let text = panel.field.stringValue
        if completion != nil, let editor = panel.field.currentEditor() {
            return String(text.prefix(editor.selectedRange.location)).trimmingCharacters(in: .whitespaces)
        }
        return text.trimmingCharacters(in: .whitespaces)
    }

    // MARK: Showing

    func show(over windowFrame: NSRect) {
        let start = DispatchTime.now()
        engine = .current
        suggestions.engine = engine
        openTabs = bridge.openTabs()
        usesSafariLibrary = SafariLibrary.isAvailable
        if usesSafariLibrary {
            libraryQueue.sync { library.open() }
            bookmarks = library.bookmarks()
            // Cached after the first read; that one takes ~15 ms, so off the main thread.
            libraryQueue.async { [weak self, library] in
                let tabs = library.cloudTabs()
                DispatchQueue.main.async {
                    guard let self, self.isShown else { return }
                    self.cloudTabs = tabs
                    if !self.query.isEmpty { self.update() }
                }
            }
        } else {
            ownHistory = Self.loadOwnHistory()
        }
        lastTyped = ""
        growing = false
        completion = nil
        pages = []
        pagesQuery = "\u{0}"
        panel.field.stringValue = ""
        maxHeight = max(300, windowFrame.height * 0.75)
        panel.present(over: windowFrame)
        isShown = true
        loadPages(for: "")
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
        log.info("command bar shown in \(ms, privacy: .public)ms (\(self.openTabs.count) tabs, Safari history: \(self.usesSafariLibrary))")
    }

    /// `returnToSafari`: give Safari the keyboard back (not when the bar closes because you
    /// clicked into another app).
    func hide(returnToSafari: Bool = true) {
        guard isShown else { return }
        isShown = false
        panel.orderOut(nil)
        if returnToSafari, let pid = bridge.safariPID {
            NSRunningApplication(processIdentifier: pid)?.activate()
        }
        results = []
        pages = []
        ownHistory = []
        openTabs = []
        cloudTabs = []
        libraryQueue.async { [library] in library.close() }
    }

    func windowDidResignKey(_ notification: Notification) {
        hide(returnToSafari: false)
    }

    func refreshIcons() {
        guard isShown else { return }
        panel.show(results, selected: selected, maxHeight: maxHeight, icons: icon)
    }

    private static func loadOwnHistory() -> [SafariLibrary.Page] {
        guard let file = Shared.historyFile, let data = try? Data(contentsOf: file),
              let history = try? JSONDecoder().decode([String: Visit].self, from: data) else { return [] }
        return history.map { url, visit in
            // Roughly Safari's scale: visits, decaying over a few weeks.
            let age = max(0, Date().timeIntervalSince1970 - visit.last) / 86400
            return SafariLibrary.Page(url: url, title: visit.title, score: Double(visit.count) * 100 / (1 + age / 7))
        }
    }

    // MARK: Typing

    func controlTextDidChange(_ obj: Notification) {
        let typed = panel.field.stringValue
        growing = typed.count > lastTyped.count && typed.hasPrefix(lastTyped)
        lastTyped = typed
        completion = nil
        let q = query
        suggestions.fetch(q)
        loadPages(for: q)
        update()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): open(selected); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        case #selector(NSResponder.insertTab(_:)):
            textView.selectedRange = NSRange(location: textView.string.utf16.count, length: 0)
            completion = nil
            lastTyped = textView.string
            update()
            return true
        case #selector(NSResponder.deleteBackward(_:)) where completion != nil:
            // The first Delete only removes the completion, as in Safari.
            textView.replaceCharacters(in: textView.selectedRange, with: "")
            completion = nil
            lastTyped = textView.string
            growing = false
            update()
            return true
        default: return false
        }
    }

    private func move(_ step: Int) {
        let selectable = results.indices.filter { !results[$0].isHeader }
        guard !selectable.isEmpty else { return }
        let at = selectable.firstIndex(of: selected) ?? 0
        selected = selectable[(at + step + selectable.count) % selectable.count]
        panel.select(selected)
    }

    /// History and bookmarks for `q`: Safari's, queried off the main thread, or tabby's own.
    private func loadPages(for q: String) {
        let words = q.lowercased().split(separator: " ").map(String.init)
        func matches(_ p: SafariLibrary.Page) -> Bool {
            let hay = (p.title + " " + p.url).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        if usesSafariLibrary {
            let marks = q.isEmpty ? [] : bookmarks.filter(matches)
            libraryQueue.async { [weak self, library] in
                let history = library.history(matching: q, limit: 40)
                DispatchQueue.main.async { self?.receive(pages: marks + history, for: q) }
            }
        } else {
            let found = ownHistory.filter(matches).sorted { $0.score > $1.score }
            receive(pages: Array(found.prefix(40)), for: q)
        }
    }

    private func receive(pages: [SafariLibrary.Page], for q: String) {
        guard isShown, q == query else { return }
        self.pages = pages
        pagesQuery = q
        if growing, completion == nil, let host = completeAddress(q), host.count > q.count,
           panel.field.stringValue == lastTyped, let editor = panel.field.currentEditor() {
            // Safari-style inline completion: the rest of the address, selected.
            completion = host
            panel.field.stringValue = lastTyped + host.dropFirst(q.count)
            editor.selectedRange = NSRange(location: lastTyped.utf16.count,
                                           length: host.utf16.count - q.utf16.count)
        }
        update()
    }

    /// The host to complete `typed` to: the best-scored page or open tab whose host starts with it.
    private func completeAddress(_ typed: String) -> String? {
        let q = typed.lowercased()
        guard !q.isEmpty, !q.contains(" ") else { return nil }
        var best: (host: String, score: Double)?
        func consider(_ url: String, _ score: Double) {
            guard let host = Self.displayHost(url), host.hasPrefix(q) else { return }
            if best == nil || score > best!.score { best = (host, score) }
        }
        for p in pages { consider(p.url, p.score + (p.isBookmark ? 500 : 0)) }
        for tab in openTabs { consider(tab.url, 1) }
        return best?.host
    }

    /// "https://www.example.com/x" -> "example.com"
    static func displayHost(_ url: String) -> String? {
        guard let host = URL(string: url)?.host()?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: Results

    struct Result {
        enum Action {
            case open(String)
            case search(String)
            case tab(SafariBridge.OpenTab)
            case openPrivacySettings
            case none
        }
        let action: Action
        let title: String
        var subtitle: String?
        var iconURL: String?
        var imageURL: URL?
        var symbol: String?
        var accessory: String?
        var isHeader = false
        /// Mirror mode: Safari's selected row, its row type, and a picture Safari supplied.
        var isSelected = false
        var mirrorKind: String?
        var imageKey: String?

        static func header(_ title: String) -> Result { Result(action: .none, title: title, isHeader: true) }
    }

    private func update() {
        results = makeResults()
        selected = results.firstIndex { !$0.isHeader } ?? 0
        panel.show(results, selected: selected, maxHeight: maxHeight, icons: icon)
    }

    private func makeResults() -> [Result] {
        let q = query
        let lower = q.lowercased()
        // While the new query's pages are being looked up, narrow the previous ones.
        let words = lower.split(separator: " ").map(String.init)
        let current = pagesQuery == q ? pages : pages.filter { p in
            let hay = (p.title + " " + p.url).lowercased()
            return words.allSatisfy { hay.contains($0) }
        }
        var out: [Result] = []
        var seen = Set<String>()
        func key(_ url: String) -> String {
            url.lowercased().replacingOccurrences(of: "://www.", with: "://").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        func openTab(for url: String) -> SafariBridge.OpenTab? { openTabs.first { key($0.url) == key(url) } }
        func pageResult(_ p: SafariLibrary.Page) -> Result {
            if let tab = openTab(for: p.url) {
                return Result(action: .tab(tab), title: p.title.isEmpty ? p.url : p.title, subtitle: Self.displayHost(p.url),
                              iconURL: p.url, accessory: "Switch to Tab")
            }
            let host = Self.displayHost(p.url)
            return Result(action: .open(p.url), title: p.title.isEmpty ? p.url : p.title,
                          subtitle: p.kind == .readingList ? ["Reading List", host].compactMap { $0 }.joined(separator: " · ") : host,
                          iconURL: p.url)
        }

        if q.isEmpty {
            let top = current.filter { !$0.isBookmark }.prefix(6)
            if !top.isEmpty { out.append(.header("Frequently Visited")) }
            for p in top where seen.insert(key(p.url)).inserted { out.append(pageResult(p)) }
            if !usesSafariLibrary {
                out.append(Result(action: .openPrivacySettings, title: "Include Safari history and bookmarks",
                                  subtitle: "Give tabby Full Disk Access", symbol: "lock.shield"))
            }
            return out
        }

        // Top Hits: the address being completed, then pages whose host or a title word starts with
        // what was typed, by Safari's score.
        func strength(_ p: SafariLibrary.Page) -> Double {
            let hostPrefix = Self.displayHost(p.url)?.hasPrefix(lower) == true
            let titleWord = p.title.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .contains { $0.hasPrefix(lower) }
            guard hostPrefix || titleWord else { return 0 }
            return (p.score + (p.isBookmark ? 500 : 0) + 1) * (hostPrefix ? 4 : 1)
        }
        var hits: [Result] = []
        if let completion {
            // The completed site's best page (its home page if visited), else the bare host.
            let candidates = current.filter { Self.displayHost($0.url) == completion }
                .sorted { $0.url.count != $1.url.count ? $0.url.count < $1.url.count : $0.score > $1.score }
            if let page = candidates.first {
                hits.append(pageResult(page))
                seen.insert(key(page.url))
            } else {
                let url = "https://" + completion
                hits.append(Result(action: .open(url), title: completion, iconURL: url))
                seen.insert(key(url))
            }
        } else if let url = Self.normalized(q) {
            hits.append(Result(action: .open(url), title: q, subtitle: "Go to site", symbol: "globe"))
            seen.insert(key(url))
        }
        let strong = current.map { ($0, strength($0)) }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        for (p, _) in strong where hits.count < 2 && seen.insert(key(p.url)).inserted { hits.append(pageResult(p)) }
        if !hits.isEmpty { out.append(.header("Top Hits")); out += hits }

        // The engine's suggestions, as Safari shows them.
        out.append(.header("\(engine.name) Suggestions"))
        let list = suggestions.results(for: q)
        let same = list.first { $0.text.lowercased() == lower }
        out.append(Result(action: .search(q), title: q, subtitle: same?.detail, imageURL: same?.image, symbol: "magnifyingglass"))
        var shown = 1
        for s in list where s.text.lowercased() != lower && shown < 6 {
            out.append(Result(action: .search(s.text), title: s.text, subtitle: s.detail, imageURL: s.image,
                              symbol: "magnifyingglass"))
            shown += 1
        }

        // Open tabs.
        var tabs: [Result] = []
        for tab in openTabs where tabs.count < 3 {
            let hay = (tab.title + " " + tab.url).lowercased()
            guard words.allSatisfy({ hay.contains($0) }), seen.insert(key(tab.url)).inserted else { continue }
            tabs.append(Result(action: .tab(tab), title: tab.title.isEmpty ? tab.url : tab.title,
                               subtitle: Self.displayHost(tab.url), iconURL: tab.url, accessory: "Switch to Tab"))
        }
        if !tabs.isEmpty { out.append(.header("Switch to Tab")); out += tabs }

        // Tabs open on your other devices.
        var remote: [Result] = []
        for tab in cloudTabs where remote.count < 3 {
            let hay = (tab.title + " " + tab.url).lowercased()
            guard words.allSatisfy({ hay.contains($0) }), seen.insert(key(tab.url)).inserted else { continue }
            remote.append(Result(action: .open(tab.url), title: tab.title.isEmpty ? tab.url : tab.title,
                                 subtitle: [tab.device, Self.displayHost(tab.url)].compactMap { $0 }.joined(separator: " · "),
                                 iconURL: tab.url))
        }
        if !remote.isEmpty { out.append(.header("iCloud Tabs")); out += remote }

        // The rest of history and bookmarks.
        var more: [Result] = []
        for p in current.sorted(by: { $0.score + ($0.isBookmark ? 500 : 0) > $1.score + ($1.isBookmark ? 500 : 0) })
        where more.count < 3 && seen.insert(key(p.url)).inserted {
            more.append(pageResult(p))
        }
        if !more.isEmpty { out.append(.header("Bookmarks and History")); out += more }
        return out
    }

    private func icon(for result: Result) -> NSImage? {
        if let url = result.iconURL {
            let tab = TabInfo(id: 0, title: "", url: url, favIconUrl: nil, index: 0)
            if let image = favicons.image(for: tab) { return image }
            favicons.prefetch(for: tab)
        }
        if let url = result.imageURL, let image = suggestions.image(url) { return image }
        return result.symbol.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            ?? NSImage(systemSymbolName: "globe", accessibilityDescription: nil)
    }

    /// A URL if `text` looks like one ("apple.com", "localhost:3000", "https://…"), else nil.
    static func normalized(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        if t.contains("://") { return URL(string: t) != nil ? t : nil }
        let host = t.split(separator: "/").first.map(String.init) ?? t
        let looksLikeHost = host.contains(".") && !host.hasSuffix(".") && !host.hasPrefix(".")
            || host.hasPrefix("localhost") || host.range(of: #"^\d+\.\d+\.\d+\.\d+(:\d+)?$"#, options: .regularExpression) != nil
        return looksLikeHost ? "https://" + t : nil
    }

    // MARK: Acting

    private func open(_ i: Int) {
        guard results.indices.contains(i), !results[i].isHeader else { return }
        let action = results[i].action
        hide()
        switch action {
        case .open(let url): bridge.openInNewTab(url)
        case .search(let q): if let url = engine.searchURL(q) { bridge.openInNewTab(url.absoluteString) }
        case .tab(let tab): bridge.showTab(windowID: tab.windowID, index: tab.index)
        case .openPrivacySettings:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles")!)
        case .none: break
        }
    }
}

// MARK: - Search suggestions

/// The search engine's suggestions as Safari receives them. For Google that's the `client=safari`
/// feed, which includes the short description and picture Safari shows for people, places and
/// things ("jaguars", "Football team").
final class SearchSuggestions {
    struct Suggestion {
        let text: String
        let detail: String?
        let image: URL?
    }

    var engine = SearchEngine.google { didSet { if engine.name != oldValue.name { cache.removeAll() } } }
    var onResults: ((String) -> Void)?
    private var cache: [String: [Suggestion]] = [:]
    private var images: [URL: NSImage] = [:]
    private var task: URLSessionDataTask?
    private var debounce: DispatchWorkItem?
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        return URLSession(configuration: config)
    }()

    func results(for query: String) -> [Suggestion] { cache[query.lowercased()] ?? [] }

    func fetch(_ query: String) {
        let key = query.lowercased()
        debounce?.cancel()
        guard !key.isEmpty, cache[key] == nil else { return }
        let work = DispatchWorkItem { [weak self] in self?.load(query, key: key) }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: work)
    }

    private func load(_ query: String, key: String) {
        guard let url = engine.suggestURL(query) else { return }
        task?.cancel()
        task = session.dataTask(with: url) { [weak self] data, _, _ in
            let list = data.flatMap(Self.parse) ?? []
            DispatchQueue.main.async {
                guard let self else { return }
                self.cache[key] = list
                if self.cache.count > 200 { self.cache.removeAll() }
                for s in list { if let url = s.image { self.loadImage(url, query: query) } }
                self.onResults?(query)
            }
        }
        task?.resume()
    }

    /// OpenSearch-style `[query, [item…], …]`, where an item is a string or, in Google's Safari
    /// feed, `[text, "", [types], {"zi": detail, "zs": image}]`.
    private static func parse(_ data: Data) -> [Suggestion]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [Any], json.count > 1,
              let items = json[1] as? [Any] else { return nil }
        return items.prefix(8).compactMap { item in
            if let text = item as? String { return Suggestion(text: text, detail: nil, image: nil) }
            guard let parts = item as? [Any], let text = parts.first as? String else { return nil }
            let extra = parts.count > 3 ? parts[3] as? [String: Any] : nil
            return Suggestion(text: text, detail: extra?["zi"] as? String,
                              image: (extra?["zs"] as? String).flatMap(URL.init(string:)))
        }
    }

    func image(_ url: URL) -> NSImage? { images[url] }

    private func loadImage(_ url: URL, query: String) {
        guard images[url] == nil else { return }
        session.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = NSImage(data: data) else { return }
            DispatchQueue.main.async {
                self?.images[url] = image
                if (self?.images.count ?? 0) > 100 { self?.images.removeAll() }
                self?.onResults?(query)
            }
        }.resume()
    }
}

// MARK: - Panel

/// The bar's window, on the switcher's glass.
final class CommandPanel: NSPanel {
    let field = NSTextField()
    var onClickRow: ((Int) -> Void)?

    private let glass = NSGlassEffectView()
    private let content = FlippedView()
    private let searchIcon = NSImageView()
    private let divider = NSView()
    private let highlight = NSView()
    private var rows: [CommandRow] = []
    private var selected = 0
    private var shownCount = 0

    private static let width: CGFloat = 680
    private static let fieldHeight: CGFloat = 58
    private static let rowHeight: CGFloat = 46
    private static let inset: CGFloat = 8

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width, height: Self.fieldHeight),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .popUpMenu
        hidesOnDeactivate = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        Glass.useSwitcherMaterial(glass, subdued: true)
        glass.cornerRadius = 20
        glass.contentView = content
        contentView = glass

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)
        searchIcon.symbolConfiguration = .init(pointSize: 17, weight: .medium)
        searchIcon.contentTintColor = .secondaryLabelColor
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 21, weight: .regular)
        field.placeholderString = "Search or Enter URL…"
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.cgColor
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 12
        [highlight, searchIcon, field, divider].forEach(content.addSubview)
    }

    /// In mirror mode the keyboard stays with Safari, so the panel never becomes key.
    private var allowsKey = true
    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }
    @objc(_hasActiveAppearance) func glassHasActiveAppearance() -> Bool { !Glass.simulateFallback }

    private var anchor = NSPoint.zero   // top centre

    func present(over frame: NSRect) {
        let width = min(Self.width, frame.width - 80)
        // Upper middle of the window, growing downwards as results come in.
        anchor = NSPoint(x: frame.midX, y: frame.maxY - max(90, frame.height * 0.2))
        setFrame(NSRect(x: anchor.x - width / 2, y: anchor.y - Self.fieldHeight, width: width, height: Self.fieldHeight),
                 display: false)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        glass.tintColor = NSColor.black.withAlphaComponent(dark ? 0.45 : 0.08)
        highlight.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.2 : 0.55).cgColor
        allowsKey = true
        field.isEditable = true
        field.isSelectable = true
        caret.isHidden = true
        layoutField()
        // Keystrokes go to the frontmost app, so tabby takes the keyboard while the bar is open
        // (as Spotlight does); closing the bar hands it back to Safari.
        NSApp.activate(ignoringOtherApps: true)
        makeKeyAndOrderFront(nil)
        makeFirstResponder(field)
    }

    /// Mirror mode: shows Safari's address field instead of editing its own.
    func presentMirror(over frame: NSRect) {
        allowsKey = false
        let width = min(Self.width, frame.width - 80)
        anchor = NSPoint(x: frame.midX, y: frame.maxY - max(90, frame.height * 0.2))
        setFrame(NSRect(x: anchor.x - width / 2, y: anchor.y - Self.fieldHeight, width: width, height: Self.fieldHeight),
                 display: false)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        glass.tintColor = NSColor.black.withAlphaComponent(dark ? 0.45 : 0.08)
        highlight.layer?.backgroundColor = NSColor.white.withAlphaComponent(dark ? 0.2 : 0.55).cgColor
        field.isEditable = false
        field.isSelectable = false
        layoutField()
        if caret.superview == nil {
            caret.wantsLayer = true
            caret.layer?.cornerRadius = 1
            content.addSubview(caret)
        }
        caret.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        orderFrontRegardless()
    }

    private let caret = NSView()

    /// Safari's text, with its inline completion selected, and a caret where Safari's is.
    func setMirrorText(_ text: String, selection: NSRange) {
        let font = field.font ?? .systemFont(ofSize: 21)
        let attributed = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let ns = text as NSString
        let sel = NSIntersectionRange(selection, NSRange(location: 0, length: ns.length))
        if sel.length > 0 {
            attributed.addAttribute(.backgroundColor, value: NSColor.selectedTextBackgroundColor, range: sel)
        }
        field.attributedStringValue = attributed
        // Caret at the start of the selection (the end of what was typed), hidden while a
        // completion is selected, as in a real field.
        // Without a selection the caret sits at the end (Safari reports 0 after arrowing).
        let caretAt = sel.length > 0 ? sel.location : ns.length
        let prefix = NSAttributedString(string: ns.substring(to: caretAt), attributes: [.font: font])
        let x = field.frame.minX + 2 + ceil(prefix.size().width)
        let h: CGFloat = 26
        caret.frame = NSRect(x: min(x, field.frame.maxX - 2), y: (Self.fieldHeight - h) / 2, width: 2, height: h)
        caret.isHidden = sel.length > 0
        caret.layer?.removeAllAnimations()
        let blink = CABasicAnimation(keyPath: "opacity")
        blink.fromValue = 1
        blink.toValue = 0
        blink.duration = 0.5
        blink.beginTime = CACurrentMediaTime() + 0.5
        blink.autoreverses = true
        blink.repeatCount = .infinity
        blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        caret.layer?.add(blink, forKey: "blink")
    }

    private func layoutField() {
        let w = frame.width
        searchIcon.frame = NSRect(x: 20, y: (Self.fieldHeight - 22) / 2, width: 22, height: 22)
        let h = field.intrinsicContentSize.height
        field.frame = NSRect(x: 52, y: (Self.fieldHeight - h) / 2, width: w - 72, height: h)
        divider.frame = NSRect(x: 0, y: Self.fieldHeight, width: w, height: 1)
    }

    private static let headerHeight: CGFloat = 26

    func show(_ all: [CommandBar.Result], selected: Int, maxHeight: CGFloat, icons: (CommandBar.Result) -> NSImage?) {
        // As many rows as fit; a header is never left last.
        var results: [CommandBar.Result] = []
        var used = Self.fieldHeight + 1 + 2 * Self.inset
        for r in all {
            let h = r.isHeader ? Self.headerHeight : Self.rowHeight
            if used + h > maxHeight { break }
            results.append(r)
            used += h
        }
        while results.last?.isHeader == true { results.removeLast() }
        while rows.count < results.count {
            let row = CommandRow()
            let index = rows.count
            row.onClick = { [weak self] in self?.onClickRow?(index) }
            rows.append(row)
            content.addSubview(row)
        }
        let w = frame.width
        var y = Self.fieldHeight + 1 + Self.inset
        for (i, row) in rows.enumerated() {
            guard i < results.count else { row.isHidden = true; continue }
            row.isHidden = false
            let h = results[i].isHeader ? Self.headerHeight : Self.rowHeight
            row.frame = NSRect(x: Self.inset, y: y, width: w - 2 * Self.inset, height: h)
            y += h
            row.configure(results[i], icon: results[i].isHeader ? nil : icons(results[i]))
        }
        shownCount = results.count
        divider.isHidden = results.isEmpty
        let height = results.isEmpty ? Self.fieldHeight : y + Self.inset
        setFrame(NSRect(x: frame.minX, y: anchor.y - height, width: w, height: height), display: true)
        select(selected)
    }

    func select(_ i: Int) {
        selected = i
        let visible = rows.prefix(shownCount)
        highlight.isHidden = !visible.indices.contains(i) || rows[i].isHeader
        guard visible.indices.contains(i), !rows[i].isHeader else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        highlight.frame = rows[i].frame
        CATransaction.commit()
        for (j, row) in visible.enumerated() { row.isSelected = j == i }
    }
}

/// One result: icon, title, optional detail, and "Switch to Tab" for open tabs.
final class CommandRow: NSView {
    var onClick: (() -> Void)?
    private(set) var isHeader = false
    var isSelected = false { didSet { accessory.textColor = isSelected ? .labelColor : .secondaryLabelColor } }

    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let accessory = NSTextField(labelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.wantsLayer = true
        icon.layer?.cornerRadius = 5
        icon.layer?.masksToBounds = true
        icon.symbolConfiguration = .init(pointSize: 15, weight: .medium)
        icon.contentTintColor = .secondaryLabelColor
        title.font = .systemFont(ofSize: 15, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        subtitle.font = .systemFont(ofSize: 12)
        subtitle.textColor = .secondaryLabelColor
        subtitle.lineBreakMode = .byTruncatingTail
        accessory.font = .systemFont(ofSize: 13, weight: .medium)
        accessory.textColor = .secondaryLabelColor
        accessory.alignment = .right
        [icon, title, subtitle, accessory].forEach(addSubview)
    }

    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }

    func configure(_ result: CommandBar.Result, icon image: NSImage?) {
        isHeader = result.isHeader
        icon.isHidden = isHeader
        icon.image = image
        // Section headers as in Safari's list: small, bold, secondary.
        title.font = isHeader ? .systemFont(ofSize: 12, weight: .semibold) : .systemFont(ofSize: 15, weight: .medium)
        title.textColor = isHeader ? .secondaryLabelColor : .labelColor
        title.stringValue = result.title
        subtitle.stringValue = result.subtitle ?? ""
        subtitle.isHidden = result.subtitle == nil
        accessory.stringValue = result.accessory.map { "\($0)  →" } ?? ""
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        if isHeader {
            title.frame = NSRect(x: 12, y: h - 19, width: bounds.width - 24, height: 16)
            return
        }
        icon.frame = NSRect(x: 12, y: (h - 22) / 2, width: 22, height: 22)
        let accessoryWidth: CGFloat = accessory.stringValue.isEmpty ? 0 : 130
        accessory.frame = NSRect(x: bounds.width - 12 - accessoryWidth, y: (h - 17) / 2, width: accessoryWidth, height: 17)
        let x: CGFloat = 46, w = bounds.width - x - 16 - accessoryWidth
        if subtitle.isHidden {
            title.frame = NSRect(x: x, y: (h - 19) / 2, width: w, height: 19)
        } else {
            title.frame = NSRect(x: x, y: 5, width: w, height: 19)
            subtitle.frame = NSRect(x: x, y: 25, width: w, height: 15)
        }
    }

    override func mouseUp(with event: NSEvent) { if !isHeader { onClick?() } }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
