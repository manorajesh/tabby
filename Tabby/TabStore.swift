import AppKit
import ImageIO

/// Holds what the extension last wrote to the shared container: per-profile MRU lists and
/// decoded thumbnails, so the overlay never touches disk while a key is held.
final class TabStore {
    struct Context {
        let profile: String
        let windowId: Int
        var tabs: [TabInfo]
    }

    private(set) var profiles: [String: ProfileState] = [:]
    private var thumbs: [String: (date: Date, image: Thumbnail)] = [:]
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
                    if kept != self.thumbnailsKept { self.deleteThumbnails() }
                    self.thumbnailsKept = kept
                    self.thumbs.removeAll()
                    self.reloadThumbs()
                }
            }
            self?.settingsWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        favicons.onLoad = { [weak self] in self?.onChange?() }
        reloadState()
    }

    /// Whether the thumbnails on disk were taken with their text hidden; nil with thumbnails off.
    private var thumbnailsKept: Bool? = Settings.thumbnails ? Settings.hideThumbnailText : nil
    private var settingsWork: DispatchWorkItem?
    private var settingsObservation: NotificationCenter.ObservationToken?

    /// A store holding `states`, without watching the shared container: for tests.
    init(states: [ProfileState]) {
        vault = nil
        update(states)
    }

    /// For tests: what the extension reports next.
    func update(_ states: [ProfileState]) {
        profiles = Dictionary(states.map { ($0.profile, $0) }) { a, _ in a }
        noteFocus()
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

    var hasState: Bool { !profiles.isEmpty }

    // MARK: Loading

    func reloadState() {
        guard let dir = Shared.stateDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        let decoder = JSONDecoder()
        var loaded: [String: ProfileState] = [:]
        var wrongKey = false
        for file in files where file.pathExtension == "json" {
            if let data = vault?.read(file, old: true, unopenable: { wrongKey = true }),
               let state = try? decoder.decode(ProfileState.self, from: data) {
                loaded[state.profile] = state
            }
        }
        if wrongKey {
            log.error("a state file was sealed to another key")
            onNeedKey?()
        }
        profiles = loaded
        noteFocus()
        favicons.load(for: loaded.values.flatMap { $0.windows.flatMap(\.tabs) })
        reloadThumbs()
    }

    /// Safari has quit: no picture of a page outlives the session it was taken in, and private
    /// windows' tabs leave the files the extension wrote.
    func forgetSession() {
        deleteThumbnails()
        thumbs.removeAll()
        forgetPrivateWindows()
        onChange?()
    }

    private func deleteThumbnails() {
        guard let dir = Shared.thumbsDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    private func forgetPrivateWindows() {
        guard let dir = Shared.stateDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        var changed = false
        for file in files where file.pathExtension == "json" {
            guard let data = vault?.read(file, old: true), var state = try? JSONDecoder().decode(ProfileState.self, from: data),
                  state.windows.contains(where: { $0.isPrivate == true }) else { continue }
            state.windows.removeAll { $0.isPrivate == true }
            guard let scrubbed = (try? JSONEncoder().encode(state)).flatMap({ vault?.seal($0, for: file) }) else { continue }
            do { try scrubbed.write(to: file, options: .atomic); changed = true } catch {
                log.error("private windows: \(error.localizedDescription, privacy: .public)")
            }
        }
        if changed { reloadState() }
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

    /// Decodes new or changed thumbnails for tabs that are in some window's top list; drops the rest.
    func reloadThumbs() {
        var wanted = Set<String>()
        for state in profiles.values {
            for window in state.windows where Settings.thumbnails {
                for tab in window.tabs.prefix(Settings.historySize) {
                    wanted.insert(Shared.thumbName(profile: state.profile, tabID: tab.id))
                }
            }
        }
        wantedThumbs = wanted
        thumbs = thumbs.filter { wanted.contains($0.key) }
        onChange?()

        // Checking files and decoding happen off the main thread, so a thumbnail arriving while
        // the switcher is up never holds up a frame.
        guard let dir = Shared.thumbsDir else { return }
        let known = thumbs.mapValues(\.date)
        let size = DecodeSize(target: OverlayPanel.Metrics.current.maxThumbSize,
                              backing: NSScreen.screens.map(\.backingScaleFactor).max() ?? 2)
        decodeSize = size
        let names = wanted
        guard let vault else { return }
        decodeQueue.async { [weak self] in
            var changes: [String: (date: Date, image: Thumbnail)?] = [:]
            for name in names {
                let url = dir.appending(path: name)
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                else { if known[name] != nil { changes[name] = .some(nil) }; continue }
                if let cached = known[name], cached >= date { continue }
                // Each picture's working memory goes before the next one is read.
                let image = autoreleasepool { Self.decode(url, size: size, vault: vault).flatMap(Thumbnail.init) }
                if let image { changes[name] = (date, image) }
            }
            guard !changes.isEmpty else { return }
            DispatchQueue.main.async { self?.apply(changes, size: size) }
        }
    }

    nonisolated private struct DecodeSize: Equatable {
        let target: CGSize
        let backing: CGFloat
    }

    private let decodeQueue = DispatchQueue(label: "dev.mano.tabby.thumbs", qos: .userInitiated)
    private var wantedThumbs = Set<String>()
    private var decodeSize: DecodeSize?

    /// Takes decoded thumbnails that are still wanted and newer than what's held.
    private func apply(_ changes: [String: (date: Date, image: Thumbnail)?], size: DecodeSize) {
        guard size == decodeSize else { return } // decoded for a switcher size that has since changed
        var changed = false
        for (name, change) in changes where wantedThumbs.contains(name) {
            guard let change else {
                if thumbs.removeValue(forKey: name) != nil { changed = true }
                continue
            }
            if let cached = thumbs[name], cached.date >= change.date { continue }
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
