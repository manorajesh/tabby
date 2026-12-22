import AppKit
import Carbon.HIToolbox
import Testing
@testable import tabby

/// Which tabs a search has, and in what order.
struct TabSearchTests {
    private func tab(_ id: Int, _ title: String, _ url: String, at index: Int, icon: String? = nil) -> TabInfo {
        TabInfo(id: id, title: title, url: url, index: index, icon: icon)
    }

    private let open = [
        OpenTab(title: "Köln – Wikipedia", url: "https://de.wikipedia.org/wiki/K%C3%B6ln"),
        OpenTab(title: "Mail", url: "https://mail.example.com/"),
        OpenTab(title: "Swift Forums", url: "https://www.example.org/swift?q=1"),
        OpenTab(title: "Mail help", url: "https://help.example.net/mail"),
        OpenTab(title: "Radio", url: "https://radio.example.com/live"),
    ]

    @Test func recentFirstThenSafarisOrder() {
        let recent = [tab(7, "Radio", "https://radio.example.com/live", at: 4), tab(9, "Mail", "https://mail.example.com/", at: 1)]
        let search = TabSearch(recent: recent, open: open)
        #expect(search.tabs.map(\.index) == [4, 1, 0, 2, 3])
        #expect(search.tabs.map(\.id) == [7, 9, -1, -3, -4])
        #expect(search.current == 7)
        #expect(search.matches("") == search.tabs && search.matches("  ") == search.tabs)
        #expect(search.matches("mail").map(\.id) == [9, -4])
    }

    @Test(arguments: [
        ("koln", [0]), ("KÖLN", [0]), ("wikipedia köln", [0]), ("wiki/köln", [0]),
        ("swift example", [2]), ("example swift", [2]), ("ＳＷＩＦＴ", [2]), ("swift mail", []),
        // What every address starts with finds nothing by itself.
        ("https", []), ("www", []),
    ])
    func words(query: String, places: [Int]) {
        #expect(TabSearch(recent: [], open: open).matches(query).map(\.index) == places)
    }

    private func found(_ query: String, in titles: [String]) -> [String] {
        let pages = titles.enumerated().map { OpenTab(title: $1, url: "https://site\($0).example/") }
        return TabSearch(recent: [], open: pages).matches(query).map(\.title)
    }

    /// Typed badly, or hardly at all.
    @Test(arguments: [
        // Initials
        ("hn", "Hacker News"), ("yt", "YouTube"), ("gpr", "GitHub Pull Requests"), ("ghpr", "GitHub Pull Requests"),
        ("lotr", "The Lord of the Rings"),
        // Beginnings of words
        ("swfor", "Swift Forums"), ("hackernews", "Hacker News"), ("gitpull", "GitHub – Pull requests"), ("gopr", "Google Cloud Pricing"),
        // Slips
        ("gihtub", "GitHub"), ("igthub", "GitHub"), ("githib", "GitHub"), ("gitthub", "GitHub"), ("wikipdeia", "Wikipedia"),
        ("wikpe", "Wikipedia"), ("calandar", "Calendar"), ("resturant", "Restaurants nearby"), ("koeln", "Köln"),
        // Letters left out
        ("ytb", "YouTube"), ("wkpd", "Wikipedia"), ("cldr", "Calendar"),
        // Several words, in any order
        ("gihtub hn", "Hacker News on GitHub"), ("fourms swift", "Swift Forums"),
    ])
    func meant(query: String, title: String) {
        #expect(found(query, in: ["Weather", title, "Recipes"]) == [title])
    }

    @Test(arguments: ["zzz", "mial zzz", "come", "xylophone", "2025", "bail", "mb"])
    func tooFarOff(query: String) {
        #expect(found(query, in: ["Mail", "Budget 2024", "Main page", "Rail timetable"]).isEmpty)
    }

    /// The better a word fits, the earlier the tab comes; equally good ones stay in order.
    @Test func bestFirst() {
        #expect(found("art", in: ["Smart home", "Art museum", "Party", "Modern art"]) == ["Art museum", "Modern art", "Smart home", "Party"])
        let pages = [OpenTab(title: "A", url: "https://a.example/x9mailq"), OpenTab(title: "B", url: "https://b.example/mail"),
                     OpenTab(title: "C", url: "https://mail.example/")]
        #expect(TabSearch(recent: [], open: pages).matches("mail").map(\.title) == ["C", "B", "A"])
        #expect(found("calender", in: ["Calculator render", "Calendar"]) == ["Calendar"])
    }

    /// What's typed right finds only that.
    @Test func noGuessingWithoutNeed() {
        #expect(found("mail", in: ["Main page", "Mail", "Material", "Gmail"]) == ["Mail", "Gmail"])
        #expect(found("hn", in: ["Technology", "Hacker News", "Hidden"]) == ["Technology", "Hacker News"])
        // Letters that happen to be in an address are no reason not to guess.
        let pages = [OpenTab(title: "Video", url: "https://a.example/?id=x8ytb3"), OpenTab(title: "YouTube", url: "https://b.example/")]
        #expect(TabSearch(recent: [], open: pages).matches("ytb").map(\.title) == ["Video", "YouTube"])
    }

    /// Characters made of several, whole or in pieces, at the start of a title or not.
    @Test(arguments: [("र", "राजनीति"), ("र", "क्रिकेट समाचार"), ("💻", "👩‍💻 Dev blog"), ("ガイド", "東京ガイド"), ("보고서", "보고서.pdf")])
    func joinedCharacters(query: String, title: String) {
        #expect(found(query, in: [title]) == [title])
        #expect(found(query, in: [title.decomposedStringWithCanonicalMapping]).count == 1)
        #expect(found(query.decomposedStringWithCanonicalMapping, in: [title]).count == 1)
        let address = "https://a.example/" + title.decomposedStringWithCanonicalMapping.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!
        #expect(TabSearch(recent: [], open: [OpenTab(title: "", url: address)]).matches(query).count == 1)
    }

    @Test(arguments: [("what's", "What’s new"), ("what’s", "What's new"), ("l'equipe", "L’Équipe"), ("wi-fi", "WiFi settings"),
                      ("e-mail", "Email settings"), ("needle", String(repeating: "word ", count: 110) + "needle")])
    func punctuation(query: String, title: String) {
        #expect(found(query, in: ["Weather", title]) == [title])
    }

    /// A pasted address, or one typed as it's written.
    @Test func wholeAddresses() {
        let long = "https://www.example.com/" + String(repeating: "a/", count: 400)
        let pages = [OpenTab(title: "Video", url: "https://www.youtube.com/watch?v=abc"), OpenTab(title: "Köln", url: "https://de.wikipedia.org/wiki/K%C3%B6ln"),
                     OpenTab(title: "Long", url: long)]
        let search = TabSearch(recent: [], open: pages)
        for (typed, title) in [("https://www.youtube.com/watch?v=abc", "Video"), ("www.youtube.com", "Video"), ("vid https://youtube.com", "Video"),
                               ("https://de.wikipedia.org/wiki/K%C3%B6ln", "Köln"), (long, "Long")] {
            #expect(search.matches(typed).map(\.title) == [title], "\(typed.prefix(60))")
        }
    }

    // MARK: Other windows

    private func recent(_ id: Int, _ url: String, at index: Int) -> TabInfo { TabInfo(id: id, title: url, url: url, index: index) }

    /// Another window of the profile is known by its recent tabs; its tabs come last, each with its window.
    @Test func otherWindows() {
        let windows = [OpenWindow(id: 10, tabs: [OpenTab(title: "Mail", url: "https://mail.example")]),
                       OpenWindow(id: 11, tabs: [OpenTab(title: "Cats", url: "https://cats.example"), OpenTab(title: "Mail too", url: "https://two.example")]),
                       OpenWindow(id: 12, tabs: [OpenTab(title: "Another profile's mail", url: "https://work.example")])]
        let others = TabSearch.inOtherWindows(windows, known: [WindowState(id: 2, tabs: [recent(5, "https://two.example", at: 1)])])
        #expect(others.map(\.otherWindow) == [11, 11])
        #expect(others.map(\.id) == [5, -2] && others.map(\.index) == [1, 0])
        let search = TabSearch(recent: [recent(1, "https://mail.example", at: 0)], open: windows[0].tabs, others: others)
        #expect(search.matches("mail").map(\.title) == ["Mail", "Mail too"])
        #expect(search.matches("cats").first?.otherWindow == 11)
        #expect(search.matches("").count == 3)
        #expect(Set(search.tabs.map(\.id)).count == 3)
    }

    /// A Start Page has no address to switch to it by.
    @Test func withoutAnAddress() {
        let windows = [OpenWindow(id: 10, tabs: [OpenTab(title: "A", url: "https://a.example")]),
                       OpenWindow(id: 11, tabs: [OpenTab(title: "", url: ""), OpenTab(title: "B", url: "https://b.example")])]
        let known = WindowState(id: 2, tabs: [recent(5, "https://b.example", at: 1), TabInfo(id: 6, title: "", url: "", index: 0)])
        #expect(TabSearch.inOtherWindows(windows, known: [known]).map(\.title) == ["B"])
    }

    /// A pinned tab is in every window, and found once.
    @Test func pinnedTabs() {
        let pin = OpenTab(title: "Pinned", url: "https://pin.example")
        let windows = [OpenWindow(id: 10, tabs: [pin, OpenTab(title: "A", url: "https://a.example")]),
                       OpenWindow(id: 11, tabs: [pin, OpenTab(title: "B", url: "https://b.example")])]
        let others = TabSearch.inOtherWindows(windows, known: [WindowState(id: 2, tabs: [recent(5, "https://b.example", at: 1)])])
        #expect(others.map(\.title) == ["B"])
    }

    /// Safari doesn't say which windows are private, so one that could be is left out.
    @Test func windowsThatCannotBeToldApart() {
        let page = OpenTab(title: "Start", url: "https://start.example")
        let known = WindowState(id: 2, tabs: [recent(5, page.url, at: 0)])
        let front = OpenWindow(id: 10, tabs: [OpenTab(title: "Mail", url: "https://mail.example")])
        let twins = [front, OpenWindow(id: 11, tabs: [page]), OpenWindow(id: 12, tabs: [page, OpenTab(title: "Secret", url: "https://secret.example")])]
        #expect(TabSearch.inOtherWindows(twins, known: [known]).isEmpty)
        #expect(TabSearch.inOtherWindows([twins[1], front], known: [known]).isEmpty)
        // The known one is hidden, and another profile's has the same page.
        #expect(TabSearch.inOtherWindows([front, twins[2], OpenWindow(id: 11, tabs: [page], isShown: false)], known: [known]).isEmpty)
        #expect(TabSearch.inOtherWindows([front, OpenWindow(id: 11, tabs: [page], isShown: false)], known: [known]).isEmpty)
        #expect(TabSearch.inOtherWindows(Array(twins.prefix(2)), known: [WindowState(id: 2, tabs: known.tabs, isPrivate: true)]).isEmpty)
        #expect(TabSearch.inOtherWindows(Array(twins.prefix(2)), known: [WindowState(id: 2, tabs: [recent(5, "", at: 0)])]).isEmpty)
    }

    /// From a private window, only its own tabs are searched.
    @MainActor @Test func privateWindowsSearchThemselves() {
        let store = TabStore(states: [ProfileState(profile: "default", focusedWindowId: 1, focusedAt: 1, updatedAt: 1, windows: [
            WindowState(id: 1, tabs: [recent(1, "https://a.example", at: 0)]), WindowState(id: 2, tabs: [recent(2, "https://b.example", at: 0)]),
            WindowState(id: 3, tabs: [recent(3, "https://c.example", at: 0)], isPrivate: true)])])
        #expect(store.otherWindows(profile: "default", than: 1).map(\.id) == [2])
        #expect(store.otherWindows(profile: "default", than: 3).isEmpty)
    }

    /// Half of all sites end in com; and initials in the middle of a headline can be chance.
    @Test func whatIsHardlyMeant() {
        let pages = [OpenTab(title: "Flights", url: "https://www.flights.net/"), OpenTab(title: "Netflix", url: "https://www.netflix.com/"),
                     OpenTab(title: "Commits", url: "https://code.example/"), OpenTab(title: "Server", url: "http://127.0.0.1:8080/")]
        let search = TabSearch(recent: [], open: pages)
        #expect(search.matches("net").map(\.title) == ["Netflix", "Flights"])
        #expect(search.matches("com").map(\.title) == ["Commits", "Netflix"])
        #expect(search.matches("netflix.com").count == 1 && search.matches("8080").count == 1)
        let headline = "The New York Times - Breaking News, US News"
        #expect(found("ytb", in: [headline, "YouTube"]) == ["YouTube", headline])
        #expect(found("ytb", in: [headline]) == [headline])
    }

    /// Hundreds of tabs with long titles and addresses, on every key.
    @Test func quickEnough() {
        let pages = (0..<500).map { OpenTab(title: "Page \($0) " + String(repeating: "about SomeThing long ", count: 8),
                                           url: "https://site\($0).example.com/" + String(repeating: "a9f/", count: 90)) }
        let clock = ContinuousClock()
        var search = TabSearch(recent: [])
        let start = clock.measure { search = TabSearch(recent: [], open: pages) }
        let key = clock.measure { #expect(search.matches("smoething lnog").count == 500) }
        print("500 tabs: ready in \(start), a key takes \(key)")
        #expect(start < .seconds(1) && key < .seconds(1))
    }

    /// A recent tab that has moved, one whose title is new, and one that's gone.
    @Test func safariKnowsBest() {
        let recent = [tab(1, "Old title", "https://mail.example.com/", at: 1), tab(2, "Swift", "https://www.example.org/swift?q=1", at: 0),
                      tab(3, "Closed", "https://closed.example.com/", at: 3)]
        let tabs = TabSearch.merge(recent: recent, open: open)
        #expect(tabs.map(\.id) == [1, 2, -1, -4, -5])
        #expect(tabs[0].title == "Mail" && tabs[1].index == 2)
    }

    /// Two tabs with one address stay two, each at its own place.
    @Test func sameAddressTwice() {
        let twice = [OpenTab(title: "A", url: "https://a.example/"), OpenTab(title: "A", url: "https://a.example/")]
        let tabs = TabSearch.merge(recent: [tab(5, "A", "https://a.example/", at: 1)], open: twice)
        #expect(tabs.map(\.id) == [5, -1] && tabs.map(\.index) == [1, 0])
    }

    /// Without an address there'd be nothing to check when switching, unless the extension knows the tab.
    @Test func startPages() {
        let pages = [OpenTab(title: "Start Page", url: ""), OpenTab(title: "Start Page", url: "")]
        #expect(TabSearch.merge(recent: [tab(5, "", "", at: 1)], open: pages).map(\.id) == [5])
    }

    /// A site the extension may not read has no address or title in its report, only its place.
    @Test func unreadableSites() {
        let recent = [tab(5, "", "", at: 1), tab(6, "", "", at: 9), tab(7, "Radio", "https://radio.example.com/live", at: 4)]
        let search = TabSearch(recent: recent, open: open)
        #expect(search.tabs.map(\.id) == [5, 7, -1, -3, -4])
        #expect(search.tabs[0].title == "Mail" && search.tabs[0].url == "https://mail.example.com/")
        #expect(search.best(of: search.matches("mail")) == 1)   // the first is the tab in front
        // A tab that has moved to that place is known by its address, so the place is its own.
        let moved = [tab(5, "", "", at: 1), tab(8, "Mail", "https://mail.example.com/", at: 0)]
        #expect(TabSearch.merge(recent: moved, open: open).map(\.id) == [8, -1, -3, -4, -5])
    }

    @Test func symbolsAreSearchedToo() {
        let search = TabSearch(recent: [], open: [OpenTab(title: "x^2 integral", url: "https://math.example.com/")])
        #expect(search.matches("x^2").count == 1)
        #expect(search.matches("x^3").isEmpty)
    }

    @Test func iconsOfTheSameSite() {
        let recent = [tab(1, "Mail", "https://www.mail.example.com/", at: 9, icon: "letter"), tab(2, "Mail", "https://mail.example.com/", at: 1)]
        let tabs = TabSearch.merge(recent: recent, open: open + [OpenTab(title: "Sent", url: "https://mail.example.com/sent")])
        #expect(tabs.first { $0.title == "Sent" }?.icon == "letter")
        #expect(tabs.first { $0.title == "Radio" }?.icon == nil)
    }

    @Test func recentOnlyWithoutSafari() {
        let recent = [tab(1, "Mail", "https://mail.example.com/", at: 0), tab(2, "Radio", "", at: 1)]
        #expect(TabSearch(recent: recent).tabs == recent)
        #expect(TabSearch(recent: recent).matches("rad").map(\.id) == [2])
    }

    /// The tab in front is the last one anybody searches for, but it can be the only one.
    @Test func bestMatch() {
        let search = TabSearch(recent: [tab(9, "Mail", "https://mail.example.com/", at: 1)], open: open)
        #expect(search.best(of: search.matches("mail")) == 1)
        #expect(search.best(of: search.matches("mail example.com")) == 0)
        #expect(search.best(of: search.matches("radio")) == 0)
        #expect(search.best(of: []) == 0)
    }

    @Test func soundAndIconsStayCurrent() {
        var search = TabSearch(recent: [tab(9, "Mail", "https://mail.example.com/", at: 1)], open: open)
        var fresh = tab(9, "New", "https://new.example.com/", at: 3, icon: "letter")
        fresh.audible = true
        search.update(from: [fresh])
        #expect(search.tabs[0].audible == true && search.tabs[0].icon == "letter")
        #expect(search.tabs[0].title == "Mail" && search.tabs[0].index == 1)
        #expect(search.matches("mail").map(\.id) == [9, -4])
    }

    /// Safari's "missing value" for a tab without a title or address.
    @Test func missingValue() {
        #expect(SafariEvents.text(NSAppleEventDescriptor(typeCode: SafariEvents.code("msng"))) == "")
        #expect(SafariEvents.text(NSAppleEventDescriptor(string: "Köln")) == "Köln")
    }

    /// An address of megabytes (a data: page) doesn't slow the search down.
    @Test func endlessAddress() {
        let page = OpenTab(title: "Picture", url: "data:image/png;base64," + String(repeating: "A", count: 1_000_000) + "end")
        #expect(TabSearch(recent: [], open: [page]).matches("end").isEmpty)
        #expect(TabSearch(recent: [], open: [page]).matches("picture png").count == 1)
    }
}

/// The switcher keeps its cards' size, and one place for each while the user types.
@MainActor struct SearchLayoutTests {
    private let metrics = OverlayPanel.Metrics(user: 1)
    private let room = NSSize(width: 1392, height: 852)

    private func layout(total: Int, before: Int, in space: NSSize? = nil) -> SwitcherLayout {
        .search(metrics: metrics, total: total, before: before, in: space ?? room)
    }

    @Test func oneRowMore() {
        let before = metrics.grid(count: 5, in: room)
        let search = layout(total: 40, before: 5)
        #expect(search.rows == 2 && search.columns == before.columns && search.cardWidth == before.cardWidth)
        #expect(search.count == 10)
        #expect(layout(total: 5, before: 5).rows == 1)
        #expect(layout(total: 7, before: 2).columns == 5 && layout(total: 7, before: 2).count == 7)
        #expect(layout(total: 3, before: 2).columns == 3)
        #expect(layout(total: 40, before: 16).count == 16)
    }

    @Test(arguments: [2, 5, 9, 16], [NSSize(width: 1392, height: 852), NSSize(width: 700, height: 500), NSSize(width: 452, height: 252)])
    func fits(before: Int, space: NSSize) {
        let search = layout(total: 40, before: before, in: space)
        // As the switcher itself, it never shrinks its cards below a size to recognise them by.
        #expect(search.cardWidth == metrics.minCardWidth
            || (search.size.width <= space.width + 1 && search.size.height <= space.height + 1))
        #expect(search.count >= 1 && search.count <= OverlayPanel.Metrics.maxCards)
    }

    @Test func cardsKeepTheirPlaces() {
        let all = layout(total: 40, before: 5)
        for count in 0...all.count {
            var fewer = all
            fewer.count = count
            #expect(fewer.size == all.size)
            #expect(fewer.cardFrames == Array(all.cardFrames.prefix(count)))
        }
        #expect(all.cardFrames[0].minY >= all.fieldFrame.maxY)
        #expect(all.fieldFrame.contains(all.fieldTextFrame))
    }
}

/// Keys while searching.
@MainActor struct SearchKeyTests {
    private func layout(_ id: String) throws -> TISInputSource {
        let wanted = [kTISPropertyInputSourceID: id] as CFDictionary
        let found = TISCreateInputSourceList(wanted, true)?.takeRetainedValue() as? [TISInputSource]
        return try #require(found?.first)
    }

    @Test(arguments: [
        ("US", kVK_ANSI_Slash, 0), ("German", kVK_ANSI_7, shiftKey), ("French", kVK_ANSI_Period, shiftKey),
        ("Dvorak", kVK_ANSI_LeftBracket, 0), ("Spanish-ISO", kVK_ANSI_7, shiftKey),
    ])
    func slash(name: String, key: Int, modifiers: Int) throws {
        let found = try #require(KeyTap.key(typing: "/", on: layout("com.apple.keylayout." + name)))
        #expect(found.key == key && found.modifiers == modifiers)
    }

    /// W and M are the keys that say so, not where a US keyboard has them; C is too, with Command down.
    @Test(arguments: [
        ("US", kVK_ANSI_W, kVK_ANSI_M, kVK_ANSI_C), ("French", kVK_ANSI_Z, kVK_ANSI_Semicolon, kVK_ANSI_C),
        ("Dvorak", kVK_ANSI_Comma, kVK_ANSI_M, kVK_ANSI_I), ("DVORAK-QWERTYCMD", kVK_ANSI_Comma, kVK_ANSI_M, kVK_ANSI_C),
    ])
    func letters(name: String, w: Int, m: Int, c: Int) throws {
        let layout = try layout("com.apple.keylayout." + name)
        #expect(KeyTap.key(typing: "w", on: layout)?.key == w)
        #expect(KeyTap.key(typing: "m", on: layout)?.key == m)
        #expect(KeyTap.key(typing: "c", held: cmdKey, on: layout)?.key == c)
    }

    @Test func thereIsAlwaysASlash() { #expect(KeyTap.key(typing: "/") != nil) }

    /// Typed before Control is let go, a letter is that letter.
    @Test func controlIsLeftOut() throws {
        let press = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Space), keyDown: true))
        press.flags = .maskControl
        let event = SearchField.withoutControl(try #require(NSEvent(cgEvent: press)))
        #expect(!event.modifierFlags.contains(.control) && event.keyCode == UInt16(kVK_Space))
        #expect(event.characters == " ")
    }

    private func press(_ key: Int, _ characters: String, plain: String? = nil, _ flags: NSEvent.ModifierFlags = []) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
                                      context: nil, characters: characters, charactersIgnoringModifiers: plain ?? characters,
                                      isARepeat: false, keyCode: UInt16(key)))
    }

    /// A field that has never been on screen, and what it says was typed.
    private func field(editor: NSWindowDelegate? = nil) -> (field: SearchField, heard: () -> [String]) {
        let field = SearchField(level: .normal, behavior: [])
        var heard: [String] = []
        field.delegate = editor
        field.onType = { heard.append($0) }
        field.makeFirstResponder(field.contentView)
        return (field, { heard })
    }

    /// Control let go before the field had the keyboard: the first letter without it tells.
    @Test func controlLetGoUnseen() throws {
        let (field, heard) = field()
        field.sendEvent(try press(kVK_ANSI_A, "a", .control))
        field.sendEvent(try press(kVK_ANSI_B, "b"))
        field.sendEvent(try press(kVK_ANSI_A, "\u{1}", plain: "a", .control))   // to the beginning
        field.sendEvent(try press(kVK_ANSI_C, "c"))
        #expect(heard() == ["a", "ab", "cab"])
    }

    /// Stands in for an input method: what's typed stays marked.
    private final class Composing: NSTextView, NSWindowDelegate {
        func windowWillReturnFieldEditor(_ sender: NSWindow, to client: Any?) -> Any? { self }
        override func keyDown(with event: NSEvent) {
            let text = (hasMarkedText() ? (string as NSString).substring(with: markedRange()) : "") + (event.characters ?? "")
            setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0),
                          replacementRange: NSRange(location: NSNotFound, length: 0))
        }
    }

    @Test func composedTextCounts() throws {
        let editor = Composing()
        editor.isFieldEditor = true
        let (field, heard) = field(editor: editor)
        field.sendEvent(try press(kVK_ANSI_K, "か"))
        field.sendEvent(try press(kVK_ANSI_N, "な"))
        #expect(heard() == ["か", "かな"])
        #expect(editor.hasMarkedText())
    }

    /// An accent waiting for its letter leaves the matches as they are.
    @Test func accentsOnTheirOwn() throws {
        for accent in ["´", "~", "ˆ", "ˇ", "'"] {
            let editor = Composing()
            editor.isFieldEditor = true
            let (field, heard) = field(editor: editor)
            field.sendEvent(try press(kVK_ANSI_E, accent))
            #expect(heard().isEmpty, "\(accent)")
        }
        #expect(SearchField.hasLetter("か") && SearchField.hasLetter("ㄱ") && SearchField.hasLetter("é"))
    }

    /// Whatever the layout types without Command.
    @Test func editingKeys() throws {
        #expect(SearchField.editing(for: try press(kVK_ANSI_V, "v", plain: "м", .command)) == #selector(NSText.paste(_:)))
        #expect(SearchField.editing(for: try press(kVK_ANSI_A, "a", [.command, .capsLock])) == #selector(NSText.selectAll(_:)))
        #expect(SearchField.editing(for: try press(kVK_ANSI_V, "v", [.command, .option])) == nil)
        #expect(SearchField.editing(for: try press(kVK_ANSI_W, "w", .command)) == nil)
    }

    @Test func whatKeysDo() {
        func action(_ command: Selector) -> String { SearchField.action(for: command).map { "\($0)" } ?? "types" }
        #expect(action(#selector(NSResponder.moveDown(_:))).contains("down"))
        #expect(action(#selector(NSResponder.insertNewline(_:))) == "commit")
        #expect(action(#selector(NSResponder.cancelOperation(_:))) == "cancel")
        #expect(action(#selector(NSResponder.insertBacktab(_:))).contains("reverse: true"))
        #expect(action(#selector(NSResponder.deleteBackward(_:))) == "types")
    }
}
