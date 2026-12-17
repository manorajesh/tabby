import AppKit
import CryptoKit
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
    private var thumbs: [String: (date: Date, image: CGImage)] = [:]
    let favicons = FaviconCache()

    /// Called on the main thread after state or thumbnails change.
    var onChange: (() -> Void)?

    init() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let observer = Unmanaged.passUnretained(self).toOpaque()
        for name in [Shared.stateChangedNote, Shared.thumbsChangedNote] {
            CFNotificationCenterAddObserver(center, observer, { _, observer, name, _, _ in
                guard let observer, let name else { return }
                let store = Unmanaged<TabStore>.fromOpaque(observer).takeUnretainedValue()
                let isState = (name.rawValue as String) == Shared.stateChangedNote
                DispatchQueue.main.async { isState ? store.reloadState() : store.reloadThumbs() }
            }, name as CFString, nil, .deliverImmediately)
        }
        // A new history size changes which thumbnails are needed; a new switcher size changes the
        // size they're decoded at. Wait for a slider to settle before redoing the work.
        NotificationCenter.default.addObserver(forName: Settings.changed, object: nil, queue: .main) { [weak self] _ in
            self?.settingsWork?.cancel()
            let work = DispatchWorkItem { self?.thumbs.removeAll(); self?.reloadThumbs() }
            self?.settingsWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
        reloadState()
    }

    private var settingsWork: DispatchWorkItem?

    var hasState: Bool { !profiles.isEmpty }

    // MARK: Loading

    func reloadState() {
        guard let dir = Shared.stateDir,
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return }
        let decoder = JSONDecoder()
        var loaded: [String: ProfileState] = [:]
        for file in files where file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let state = try? decoder.decode(ProfileState.self, from: data) {
                loaded[state.profile] = state
            }
        }
        profiles = loaded
        for state in loaded.values {
            for window in state.windows {
                for tab in window.tabs { favicons.prefetch(for: tab) }
            }
        }
        reloadThumbs()
    }

    /// Whether the extension has ever sent a tab preview, which needs website access.
    static var hasReceivedPreview: Bool { UserDefaults.standard.bool(forKey: previewKey) }
    private static let previewKey = "hasReceivedPreview"

    /// Decodes new or changed thumbnails for tabs that are in some window's top list; drops the rest.
    func reloadThumbs() {
        var wanted = Set<String>()
        for state in profiles.values {
            for window in state.windows {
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
        decodeQueue.async { [weak self] in
            var changes: [String: (date: Date, image: CGImage)?] = [:]
            for name in wanted {
                let url = dir.appending(path: name)
                guard let date = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                else { if known[name] != nil { changes[name] = .some(nil) }; continue }
                if let cached = known[name], cached >= date { continue }
                if let image = Self.decode(url, size: size) { changes[name] = (date, image) }
            }
            guard !changes.isEmpty else { return }
            DispatchQueue.main.async { self?.apply(changes, size: size) }
        }
    }

    private struct DecodeSize: Equatable {
        let target: CGSize
        let backing: CGFloat
    }

    private let decodeQueue = DispatchQueue(label: "dev.mano.tabby.thumbs", qos: .userInitiated)
    private var wantedThumbs = Set<String>()
    private var decodeSize: DecodeSize?

    /// Takes decoded thumbnails that are still wanted and newer than what's held.
    private func apply(_ changes: [String: (date: Date, image: CGImage)?], size: DecodeSize) {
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
    private static func decode(_ url: URL, size: DecodeSize) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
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

    func thumbnail(profile: String, tabID: Int) -> CGImage? {
        thumbs[Shared.thumbName(profile: profile, tabID: tabID)]?.image
    }

    // MARK: Lookup

    /// The MRU list for the Safari window the user is looking at. Safari's window title is the
    /// active tab's title, which disambiguates windows and profiles; focus order is the fallback.
    func context(windowTitle: String?) -> Context? {
        var candidates: [(state: ProfileState, window: WindowState)] = []
        for state in profiles.values {
            for window in state.windows where !window.tabs.isEmpty { candidates.append((state, window)) }
        }
        func focusRank(_ c: (state: ProfileState, window: WindowState)) -> Double {
            c.state.focusedWindowId == c.window.id ? c.state.focusedAt : -1
        }
        candidates.sort { focusRank($0) > focusRank($1) }

        if let title = windowTitle, !title.isEmpty,
           let match = candidates.first(where: { $0.window.tabs[0].title == title }) {
            return Context(profile: match.state.profile, windowId: match.window.id, tabs: match.window.tabs)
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

/// Favicons by icon URL: memory first, then ~/Library/Caches, then the network once.
/// The icon URL is the one the page declares (read by the extension, as Safari's tab bar uses
/// it); without one, or if it fails to load, the site's /favicon.ico.
final class FaviconCache {
    private var images: [String: NSImage] = [:]
    private var inFlight = Set<String>()
    private var failed = Set<String>()
    private let dir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appending(path: Shared.appBundleID, directoryHint: .isDirectory)
        // Earlier builds keyed icons by host only.
        try? FileManager.default.removeItem(at: base.appending(path: "favicons", directoryHint: .isDirectory))
        let dir = base.appending(path: "icons", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        return URLSession(configuration: config)
    }()

    var onLoad: (() -> Void)?

    /// Candidate icon URLs for a tab, best first.
    private static func sources(for tab: TabInfo) -> [URL] {
        guard let page = URL(string: tab.url), let scheme = page.scheme, scheme.hasPrefix("http"),
              let host = page.host(), !host.isEmpty else { return [] }
        var list: [URL] = []
        if let declared = tab.favIconUrl.flatMap(URL.init(string:)) { list.append(declared) }
        if let fallback = URL(string: "\(scheme)://\(host)/favicon.ico"), !list.contains(fallback) { list.append(fallback) }
        return list
    }

    private func file(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        return dir.appending(path: digest.prefix(12).map { String(format: "%02x", $0) }.joined())
    }

    func image(for tab: TabInfo) -> NSImage? {
        for url in Self.sources(for: tab) {
            if let image = images[url.absoluteString] { return image }
        }
        return nil
    }

    func prefetch(for tab: TabInfo) {
        // Load the best candidate that hasn't failed; fall back once the better one fails.
        guard let url = Self.sources(for: tab).first(where: { !failed.contains($0.absoluteString) }) else { return }
        let key = url.absoluteString
        guard images[key] == nil, !inFlight.contains(key) else { return }
        let file = file(for: url)
        if let image = NSImage(contentsOf: file) {
            images[key] = image
            return
        }
        inFlight.insert(key)
        session.dataTask(with: url) { [weak self] data, response, _ in
            let ok = (response as? HTTPURLResponse).map { (200..<300).contains($0.statusCode) } ?? (data != nil)
            let image = ok ? data.flatMap(NSImage.init(data:)) : nil
            DispatchQueue.main.async {
                guard let self else { return }
                self.inFlight.remove(key)
                guard let image, let data, image.isValid else {
                    self.failed.insert(key)
                    self.prefetch(for: tab)
                    return
                }
                self.images[key] = image
                try? data.write(to: file, options: .atomic)
                self.onLoad?()
            }
        }.resume()
    }
}
