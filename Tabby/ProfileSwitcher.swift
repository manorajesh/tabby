import AppKit
import SafariServices
import Synchronization

/// Control-1…9 switches Safari profiles "in place", like Arc's spaces. Safari can't change a
/// window's profile, so each profile keeps its own window: switching gives the target profile's
/// window the current window's frame, brings it forward and hides the current one. Hidden
/// windows stay alive (tabs, scroll positions, media), out of Mission Control and Command-`.
/// A profile without a window gets one from its own extension instance.
final class ProfileSwitcher {
    struct Profile {
        let id: String      // "default" or the extension's profile UUID
        var name: String?
    }

    private let store: TabStore
    private let bridge: SafariBridge

    /// Learned from window titles ("me — Page title"): extension profile id -> Safari profile name.
    private var names: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: "profileNames") as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: "profileNames") }
    }

    /// Windows tabby has hidden, so they can be shown again if tabby quits.
    private var hiddenWindows: Set<Int> {
        get { Set(UserDefaults.standard.array(forKey: "hiddenSafariWindows") as? [Int] ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "hiddenSafariWindows") }
    }

    /// The window each profile was last hidden from, so switching back returns to it.
    private var lastWindow: [String: Int] = [:]

    /// Profiles of windows tabby has seen for sure (it made them, or matched their tabs). Pages
    /// the extension can't see, like the Start Page, can't be matched by their tabs.
    private var windowProfile: [Int: String] = [:]

    // Files for removed profiles survive in the shared container. Only a report since
    // Safari launched proves that an extension instance is active in this session.
    private static var safariStart: Double { SafariBridge.safariStart }
    private var sessionStart = ProfileSwitcher.safariStart

    init(store: TabStore, bridge: SafariBridge) {
        self.store = store
        self.bridge = bridge
    }

    /// Profiles in shortcut order: the default profile, then the others in the order tabby first
    /// saw them, which stays put as names are learned. (Safari's own order isn't readable without
    /// Full Disk Access.)
    var profiles: [Profile] {
        let known = names
        let ids = Self.shortcutIDs(order: order, names: known, states: store.profiles, since: sessionStart)
        return ids.map { Profile(id: $0, name: known[$0]) }
    }

    /// When Safari gives a profile a new ID, keep its old shortcut. Never guess from
    /// position alone or merge two live profiles. Keep the original files untouched.
    ///
    /// Safari starts a profile's extension only once that profile has a window, so after Safari
    /// reopens, a profile may not have reported yet. Of the IDs that share a name and haven't
    /// reported this session, only the one that reported last is the profile; the others are
    /// IDs it had before.
    static func shortcutIDs(order: [String], names: [String: String], states: [String: ProfileState],
                            since start: Double) -> [String] {
        let available = order.filter { states[$0] != nil }
        var used = Set<String>()
        return available.compactMap { id in
            var resolved = id
            if id != "default", let name = names[id], let state = states[id], state.updatedAt < start {
                let same = available.filter { $0 != "default" && $0 != id && names[$0] == name }
                let live = same.filter { (states[$0]?.updatedAt ?? 0) >= start }
                if live.count == 1 {
                    resolved = live[0]
                } else if live.isEmpty, let latest = same.max(by: { (states[$0]?.updatedAt ?? 0) < (states[$1]?.updatedAt ?? 0) }),
                          (states[latest]?.updatedAt ?? 0) > state.updatedAt {
                    resolved = latest
                }
            }
            return used.insert(resolved).inserted ? resolved : nil
        }
    }

    private var savedOrder: [String] { UserDefaults.standard.stringArray(forKey: "profileOrder") ?? [] }

    /// The saved order, with profiles seen for the first time added.
    private var order: [String] {
        let saved = savedOrder
        let new = store.profiles.keys.filter { !saved.contains($0) }.sorted { a, b in a == "default" || (b != "default" && a < b) }
        guard !new.isEmpty else { return saved }
        return new.contains("default") ? ["default"] + saved + new.filter { $0 != "default" } : saved + new
    }

    /// Saves the place of any profile the extension reports for the first time.
    func storeChanged() {
        let order = order
        if order != savedOrder { UserDefaults.standard.set(order, forKey: "profileOrder") }
    }

    /// Moves a profile to another shortcut number (0-based positions), shifting the ones between.
    func moveProfile(from: Int, to: Int) {
        var ids = profiles.map(\.id)
        guard ids.indices.contains(from), ids.indices.contains(to), from != to else { return }
        ids.insert(ids.remove(at: from), at: to)
        let all = order
        UserDefaults.standard.set(ids + all.filter { !ids.contains($0) }, forKey: "profileOrder")
    }

    // MARK: Switching

    /// Keep only the latest shortcut while Safari is busy. Pressing the current target
    /// again cancels a queued detour without starting another window request.
    struct SwitchQueue {
        private var current: String?
        private var pending: (Profile, DispatchTime)?
        var hasPending: Bool { pending != nil }

        mutating func request(_ profile: Profile) {
            pending = current == profile.id ? nil : (profile, .now())
        }

        mutating func next() -> (Profile, DispatchTime)? {
            current = pending?.0.id
            defer { pending = nil }
            return pending
        }
    }

    private var switches = SwitchQueue()
    private var running: Task<Void, Never>?

    private func cancelSwitches() {
        switches = SwitchQueue()
        running?.cancel()
        running = nil
        rehiding?.cancel()
    }

    func switchTo(number: Int) {
        let list = profiles
        guard number >= 1, number <= list.count else { NSSound.beep(); return }
        rehiding?.cancel()
        switches.request(list[number - 1])
        guard running == nil else { return }
        running = Task {
            while !Task.isCancelled, let (target, start) = switches.next() {
                await switchTo(target, start: start)
            }
            // A cancelled task may have been replaced before Safari replied.
            if !Task.isCancelled { running = nil }
        }
    }

    private func switchTo(_ requested: Profile, start: DispatchTime) async {
        let events = bridge.events
        let answer = await events.windows()
        guard !Task.isCancelled, !switches.hasPending else { return }
        guard let windows = answer else { onWindowFailure?(nil, nil); return }
        let listed = DispatchTime.now()
        learnNames(windows)
        // This listing may have identified a replacement for the requested profile.
        let updated = profiles
        var target = requested
        if let name = requested.name, !updated.contains(where: { $0.id == requested.id }),
           let replacement = updated.first(where: { $0.name == name }) { target = replacement }
        guard let front = windows.first(where: { $0.visible }) else {
            await showWithNothingInFront(target, windows: windows)
            return
        }
        let current = profile(of: front)
        if let current { windowProfile[front.id] = current }
        log.info("profile switch: \(windows.count) windows, front \(front.id) in \(current ?? "?", privacy: .public), target \(target.id, privacy: .public)")
        if current == target.id { shownProfile = target.id; return }

        if front.bounds.width > 100, let window = await pickWindow(for: target.id, in: windows.filter({ $0.id != front.id })) {
            // Show the target in place before hiding the current window, so nothing flashes.
            guard await events.swap(in: window, for: front) else {
                hiddenWindows.insert(front.id)   // Safari may still hide it, having answered too late
                return
            }
            guard !Task.isCancelled else { await putBack([front.id]); return }
            hid(front, profile: current)
            hiddenWindows.remove(window.id)
            shownProfile = target.id
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let listMs = Double(listed.uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            log.info("profile switch to \(target.id, privacy: .public) in \(ms, privacy: .public)ms (listing windows \(listMs, privacy: .public)ms)")
        } else {
            await createWindow(for: target, bounds: front.bounds, replacing: front, currentProfile: current,
                               known: Set(windows.map(\.id)))
        }
    }

    /// Every window is closed, hidden or in the Dock: there's none to take the place of, so the
    /// target's window comes back where it was. Without one, a new window opens on the screen in use.
    private func showWithNothingInFront(_ target: Profile, windows: [SafariWindow]) async {
        log.info("profile switch: \(windows.count) windows, none in front, target \(target.id, privacy: .public)")
        if let window = await pickWindow(for: target.id, in: windows) {
            guard await bridge.events.reveal(window) else {
                if !Task.isCancelled { onWindowFailure?(nil, nil) }
                return
            }
            hiddenWindows.remove(window.id)
            shownProfile = target.id
        } else if let screen = OverlayPanel.fallbackScreen {
            await createWindow(for: target, bounds: bridge.cocoaRect(Self.newWindowFrame(in: screen.visibleFrame)),
                               replacing: nil, currentProfile: nil, known: Set(windows.map(\.id)))
        } else {
            onWindowFailure?(nil, nil)
        }
    }

    /// A window opened with no other to go by: most of the screen, in the middle.
    nonisolated static func newWindowFrame(in screen: NSRect) -> NSRect {
        let size = NSSize(width: min(1280, screen.width * 0.85).rounded(), height: min(900, screen.height * 0.9).rounded())
        return NSRect(origin: NSPoint(x: (screen.midX - size.width / 2).rounded(), y: (screen.midY - size.height / 2).rounded()),
                      size: size)
    }

    private func pickWindow(for profileID: String, in windows: [SafariWindow]) async -> SafariWindow? {
        var mine = windows.filter { profile(of: $0) == profileID }
        while let window = Self.pick(from: mine, last: lastWindow[profileID]) {
            if window.visible || window.minimized { return window }
            if await bridge.events.hasTabs(window.id) { return window }
            mine.removeAll { $0.id == window.id }
        }
        return nil
    }

    /// Prefers the window this profile was last switched away from, then any hidden one, then
    /// any visible one. One the user put in the Dock stays there unless it's the only one.
    nonisolated static func pick(from mine: [SafariWindow], last: Int?) -> SafariWindow? {
        let open = mine.filter { !$0.minimized }
        return open.first { $0.id == last } ?? open.first { !$0.visible } ?? open.first ?? mine.first
    }

    /// Records a window just hidden.
    private func hid(_ window: SafariWindow, profile: String?) {
        hiddenWindows.insert(window.id)
        if let profile { lastWindow[profile] = window.id }
    }

    /// Called with the Safari window's frame, if there is one, and the profile's name if its first
    /// window has to be opened from Safari's menu.
    var onWindowFailure: ((NSRect?, String?) -> Void)?

    /// A profile's native messaging port may still be reconnecting. Retry the same request
    /// while waiting for Safari. Older extensions ignore the retry command.
    struct WindowRequest {
        private var retries = 0
        enum Action { case wait, retry, timeout }

        mutating func action(after elapsed: Duration) -> Action {
            if elapsed >= .seconds(6) { return .timeout }
            let delays: [Duration] = [.milliseconds(600), .milliseconds(2500), .milliseconds(4500)]
            guard retries < delays.count, elapsed >= delays[retries] else { return .wait }
            retries += 1
            return .retry
        }
    }

    /// Opens a window for the profile at `b`, in place of `front` if there is one.
    private func createWindow(for target: Profile, bounds b: CGRect, replacing front: SafariWindow?,
                              currentProfile: String?, known: Set<Int>) async {
        let frame = front.map { bridge.cocoaRect($0.bounds) }
        guard b.width > 100, b.height > 100 else { log.error("bad front window bounds \(b.debugDescription, privacy: .public)"); return }
        let info: [String: Any] = ["profile": target.id, "requestID": UUID().uuidString,
                                   "left": Int(b.minX), "top": Int(b.minY),
                                   "width": Int(b.width), "height": Int(b.height)]
        func send(_ name: String) {
            SFSafariApplication.dispatchMessage(withName: name, toExtensionWithIdentifier: Shared.extensionBundleID,
                                                userInfo: info) { @Sendable error in
                if let error { log.error("dispatch newWindow failed: \(error.localizedDescription, privacy: .public)") }
            }
        }

        // A hidden window might have been closed since the previous switch.
        let hidden = hiddenWindows
        if !hidden.isSubset(of: known) { hiddenWindows = hidden.intersection(known) }
        let events = bridge.events
        var request = WindowRequest()
        var interval = Duration.milliseconds(50)
        // Safari starts a profile's extension with the profile's first window of the session.
        // Until then nothing can answer the request: Safari's own File menu opens that window.
        let extensionRunning = (store.profiles[target.id]?.updatedAt ?? 0) >= sessionStart
        if !extensionRunning {
            guard let name = target.name, await bridge.openWindowFromMenu(profileName: name) else {
                log.error("profile \(target.id, privacy: .public) has no window yet in this Safari session")
                if !Task.isCancelled { onWindowFailure?(frame, target.name) }
                return
            }
            log.info("opened the first window of profile \(target.id, privacy: .public) from Safari's menu")
        } else {
            send("newWindow")
        }
        let start = ContinuousClock.now
        while !Task.isCancelled && !switches.hasPending {
            do { try await Task.sleep(for: interval) } catch { return }
            let ids = await events.windowIDs()
            guard !Task.isCancelled, !switches.hasPending else { return }
            let appeared = ids.contains { !known.contains($0) }
            if appeared, let new = await events.windows()?.first(where: {
                guard $0.visible, !known.contains($0.id) else { return false }
                if let name = target.name, let actual = $0.profileName { return name == actual }
                if let id = self.profileByTabs($0) { return id == target.id }
                return target.name == nil
            }) {
                guard !Task.isCancelled, !switches.hasPending else { return }
                guard await events.adopt(new, bounds: b, hiding: front?.id) else {
                    if let front { hiddenWindows.insert(front.id) }
                    return
                }
                guard !Task.isCancelled else {
                    if let front { await putBack([front.id]) }
                    return
                }
                windowProfile[new.id] = target.id
                if let name = new.profileName, self.names[target.id] != name { self.names[target.id] = name }
                if let front { hid(front, profile: currentProfile) }
                shownProfile = target.id
                return
            }
            guard !Task.isCancelled, !switches.hasPending else { return }
            let elapsed = start.duration(to: .now)
            if elapsed > .milliseconds(500) { interval = .milliseconds(250) }
            switch request.action(after: elapsed) {
            case .wait: break
            case .retry:
                if extensionRunning && !appeared && (front.map { ids.contains($0.id) } ?? true) {
                    log.info("retrying profile window request")
                    send("retryNewWindow")
                }
            case .timeout:
                log.error("no new window for profile \(target.id, privacy: .public)")
                self.bridge.refreshExtensionState()
                onWindowFailure?(frame, extensionRunning ? nil : target.name)
                return
            }
        }
    }

    /// The profile tabby last switched to: after Safari reopens, its windows stay and the others
    /// are hidden again.
    private var shownProfile: String? {
        get { UserDefaults.standard.string(forKey: "shownProfile") }
        set { UserDefaults.standard.set(newValue, forKey: "shownProfile") }
    }

    private var rehiding: Task<Void, Never>?

    /// Safari reopens the windows tabby had hidden, visible and under new ids. Once they're back,
    /// those of other profiles than the one shown are hidden again, and the shown one comes to the
    /// front. Safari restores windows over a few seconds: the id list is checked every half second
    /// (one round trip), and windows are listed in full only when it changes, until it has held
    /// still for two seconds.
    func safariLaunched() {
        sessionStart = Self.safariStart
        cancelSwitches()
        windowProfile = [:]
        lastWindow = [:]
        let wasHiding = !hiddenWindows.isEmpty
        hiddenWindows = []   // ids from Safari's last run
        log.info("Safari opened: was hiding \(wasHiding), shown \(self.shownProfile ?? "?", privacy: .public)")
        guard wasHiding, Settings.profileShortcuts, let shown = shownProfile else { return }
        let events = bridge.events
        rehiding = Task {
            var seen: Set<Int> = [], undecided = false, still = 0
            for _ in 0..<40 {
                if still >= 4 { break }
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                if Task.isCancelled { return }
                let ids = Set(await events.windowIDs())
                if ids.isEmpty || (ids == seen && !undecided) {
                    still = ids.isEmpty ? 0 : still + 1
                } else {
                    seen = ids
                    still = 0
                    undecided = await hideOthers(than: shown)
                }
            }
        }
    }

    /// Hides visible windows of other profiles while one of `shown` is visible, and brings that one
    /// to the front. Returns whether some window's profile couldn't be told yet (its page still
    /// loading).
    private func hideOthers(than shown: String) async -> Bool {
        let answer = await bridge.events.windows()
        guard !Task.isCancelled else { return false }
        guard let windows = answer else { return true }
        learnNames(windows)
        var undecided = false
        var others: [SafariWindow] = []
        var keep: SafariWindow?
        for w in windows where w.visible {
            guard let p = profile(of: w) else { undecided = true; continue }
            if p == shown { keep = keep ?? w } else { others.append(w) }
        }
        guard let keep, !others.isEmpty else { return undecided || keep == nil }
        await bridge.events.hide(others.map(\.id), keeping: keep.id)
        if !Settings.profileShortcuts { await putBack(Set(others.map(\.id))); return false }
        for w in others { hid(w, profile: profile(of: w)) }
        log.info("hid \(others.count) restored windows of other profiles after Safari reopened")
        return undecided
    }

    /// At launch: forgets hidden windows that no longer exist (Safari quit while tabby wasn't
    /// running), and remembers which profile is in front. With profile shortcuts off, windows still
    /// hidden are ones Safari didn't show when it was asked: they're shown now.
    func pruneHiddenWindows() {
        guard !hiddenWindows.isEmpty,
              !NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID).isEmpty else { return }
        let events = bridge.events
        Task {
            guard let windows = await events.windows() else { return }   // no answer: keep what's known
            hiddenWindows.formIntersection(windows.map(\.id))
            if shownProfile == nil, let front = windows.first(where: \.visible) { shownProfile = profile(of: front) }
            if !Settings.profileShortcuts { restoreHiddenWindows() }
        }
    }

    /// Shows windows just hidden. One Safari doesn't show counts as hidden, to be shown later.
    private func putBack(_ ids: Set<Int>) async {
        hiddenWindows.formUnion(ids)
        let shown = await bridge.events.show(ids)
        hiddenWindows.subtract(shown)
    }

    private var restoring: Task<Void, Never>?

    /// Shows every window tabby hid, when profile shortcuts are turned off, so no window stays
    /// hidden. Not held up by the menu the setting is in. A window is forgotten only once Safari
    /// has shown it; any other is tried again when a setting next changes or tabby next opens.
    func restoreHiddenWindows() {
        cancelSwitches()
        let hidden = hiddenWindows
        guard !hidden.isEmpty, restoring == nil else { return }
        let events = bridge.events
        restoring = Task.detached {
            let shown = await events.show(hidden)
            await self.restored(shown)
        }
    }

    private func restored(_ shown: Set<Int>) {
        hiddenWindows.subtract(shown)
        restoring = nil
    }

    /// The same as tabby quits: waits for Safari (at most a few seconds), since tabby is about to exit.
    func restoreHiddenWindowsBeforeQuitting() {
        cancelSwitches()
        let hidden = hiddenWindows
        guard !hidden.isEmpty else { return }
        let events = bridge.events
        let done = DispatchSemaphore(value: 0)
        let shown = ShownWindows()
        Task.detached {
            let ids = await events.show(hidden)
            shown.ids.withLock { $0 = ids }
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
        hiddenWindows.subtract(shown.ids.withLock { $0 })
    }

    /// Safari's answer, handed to the main thread while that waits.
    nonisolated private final class ShownWindows: Sendable {
        let ids = Mutex<Set<Int>>([])
    }

    // MARK: Which profile a window belongs to

    /// Matches the window's current tab with the active tab the extension reported for each
    /// profile's windows; falls back to the profile name in the window title.
    private func profile(of window: SafariWindow) -> String? {
        if let id = windowProfile[window.id] ?? profileByTabs(window) { return id }
        if let name = window.profileName { return profiles.first(where: { $0.name == name })?.id }
        return nil
    }

    /// Learns profile names from the titles of windows whose profile is known ("me — Page").
    private func learnNames(_ windows: [SafariWindow]) {
        var known = names
        for w in windows {
            guard let name = w.profileName, let id = windowProfile[w.id] ?? profileByTabs(w) else { continue }
            known[id] = name
        }
        if known != names { names = known }
    }

    /// The one profile whose extension reports a window showing this window's page. Pages the
    /// extension can't see (Start Page) and pages open in several profiles don't decide anything.
    private func profileByTabs(_ window: SafariWindow) -> String? {
        guard !window.url.isEmpty else { return nil }
        let matches = store.profiles.filter { _, state in
            state.updatedAt >= sessionStart && state.windows.contains {
                $0.tabs.first?.url == window.url && $0.tabs.first?.title == window.tabTitle
            }
        }
        return matches.count == 1 ? matches.first?.key : nil
    }
}
