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
    /// What's searched for each tab: its title and address.
    private let texts: [SearchText]

    /// Without Safari's list (no Safari control, or no answer), only the `recent` tabs are searched.
    init(recent: [TabInfo], open: [OpenTab]? = nil) {
        tabs = open.map { Self.merge(recent: recent, open: $0) } ?? recent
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
