import AppKit
import CryptoKit
import ImageIO

/// What tabby keeps of a profile's tabs once Safari quits, so that Control-Tab still knows the ones
/// used last when Safari opens them again: no addresses, only hashes of them that mean nothing
/// without this random salt. The extension compares them with the tabs that are back.
nonisolated struct RecentTabs: Codable, Equatable {
    static let limit = 16
    static let lifetime: TimeInterval = 7 * 24 * 3600

    /// When Safari quit, or if tabby wasn't there, when the profile last reported. In milliseconds,
    /// as the extension has them.
    var date: Double
    var salt: String
    /// Most recent first.
    var tabs: [String]

    /// The tabs of `state`'s windows, a private one's never: each window's latest first, starting
    /// with the window `focused`, then each one's second latest and so on, so every window gets its
    /// most recent ones back. nil if there are none.
    init?(of state: ProfileState, focused: Int?, salt: String = Self.newSalt()) {
        let windows = state.windows.filter { $0.id >= 0 && $0.isPrivate != true }
        let lists = (windows.filter { $0.id == focused } + windows.filter { $0.id != focused })
            .map { $0.tabs.map(\.url).filter { !$0.isEmpty } }
        let longest = lists.map(\.count).max() ?? 0
        let urls = (0..<longest).flatMap { rank in lists.compactMap { rank < $0.count ? $0[rank] : nil } }
        guard !urls.isEmpty else { return nil }
        date = state.updatedAt
        self.salt = salt
        tabs = urls.prefix(Self.limit).map { Self.hash($0, salt: salt) }
    }

    static func newSalt() -> String {
        SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    /// As background.js computes it.
    static func hash(_ url: String, salt: String) -> String {
        SHA256.hash(data: Data((salt + url).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    var isExpired: Bool { Date().timeIntervalSince1970 - date / 1000 > Self.lifetime }
}

/// Holds what the extension last wrote to the shared container: per-profile MRU lists and
/// decoded thumbnails, so the overlay never touches disk while a key is held.
final class TabStore {
    struct Context {
        let profile: String
        let windowId: Int
        var tabs: [TabInfo]
    }

    private(set) var profiles: [String: ProfileState] = [:]
    private var thumbs: [String: Picture] = [:]
    let favicons = FaviconCache()
    /// Opens the container's files; nil in tests, which hold their states in memory.
    private let vault: Vault?
    /// The extension's handler has no key to seal with (it has just started), or sealed
    /// something to another key: tabby sends its keys again.
    var onNeedKey: (() -> Void)?
    /// The keys the handler needs, for `SafariBridge.sendHello`.
    var handlerKeys: [String: String] { vault?.handlerKeys ?? [:] }

    /// Called on the main thread after state or thumbnails change.
    var onChange: (() -> Void)?

    init() {
        let vault = Vault.load()
        self.vault = vault
        favicons.vault = vault
        Self.bringForward(with: vault)
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        for name in [Shared.stateChangedNote, Shared.thumbsChangedNote, Shared.needKeyNote] {
            CFNotificationCenterAddObserver(center, observer, { _, observer, name, _, _ in
                guard let observer, let name else { return }
                let store = Unmanaged<TabStore>.fromOpaque(observer).takeUnretainedValue()
                let note = name.rawValue as String
                DispatchQueue.main.async {
                    switch note {
                    case Shared.stateChangedNote: store.reloadState()
                    case Shared.thumbsChangedNote: store.reloadThumbs()
                    default: store.onNeedKey?()
                    }
                }
            }, name as CFString, nil, .deliverImmediately)
        }
        // A new history size changes which thumbnails are needed; a new switcher size changes the
        // size they're decoded at. Wait for a slider to settle before redoing the work.
        settingsObservation = Settings.observe { [weak self] _ in
            self?.settingsWork?.cancel()
            // GCD, not a Task: main-actor tasks wait while a menu tracks, and the sliders are in one.
            let work = DispatchWorkItem {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // Pictures taken under the old settings go: all of them, or the ones showing text.
                    let kept = Settings.thumbnails ? Settings.hideThumbnailText : nil
                    if kept != self.thumbnailsKept {
                        self.deleteThumbnails()
                        self.thumbs.removeAll()
                    }
                    self.thumbnailsKept = kept
                    self.reloadThumbs()
                }
            }
            self?.settingsWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        // A display with more pixels needs larger pictures. This is also posted when nothing that
        // matters here has changed.
        screensObservation = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.decodeSize != .current else { return }
                self.reloadThumbs()
            }
        }
        favicons.onLoad = { [weak self] in self?.onChange?() }
        // Safari quit while tabby wasn't running.
        let start = Self.safariStart()
        if start == .infinity { deleteThumbnails() }
        readRecent()
        reloadState(since: start)
    }

    /// Whether the thumbnails on disk were taken with their text hidden; nil with thumbnails off.
    private var thumbnailsKept: Bool? = Settings.thumbnails ? Settings.hideThumbnailText : nil
    private var settingsWork: DispatchWorkItem?
    private var settingsObservation: NotificationCenter.ObservationToken?
    private var screensObservation: (any NSObjectProtocol)?

    /// A store holding `states`, without watching the shared container: for tests.
    init(states: [ProfileState], since start: Double = 0) {
        vault = nil
        update(states, since: start)
    }

    /// For tests: what the extension reports next, to a Safari that started at `start`.
    func update(_ states: [ProfileState], since start: Double = 0) {
        let current = states.map { Self.current($0, since: start) }
        take(Dictionary(current.map { ($0.profile, $0) }) { a, _ in a },
             ended: zip(states, current).filter { $0 != $1 }.map(\.0), since: start)
    }

    private func take(_ loaded: [String: ProfileState], ended: [ProfileState], since start: Double) {
        noteClosing(loaded, ended: ended, since: start)
        profiles = loaded
        noteFocus()
        checkRecent()
    }

    /// When the running Safari started, in the extension's milliseconds: a state from before that
    /// is another session's. Past everything if Safari isn't running; 0 if macOS doesn't say when.
    private static func safariStart() -> Double {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID)
        return running.isEmpty ? .infinity : SafariBridge.safariStart
    }

    /// `state` without its windows if it's from an earlier Safari session: those tabs are gone, and
    /// Safari gives their ids to others. What it says about the profile still holds.
    nonisolated static func current(_ state: ProfileState, since start: Double) -> ProfileState {
        guard state.updatedAt < start else { return state }
        var state = state
        state.windows = []
        return state
    }

    /// The window each profile last reported as focused, and when. Safari reports no focused
    /// window while another app is in front, and the window again only some 150 ms after Safari
    /// comes back: a Control-Tab in between still finds the window it was.
    private var lastFocused: [String: (window: Int, at: Double)] = [:]

    private func noteFocus() {
        for (id, state) in profiles where state.focusedWindowId >= 0 {
            lastFocused[id] = (state.focusedWindowId, state.focusedAt)
        }
        lastFocused = lastFocused.filter { id, focus in
            profiles[id]?.windows.contains { $0.id == focus.window } ?? false
        }
    }

    /// Whether the extension has ever reported. It has even if Safari reopened a moment ago and no
    /// profile has any windows yet: the extension isn't missing, its first report is on the way.
    var hasState: Bool { !profiles.isEmpty }

    // MARK: Loading

    /// While Safari runs, what the extension reports is this session's, whatever the clock says:
    /// dates are compared only as tabby opens, for a Safari that quit without it.
    func reloadState() { reloadState(since: Self.safariStart() == .infinity ? .infinity : 0) }

    private func reloadState(since start: Double) {
        guard let dir = Shared.stateDir, let vault,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        var wrongKey = false
        let (loaded, ended, last) = Self.states(in: files, vault: vault, since: start) { wrongKey = true }
        if wrongKey {
            log.error("a state file was sealed to another key")
            onNeedKey?()
        }
        for profile in ended { deleteThumbnails(of: profile) }
        take(loaded, ended: last, since: start)
        favicons.load(for: loaded.values.flatMap { $0.windows.flatMap(\.tabs) })
        reloadThumbs()
    }

    /// Reads the profiles' state files. One from before the running Safari started is emptied of
    /// its windows, on disk too, so no list of tabs outlives its session; those profiles are in
    /// `ended`, and what they were in `last`. The rest of the file stays: profiles keep their names
    /// and shortcuts by it.
    static func states(in files: [URL], vault: Vault, since start: Double,
                       unopenable: (() -> Void)? = nil)
        -> (states: [String: ProfileState], ended: [String], last: [ProfileState]) {
        var states: [String: ProfileState] = [:], ended: [String] = [], last: [ProfileState] = []
        for file in files where file.pathExtension == "json" {
            guard let data = vault.read(file, old: true, unopenable: unopenable),
                  let read = try? JSONDecoder().decode(ProfileState.self, from: data) else { continue }
            let state = current(read, since: start)
            states[state.profile] = state
            guard state != read else { continue }
            ended.append(state.profile)
            last.append(read)
            guard let sealed = (try? JSONEncoder().encode(state)).flatMap({ vault.seal($0, for: file) }) else { continue }
            do { try sealed.write(to: file, options: .atomic) } catch {
                log.error("ended session: \(error.localizedDescription, privacy: .public)")
            }
        }
        return (states, ended, last)
    }

    // MARK: The last session's tabs

    /// Each profile's tabs when Safari last quit, until the profile's extension has them again.
    private(set) var recent: [String: RecentTabs] = [:]
    /// Quitting, Safari may close tabs and windows before it's gone, and the extension reports
    /// fewer and fewer: this is what there was before they began to go.
    private var closing: [String: (tabs: RecentTabs, at: Date)] = [:]
    private static let quitTime: TimeInterval = 10
    /// A profile whose tabs are in `recent` has reported: its extension is there to be told.
    var onRecentWanted: (() -> Void)?

    /// Notes the tabs of any profile that now has fewer, and keeps them once Safari has quit (or
    /// had, in a session that ended without tabby).
    private func noteClosing(_ loaded: [String: ProfileState], ended: [ProfileState], since start: Double) {
        let ended = Dictionary(ended.map { ($0.profile, $0) }) { a, _ in a }
        let count = { (state: ProfileState) in state.windows.reduce(0) { $0 + $1.tabs.count } }
        closing = closing.filter { -$0.value.at.timeIntervalSinceNow < Self.quitTime }
        for (id, state) in loaded {
            if closing[id] == nil,
               let before = [profiles[id], ended[id]].compactMap({ $0 }).max(by: { count($0) < count($1) }),
               count(before) > count(state),
               var tabs = RecentTabs(of: before, focused: lastFocused[id]?.window ?? before.focusedWindowId) {
                // Tabs that were open until now are as recent as now, however long ago they changed.
                if hasReported(id) { tabs.date = Date().timeIntervalSince1970 * 1000 }
                closing[id] = (tabs, Date())
            }
            if start == .infinity || ended[id] != nil, let tabs = closing[id]?.tabs { keepRecent(tabs, of: id) }
        }
    }

    private func recentFile(_ profile: String) -> URL? {
        Shared.recentDir?.appending(path: profile + ".json", directoryHint: .notDirectory)
    }

    private func keepRecent(_ tabs: RecentTabs, of profile: String) {
        guard recent[profile] != tabs else { return }
        recent[profile] = tabs
        guard let vault, let file = recentFile(profile), let data = try? JSONEncoder().encode(tabs) else { return }
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        do { try vault.seal(data, for: file)?.write(to: file, options: .atomic) } catch {
            log.error("recent tabs: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func forgetRecent(_ profile: String) {
        recent[profile] = nil
        guard vault != nil, let file = recentFile(profile) else { return }
        try? FileManager.default.removeItem(at: file)
    }

    private func readRecent() {
        guard let vault, let dir = Shared.recentDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let data = vault.read(file), let tabs = try? JSONDecoder().decode(RecentTabs.self, from: data) else { continue }
            recent[file.deletingPathExtension().lastPathComponent] = tabs
        }
    }

    /// Whether a profile has windows in this Safari session: a state from an earlier one is emptied.
    private func hasReported(_ profile: String) -> Bool { profiles[profile]?.windows.isEmpty == false }

    private func checkRecent() {
        for id in recent.keys where profiles[id] == nil { forgetRecent(id) }
        forgetExpired()
        if recent.keys.contains(where: hasReported) { onRecentWanted?() }
    }

    private func forgetExpired() {
        for (id, tabs) in recent where tabs.isExpired { forgetRecent(id) }
    }

    /// For a hello about to go out. A profile that hasn't reported may have no page yet to hear it,
    /// so its tabs go with the next one too. One that has is listening: tabby forgets its tabs now.
    func recentForHello() -> [String: [String: Any]] {
        // Safari may have been closed for days, in which nothing was checked.
        forgetExpired()
        let all = recent
        for id in all.keys where hasReported(id) { forgetRecent(id) }
        return all.mapValues { ["salt": $0.salt, "tabs": $0.tabs] }
    }

    /// Safari has quit: no picture of a page and no list of tabs outlives its session, only the
    /// hashes in `recent`.
    func forgetSession() {
        deleteThumbnails()
        thumbs.removeAll()
        // Whether or not macOS still lists Safari as running.
        reloadState(since: .infinity)
    }

    /// Deletes one profile's thumbnails, or all of them.
    private func deleteThumbnails(of profile: String? = nil) {
        guard let dir = Shared.thumbsDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where profile.map({ file.lastPathComponent.hasPrefix($0 + "_") }) ?? true {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Whether a profile's extension running in this Safari session is from another version of
    /// tabby: Safari keeps the old one until it reopens.
    func hasExtension(otherThan version: String, since start: Double) -> Bool {
        start > 0 && profiles.values.contains { $0.updatedAt >= start && $0.version != version }
    }

    /// Once, coming from 1.11: its thumbnails go (they show the page's text, larger than cards
    /// need), and its icons, which were the sites' own files, are drawn again as tabby's PNGs.
    /// State files are brought forward as they're read. After this, a file that isn't sealed
    /// under its own name is deleted wherever it's found.
    private static func bringForward(with vault: Vault) {
        let done = "containerSealedByName"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        UserDefaults.standard.set(true, forKey: done)
        let fm = FileManager.default
        if let thumbs = Shared.thumbsDir { try? fm.removeItem(at: thumbs) }
        let dirs = [Shared.iconsDir, Shared.iconsDir?.appending(path: "private", directoryHint: .isDirectory)].compactMap { $0 }
        for dir in dirs {
            let files = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
            for file in files where (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                guard let data = try? Data(contentsOf: file), !Sealed.isSealed(data) else { continue }
                if let icon = try? Sealed.openOld(data, with: vault.key), let png = IconImage.png(from: icon),
                   let sealed = vault.seal(png, for: file), (try? sealed.write(to: file, options: .atomic)) != nil { continue }
                try? fm.removeItem(at: file)
            }
        }
    }

    /// Whether the extension has ever sent a tab preview, which needs website access.
    static var hasReceivedPreview: Bool { UserDefaults.standard.bool(forKey: previewKey) }
    private static let previewKey = "hasReceivedPreview"

    /// The window of each profile whose pictures are held: the last focused one, or the only one.
    /// Every window of every profile would hold several times the pictures the switcher shows;
    /// another window's are read when it's focused, well before a Control-Tab in most cases.
    var picturedWindows: [(profile: String, window: WindowState)] {
        profiles.values.compactMap { state in
            // Safari reports tabs it loads ahead of time in no window (id -1).
            let windows = state.windows.filter { $0.id >= 0 }
            let window = windows.count == 1 ? windows[0] : windows.first { $0.id == lastFocused[state.profile]?.window }
            return window.map { (state.profile, $0) }
        }
    }

    /// Decodes new or changed thumbnails for the top tabs of the windows in `picturedWindows`; the
    /// rest are dropped once those are in, so no card is left without its picture in between.
    func reloadThumbs() {
        var wanted = Set<String>()
        for (profile, window) in picturedWindows where Settings.thumbnails {
            for tab in window.tabs.prefix(Settings.historySize) {
                wanted.insert(Shared.thumbName(profile: profile, tabID: tab.id))
            }
        }
        wantedThumbs = wanted
        if wanted.isEmpty { thumbs.removeAll() }
        onChange?()

        // Checking files and decoding happen off the main thread, so a thumbnail arriving while
        // the switcher is up never holds up a frame.
        guard let dir = Shared.thumbsDir else { return }
        let known = thumbs
        let size = DecodeSize.current
        decodeSize = size
        let names = wanted
        guard let vault, !names.isEmpty else { return }
        decodeQueue.async { [weak self] in
            var changes: [String: Picture?] = [:]
            for name in names {
                let url = dir.appending(path: name)
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                else { changes[name] = .some(nil); continue }
                if known[name]?.isCurrent(date: date, size: size) == true { continue }
                // Each picture's working memory goes before the next one is read.
                let image = autoreleasepool { Self.decode(url, size: size, vault: vault).flatMap(Thumbnail.init) }
                if let image { changes[name] = Picture(date: date, size: size, image: image) }
            }
            DispatchQueue.main.async { self?.apply(changes, for: names, size: size) }
        }
    }

    nonisolated struct DecodeSize: Equatable {
        let target: CGSize
        let backing: CGFloat

        /// What the switcher needs now: its size setting, on the sharpest display.
        @MainActor static var current: DecodeSize {
            DecodeSize(target: OverlayPanel.Metrics.current.maxThumbSize,
                       backing: NSScreen.screens.map(\.backingScaleFactor).max() ?? 2)
        }
    }

    /// A decoded thumbnail, the date of its file and the size it was decoded for.
    nonisolated struct Picture {
        let date: Date
        let size: DecodeSize
        let image: Thumbnail

        /// Whether this is what decoding a file of `date` for `size` would give again.
        func isCurrent(date: Date, size: DecodeSize) -> Bool { self.date >= date && self.size == size }
    }

    private let decodeQueue = DispatchQueue(label: "dev.mano.tabby.thumbs", qos: .userInitiated)
    private var wantedThumbs = Set<String>()
    private var decodeSize: DecodeSize?

    /// Takes decoded thumbnails that are still wanted and newer than what's held, then lets go of
    /// the ones not among `names`, unless other ones have been asked for since.
    private func apply(_ changes: [String: Picture?], for names: Set<String>, size: DecodeSize) {
        guard size == decodeSize else { return } // decoded for a switcher size that has since changed
        var changed = false
        defer { if names == wantedThumbs { thumbs = thumbs.filter { names.contains($0.key) } } }
        for (name, change) in changes where wantedThumbs.contains(name) {
            guard let change else {
                if thumbs.removeValue(forKey: name) != nil { changed = true }
                continue
            }
            if thumbs[name]?.isCurrent(date: change.date, size: size) == true { continue }
            thumbs[name] = change
            changed = true
        }
        guard changed else { return }
        if !thumbs.isEmpty, !Self.hasReceivedPreview {
            UserDefaults.standard.set(true, forKey: Self.previewKey)
        }
        onChange?()
    }

    /// Decodes a thumbnail at exactly the pixel size the overlay draws it (aspect-fill), using
    /// ImageIO's high-quality downscaler: sharp on screen, and no larger in memory than needed.
    nonisolated private static func decode(_ url: URL, size: DecodeSize, vault: Vault) -> CGImage? {
        // The handler writes JPEGs, and nothing else is given to the decoder.
        guard let data = vault.read(url), IconImage.isJPEG(data),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceTypeIdentifierHint: "public.jpeg"] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? CGFloat, let h = props[kCGImagePropertyPixelHeight] as? CGFloat,
              w > 0, h > 0
        else { return nil }
        let fill = max(size.target.width * size.backing / w, size.target.height * size.backing / h)
        guard fill < 1 else {
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: Int((max(w, h) * fill).rounded(.up)),
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    func thumbnail(profile: String, tabID: Int) -> Thumbnail? {
        thumbs[Shared.thumbName(profile: profile, tabID: tabID)]?.image
    }

    // MARK: Lookup

    /// The MRU list for the Safari window the user is looking at. Safari's window title is the
    /// active tab's title, after the profile's name once there are profiles ("me — Page"), which
    /// disambiguates windows and profiles; focus order is the fallback.
    func context(windowTitle: String?) -> Context? {
        var candidates: [(state: ProfileState, window: WindowState)] = []
        for state in profiles.values {
            // Safari reports tabs it loads ahead of time in no window (id -1).
            for window in state.windows where window.id >= 0 && !window.tabs.isEmpty { candidates.append((state, window)) }
        }
        func focusRank(_ c: (state: ProfileState, window: WindowState)) -> Double {
            guard let focus = lastFocused[c.state.profile], focus.window == c.window.id else { return -1 }
            return focus.at
        }
        candidates.sort { focusRank($0) > focusRank($1) }

        if let title = windowTitle, !title.isEmpty {
            // The longest tab title that fits: "B" also ends the window title "me — A — B".
            var match: (state: ProfileState, window: WindowState)?
            for c in candidates {
                let tab = c.window.tabs[0].title
                guard tab == title || (!tab.isEmpty && title.hasSuffix(" — " + tab)) else { continue }
                if match == nil || tab.count > match!.window.tabs[0].title.count { match = c }
            }
            if let match {
                return Context(profile: match.state.profile, windowId: match.window.id, tabs: match.window.tabs)
            }
        }
        guard let best = candidates.first, focusRank(best) >= 0 else { return nil }
        return Context(profile: best.state.profile, windowId: best.window.id, tabs: best.window.tabs)
    }

    /// The tabs the extension last reported for one window, most recent first.
    func tabs(profile: String, windowId: Int) -> [TabInfo]? {
        profiles[profile]?.windows.first(where: { $0.id == windowId })?.tabs
    }

    /// The profile's other windows, for a search; none from a private window, and no private ones.
    func otherWindows(profile: String, than windowId: Int) -> [WindowState] {
        guard let windows = profiles[profile]?.windows, let front = windows.first(where: { $0.id == windowId }),
              front.isPrivate != true else { return [] }
        return windows.filter { $0.id != windowId && $0.isPrivate != true }
    }

    /// Optimistically drops a tab closed from the switcher, until the extension's update arrives.
    func markClosed(profile: String, windowId: Int, tabID: Int) {
        guard var state = profiles[profile],
              let w = state.windows.firstIndex(where: { $0.id == windowId }),
              let t = state.windows[w].tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let index = state.windows[w].tabs.remove(at: t).index
        for i in state.windows[w].tabs.indices where state.windows[w].tabs[i].index > index {
            state.windows[w].tabs[i].index -= 1
        }
        profiles[profile] = state
    }

    /// Optimistically records a tab muted or unmuted from the switcher.
    func markMuted(profile: String, windowId: Int, tabID: Int, muted: Bool) {
        guard var state = profiles[profile],
              let w = state.windows.firstIndex(where: { $0.id == windowId }),
              let t = state.windows[w].tabs.firstIndex(where: { $0.id == tabID }) else { return }
        state.windows[w].tabs[t].muted = muted
        profiles[profile] = state
    }

    /// Optimistically moves a tab to the front so a quick second Control-Tab goes back again,
    /// even before the extension's update arrives.
    func markActivated(profile: String, windowId: Int, tabID: Int) {
        guard var state = profiles[profile],
              let w = state.windows.firstIndex(where: { $0.id == windowId }),
              let t = state.windows[w].tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = state.windows[w].tabs.remove(at: t)
        state.windows[w].tabs.insert(tab, at: 0)
        profiles[profile] = state
    }
}

/// Favicons the extension fetched inside Safari and left in the shared container. tabby itself
/// never fetches anything from the sites you visit.
final class FaviconCache {
    private var images: [String: NSImage] = [:]
    private var wanted = Set<String>()
    private var loading = Set<String>()
    var vault: Vault?
    private let queue = DispatchQueue(label: "dev.mano.tabby.icons", qos: .userInitiated)
    /// Called on the main thread when newly read icons are in.
    var onLoad: (() -> Void)?

    init() {
        // Earlier versions fetched icons themselves and kept them in ~/Library/Caches.
        let old = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: Shared.appBundleID, directoryHint: .isDirectory)
        for name in ["icons", "favicons"] {
            try? FileManager.default.removeItem(at: old.appending(path: name, directoryHint: .isDirectory))
        }
    }

    func image(for tab: TabInfo) -> NSImage? {
        tab.icon.flatMap { images[$0] }
    }

    /// Loads the icons these tabs use and forgets the rest (such as a closed private window's).
    /// Files are read off the main thread.
    func load(for tabs: [TabInfo]) {
        let names = Set(tabs.compactMap(\.icon))
        wanted = names
        images = images.filter { names.contains($0.key) }
        guard let dir = Shared.iconsDir else { return }
        let missing = names.filter { images[$0] == nil && !loading.contains($0) }
        guard !missing.isEmpty else { return }
        guard let vault else { return }
        loading.formUnion(missing)
        queue.async { [weak self] in
            var loaded: [String: NSImage] = [:]
            for name in missing {
                // The handler writes PNGs it drew itself, and nothing else is given to the decoder.
                if let data = vault.read(dir.appending(path: name)), IconImage.isPNG(data),
                   let image = NSImage(data: data), image.isValid { loaded[name] = image }
            }
            DispatchQueue.main.async { self?.finish(missing, loaded: loaded) }
        }
    }

    private func finish(_ names: Set<String>, loaded: [String: NSImage]) {
        loading.subtract(names)
        var added = false
        for (name, image) in loaded where wanted.contains(name) {
            images[name] = image
            added = true
        }
        if added { onLoad?() }
    }
}
