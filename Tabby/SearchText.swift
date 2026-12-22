import Foundation

/// How well a word that's typed fits a tab, best first.
nonisolated enum MatchQuality: Int, Comparable {
    /// As typed, at the start of a word in the title or site.
    case start
    /// As typed, elsewhere in them or at the start of a word in the rest of the address; or the
    /// initials of words in the title (hn, Hacker News).
    case inside
    /// As typed, somewhere in the rest of the address, which can be any jumble of letters.
    case address
    // From here on it's a guess.
    /// The beginnings of several words (swfor, Swift Forums).
    case beginnings
    case typo
    /// Letters of one word, in order (ytb, YouTube).
    case skipping
    case twoTypos
    /// Initials from the middle of the title, which can be chance: New (York Times Breaking) News.
    case initialsInside

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
}

/// A tab's title and address, prepared for the search. Guesses go by the title and site only.
nonisolated struct SearchText: Sendable {
    private let title: String
    private let address: String
    /// How much of `address` is the site, and how much of that comes before its ending (com).
    private let siteLength: Int
    private let nameLength: Int
    private let titleWords: [Word]
    private let siteWords: [Word]

    struct Word: Sendable {
        var letters: [Character]
        /// Where a capital starts something new inside the word: YouTube, GitHub.
        var humps: [Int] = []
    }

    init(title: String, url: String) {
        self.title = Self.plain(title)
        titleWords = Self.words(in: title.prefix(500))

        let hasSite = url.hasPrefix("https://") || url.hasPrefix("http://")
        let text = Self.address(url)
        let site = hasSite ? text.prefix { !"/?#".contains($0) } : ""
        self.address = text
        siteLength = site.count
        let ending = site.lastIndex(of: ".").map { site[site.index(after: $0)...] }
        nameLength = ending?.allSatisfy(\.isLetter) == true ? site.count - ending!.count : site.count
        siteWords = Self.words(in: site)
    }

    /// An address as it's searched; a typed or pasted one becomes the same.
    static func address(_ text: some StringProtocol) -> String {
        var address = String(text.prefix(500))   // a page can be its own, endless address (data:)
        // Every address has these, so they'd match any "t" or "w".
        for start in ["https://", "http://", "www."] where address.hasPrefix(start) && address.count > start.count {
            address.removeFirst(start.count)
        }
        return plain(address.removingPercentEncoding ?? address)
    }

    /// Without case, accents or full-width forms, with straight apostrophes, and with every letter in
    /// one piece: places are found by comparing code points.
    static func plain(_ text: some StringProtocol) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .precomposedStringWithCanonicalMapping.replacing("’", with: "'")
    }

    private static func words(in text: Substring) -> [Word] {
        text.split { !$0.isLetter && !$0.isNumber }.map { word in
            let letters = Array(plain(word))
            var humps: [Int] = []
            var before: Character?
            for (i, letter) in word.enumerated() {
                if letter.isUppercase, before?.isLowercase == true { humps.append(i) }
                before = letter
            }
            // A few letters become two without their case; then the places don't fit.
            return Word(letters: letters, humps: letters.count == word.count ? humps : [])
        }
    }

    // MARK: As typed

    /// How `word`, which is `plain`, is in the text as typed, or as initials; nil if it isn't.
    func quality(of word: String) -> MatchQuality? {
        var best: MatchQuality?
        Self.eachPlace(of: word, in: title) { _, starts in
            best = starts ? .start : .inside
            return !starts
        }
        if best == .start { return best }
        Self.eachPlace(of: word, in: address) { place, starts in
            let place = address.distance(from: address.startIndex, to: place), inSite = place < siteLength
            // Half of all sites end in com, so that isn't a word anybody would look for.
            let quality: MatchQuality = place < nameLength && starts ? .start : inSite || starts ? .inside : .address
            best = min(best ?? quality, quality)
            return best != .start && (inSite || best != .inside)
        }
        guard best ?? .address > .inside else { return best }
        let letters = Array(word)
        return areInitials(letters) ? .inside : best ?? (areInitials(letters, anywhere: true) ? .initialsInside : nil)
    }

    /// Calls `found` with each place of `word` in `text`, and whether a word starts there, until it returns false.
    private static func eachPlace(of word: String, in text: String, _ found: (String.Index, Bool) -> Bool) {
        var rest = text.startIndex..<text.endIndex
        while let range = text.range(of: word, options: .literal, range: rest) {
            // The place can be inside a character: a joined emoji, or Hindi letters.
            let before = text[..<range.lowerBound].last
            let starts = !(before.map(isPartOfWord) ?? false) || !(word.first.map(isPartOfWord) ?? false)
            guard found(range.lowerBound, starts) else { return }
            rest = text.index(after: range.lowerBound)..<text.endIndex
        }
    }

    private static func isPartOfWord(_ letter: Character) -> Bool { letter.isLetter || letter.isNumber }

    /// Whether `typed` are the first letters of words in a row in the title. A hump can be one of
    /// them or not: both gpr and ghpr are GitHub Pull Requests. Unless `anywhere`, the words are the
    /// title's first or last ones, or a single one.
    private func areInitials(_ typed: [Character], anywhere: Bool = false) -> Bool {
        guard (2...10).contains(typed.count) else { return false }
        var first = 0
        func fits(_ next: Int, from word: Int) -> Bool {
            if next == typed.count { return anywhere || first == 0 || word == titleWords.count || word == first + 1 }
            guard word < titleWords.count, titleWords[word].letters.first == typed[next] else { return false }
            var next = next + 1
            if fits(next, from: word + 1) { return true }
            for hump in titleWords[word].humps where next < typed.count && titleWords[word].letters[hump] == typed[next] {
                next += 1
                if fits(next, from: word + 1) { return true }
            }
            return false
        }
        return titleWords.indices.contains { first = $0; return fits(0, from: $0) }
    }

    // MARK: Guesses

    /// How `word`, which is `plain`, may have been meant for the text; nil if it's too far off.
    func guess(_ word: String) -> MatchQuality? {
        let typed = word.filter(Self.isPartOfWord).map { $0 }   // wi-fi can be WiFi, too
        guard typed.count > 1, typed.count <= 40 else { return nil }
        if Self.areBeginnings(typed, of: titleWords) || Self.areBeginnings(typed, of: siteWords) { return .beginnings }
        let words = titleWords + siteWords
        // 2025 isn't a slip for 2024, and a short word is close to too many others.
        let slips = !typed.allSatisfy(\.isLetter) || typed.count < 4 ? 0 : typed.count < 8 ? 1 : 2
        let typos = slips == 0 ? nil : words.compactMap { Self.typos(in: typed, for: $0.letters, atMost: slips) }.min()
        if typos == 1 { return .typo }
        if words.contains(where: { Self.isSkipping(typed, in: $0) }) { return .skipping }
        return typos == nil ? nil : .twoTypos
    }

    /// Whether `typed` is made of the beginnings of `words`, in order. Words can be left out before
    /// a beginning of two letters or more; a single letter has to be the next word's.
    private static func areBeginnings(_ typed: [Character], of words: [Word]) -> Bool {
        let parts = words.flatMap { word in
            ([0] + word.humps).map { (letters: word.letters[$0...], isHump: $0 > 0) }
        }
        // How many letters can have been used up: by any word so far, and by the one just before.
        var used: Set<Int> = [], justUsed: Set<Int> = []
        for part in parts {
            var now: Set<Int> = []
            for start in used.union([0]) {
                let fitting = zip(typed[start...], part.letters).prefix { $0 == $1 }.count
                guard fitting > 0 else { continue }
                if start == 0 || justUsed.contains(start) { now.insert(start + 1) }
                if fitting > 1 { now.formUnion((start + 2)...(start + fitting)) }
            }
            if now.contains(typed.count) { return true }
            used.formUnion(now)
            justUsed = part.isHump ? justUsed.union(now) : now
        }
        return false
    }

    /// Whether `typed` is `word` with letters left out, though not the first.
    private static func isSkipping(_ typed: [Character], in word: Word) -> Bool {
        guard typed.count * 4 >= word.letters.count, typed.first == word.letters.first else { return false }
        var rest = typed[...]
        for letter in word.letters where letter == rest.first { rest.removeFirst() }
        return rest.isEmpty
    }

    /// The fewest slips that make `word`, or as much of it as has been typed, into `typed`: a letter
    /// too many, missing or wrong, or two the wrong way round. nil with more than `limit`.
    static func typos(in typed: [Character], for word: [Character], atMost limit: Int) -> Int? {
        // The first letter is hardly ever wrong, but can have changed places with the second.
        guard word.count > 3, typed.count > 1,
              typed[0] == word[0] || (typed[0] == word[1] && typed[1] == word[0]) else { return nil }
        let word = word.prefix(typed.count + limit)
        guard word.count >= typed.count - limit else { return nil }
        var beforeLast: [Int] = [], last = Array(0...word.count)
        for i in 1...typed.count {
            var row = [i]
            for j in 1...word.count {
                var slips = min(last[j] + 1, row[j - 1] + 1, last[j - 1] + (typed[i - 1] == word[j - 1] ? 0 : 1))
                if i > 1, j > 1, typed[i - 1] == word[j - 2], typed[i - 2] == word[j - 1] {
                    slips = min(slips, beforeLast[j - 2] + 1)
                }
                row.append(slips)
            }
            if row.min()! > limit { return nil }
            (beforeLast, last) = (last, row)
        }
        let fewest = last.min()!
        return fewest <= limit ? fewest : nil
    }
}
