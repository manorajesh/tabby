import Foundation

/// A tab as Safari names it, in its tab bar's order.
nonisolated struct OpenTab: Equatable, Sendable {
    let title: String
    let url: String
}

/// A Safari window with all its tabs, by Safari's own id.
nonisolated struct OpenWindow: Equatable, Sendable {
    let id: Int
    let tabs: [OpenTab]
    /// On screen or in the Dock, not hidden.
    var isShown = true
}

/// Every open tab of a window, for the switcher's search: the recent ones first, most recent first,
/// then the others in Safari's order, then those of the profile's other windows. Held only while the
/// search is up.
nonisolated struct TabSearch {
    private(set) var tabs: [TabInfo]
    /// The tab in front as the search began.
    let current: Int?
    /// What's searched for each tab: its title and address.
    private let texts: [SearchText]

    /// Without Safari's list (no Safari control, or no answer), only the `recent` tabs are searched.
    /// `others` are the tabs of other windows (see `inOtherWindows`).
    init(recent: [TabInfo], open: [OpenTab]? = nil, others: [TabInfo] = []) {
        tabs = (open.map { Self.merge(recent: recent, open: $0) } ?? recent) + others
        current = recent.first?.id
        texts = tabs.map { SearchText(title: $0.title, url: $0.url) }
    }

    /// Safari's titles and addresses are the latest, and its list has every tab, but no ids or
    /// icons: a recent tab is found in it by its place and address, or by its address alone if it
    /// has moved. One the extension may not read has neither address nor title, only its place.
    /// Recent tabs that Safari no longer has are left out. The others get ids below zero,
    /// which stand for their place, and the icon of a recent tab on the same site. One that has no
    /// address is left out too: there would be nothing to check when switching to it.
    static func merge(recent: [TabInfo], open: [OpenTab]) -> [TabInfo] {
        var places = [Int?](repeating: nil, count: recent.count)
        var taken = Set<Int>()
        func place(_ find: (TabInfo) -> Int?) {
            for (i, tab) in recent.enumerated() where places[i] == nil {
                guard let place = find(tab), taken.insert(place).inserted else { continue }
                places[i] = place
            }
        }
        place { tab in open.indices.contains(tab.index) && open[tab.index].url == tab.url ? tab.index : nil }
        place { tab in tab.url.isEmpty ? nil : open.indices.first { !taken.contains($0) && open[$0].url == tab.url } }
        place { tab in tab.url.isEmpty && tab.title.isEmpty && open.indices.contains(tab.index) ? tab.index : nil }

        var icons: [String: String] = [:]
        for tab in recent {
            if let icon = tab.icon, let site = Settings.site(of: tab.url), icons[site] == nil { icons[site] = icon }
        }
        let known = zip(recent, places).compactMap { tab, place in
            place.map { place in
                var tab = tab
                (tab.title, tab.url, tab.index) = (open[place].title, open[place].url, place)
                return tab
            }
        }
        return known + open.indices.filter { !taken.contains($0) && !open[$0].url.isEmpty }.map { place in
            TabInfo(id: -1 - place, title: open[place].title, url: open[place].url, index: place,
                    icon: Settings.site(of: open[place].url).flatMap { icons[$0] })
        }
    }

    /// The tabs of the `windows` behind the first one that are the profile's `known` ones. Safari
    /// doesn't say whose a window is, nor whether it's private: it's taken for the known one whose
    /// recent tabs it has, each in its place. Not if two could be the same one: the other may be private.
    /// Hidden windows count for that, though their tabs aren't searched.
    static func inOtherWindows(_ windows: [OpenWindow], known: [WindowState]) -> [TabInfo] {
        var found: [Int: WindowState] = [:]
        for state in known {
            let recent = state.tabs.filter { !$0.url.isEmpty }
            guard state.isPrivate != true, !recent.isEmpty else { continue }
            let same = windows.indices.filter { i in
                recent.allSatisfy { windows[i].tabs.indices.contains($0.index) && windows[i].tabs[$0.index].url == $0.url }
            }
            guard same.count == 1, same[0] > 0, windows[same[0]].isShown, found[same[0]] == nil else { continue }
            found[same[0]] = state
        }
        var ids = -1 - (windows.first?.tabs.count ?? 0)   // below those of the window in front
        return windows.indices.flatMap { i -> [TabInfo] in
            guard let state = found[i] else { return [] }
            // Pinned tabs are at the start of every window: found once is enough.
            let shared = zip(windows[0].tabs, windows[i].tabs).prefix { $0 == $1 }.count
            return merge(recent: state.tabs, open: windows[i].tabs).filter { $0.index >= shared && !$0.url.isEmpty }.map { tab in
                var tab = tab
                tab.otherWindow = windows[i].id
                if tab.id < 0 { tab.id = ids; ids -= 1 }
                return tab
            }
        }
    }

    /// The tabs that have every word of `query` in their title or address, in any order: those it
    /// fits best first, equally good ones in the order of `tabs`; all of them without a word.
    /// If none has the words as typed, other than somewhere in the rest of an address, those they may
    /// have been meant for count too.
    func matches(_ query: String) -> [TabInfo] {
        let words = query.split(whereSeparator: \.isWhitespace).map { SearchText.address($0) }.filter { !$0.isEmpty }
        guard !words.isEmpty else { return tabs }
        /// A tab is as good as the word that fits it worst.
        func rank(_ quality: (SearchText, String) -> MatchQuality?) -> [(place: Int, quality: MatchQuality)] {
            texts.enumerated().compactMap { place, text in
                var worst = MatchQuality.start
                for word in words {
                    guard let quality = quality(text, word) else { return nil }
                    worst = max(worst, quality)
                }
                return (place, worst)
            }
        }
        var found = rank { $0.quality(of: $1) }
        if !found.contains(where: { $0.quality <= .inside }) {
            found = rank { $0.quality(of: $1) ?? $0.guess($1) }
        }
        return found.sorted { ($0.quality, $0.place) < ($1.quality, $1.place) }.map { tabs[$0.place] }
    }

    /// The match selected while typing: the first one, but not the tab in front if there's another.
    func best(of matches: [TabInfo]) -> Int { matches.firstIndex { $0.id != current } ?? 0 }

    /// Takes the sound and icons of `fresh` tabs. Order, titles and addresses stay as they were.
    mutating func update(from fresh: [TabInfo]) {
        let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for i in tabs.indices {
            guard let tab = byID[tabs[i].id] else { continue }
            (tabs[i].icon, tabs[i].audible, tabs[i].muted) = (tab.icon, tab.audible, tab.muted)
        }
    }
}
