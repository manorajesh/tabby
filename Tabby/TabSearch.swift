import Foundation

/// A tab as Safari names it, in its tab bar's order.
nonisolated struct OpenTab: Equatable, Sendable {
    let title: String
    let url: String
}

/// Every open tab of a window, for the switcher's search: the recent ones first, most recent first,
/// then the others in Safari's order. Held only while the search is up.
nonisolated struct TabSearch {
    private(set) var tabs: [TabInfo]
    /// The tab in front as the search began.
    let current: Int?
    /// What's searched for each tab: its title and address, as `plain` text.
    private let texts: [String]

    /// Without Safari's list (no Safari control, or no answer), only the `recent` tabs are searched.
    init(recent: [TabInfo], open: [OpenTab]? = nil) {
        tabs = open.map { Self.merge(recent: recent, open: $0) } ?? recent
        current = recent.first?.id
        texts = tabs.map { tab in
            var address = tab.url.prefix(500)   // a page can be its own, endless address (data:)
            // Every address has these, so they'd match any "t" or "w".
            for start in ["https://", "http://", "www."] where address.hasPrefix(start) { address.removeFirst(start.count) }
            return Self.plain(tab.title + "\n" + (address.removingPercentEncoding ?? String(address)))
        }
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

    /// The tabs whose title or address has every word of `query`, in any order; all of them without one.
    func matches(_ query: String) -> [TabInfo] {
        let words = Self.plain(query).split(whereSeparator: \.isWhitespace)
        return zip(tabs, texts).filter { _, text in words.allSatisfy(text.contains) }.map(\.0)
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

    /// Without case, accents or full-width forms.
    private static func plain(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }
}
