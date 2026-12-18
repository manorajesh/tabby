import AppKit
import SafariServices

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

    init(store: TabStore, bridge: SafariBridge) {
        self.store = store
        self.bridge = bridge
    }

    /// Profiles in shortcut order: the default profile, then the others in the order tabby first
    /// saw them, which stays put as names are learned. (Safari's own order isn't readable without
    /// Full Disk Access.)
    var profiles: [Profile] {
        let known = names
        return order.filter { store.profiles[$0] != nil }.map { Profile(id: $0, name: known[$0]) }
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

    /// The switch in progress: switches run one after another, never interleaved.
    private var running: Task<Void, Never>?

    private func run(_ operation: @escaping () async -> Void) {
        let previous = running
        running = Task {
            await previous?.value
            await operation()
        }
    }

    /// The profile pressed most recently, waiting for the switch in progress to finish.
    private var pending: (profile: Profile, start: DispatchTime)?

    /// Presses that come faster than a switch (a few Apple Events) don't queue up and replay one
    /// after another: while a switch is waiting its turn, later presses replace its target.
    func switchTo(number: Int) {
        let start = DispatchTime.now()
        let list = profiles
        guard number >= 1, number <= list.count else { NSSound.beep(); return }
        let queued = pending != nil
        pending = (list[number - 1], start)
        guard !queued else { return }
        run {
            guard let (target, start) = self.pending else { return }
            self.pending = nil
            await self.switchTo(target, start: start)
        }
    }

    private func switchTo(_ target: Profile, start: DispatchTime) async {
        let events = bridge.events
        let windows = await events.windows()
        let listed = DispatchTime.now()
        learnNames(windows)
        guard let front = windows.first(where: { $0.visible }) else { log.error("no visible Safari window"); return }
        let current = profile(of: front)
        if let current { windowProfile[front.id] = current }
        log.info("profile switch: \(windows.count) windows, front \(front.id) in \(current ?? "?", privacy: .public), target \(target.id, privacy: .public)")
        if current == target.id { shownProfile = target.id; return }

        if let window = pickWindow(for: target.id, in: windows, excluding: front.id), front.bounds.width > 100 {
            // Show the target in place before hiding the current window, so nothing flashes.
            await events.swap(in: window, for: front)
            hid(front, profile: current)
            hiddenWindows.remove(window.id)
            shownProfile = target.id
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let listMs = Double(listed.uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            log.info("profile switch to \(target.id, privacy: .public) in \(ms, privacy: .public)ms (listing windows \(listMs, privacy: .public)ms)")
        } else {
            await createWindow(for: target.id, like: front, currentProfile: current)
        }
    }

    /// Prefers the window this profile was last switched away from, then any hidden one, then
    /// any visible one.
    private func pickWindow(for profileID: String, in windows: [SafariWindow], excluding: Int) -> SafariWindow? {
        let mine = windows.filter { $0.id != excluding && profile(of: $0) == profileID }
        if let id = lastWindow[profileID], let w = mine.first(where: { $0.id == id }) { return w }
        return mine.first(where: { !$0.visible }) ?? mine.first
    }

    /// Records a window just hidden.
    private func hid(_ window: SafariWindow, profile: String?) {
        hiddenWindows.insert(window.id)
        if let profile { lastWindow[profile] = window.id }
    }

    /// Asks the target profile's extension to open a window where the current one is, then hides
    /// the current window once the new one is in front.
    private func createWindow(for profileID: String, like front: SafariWindow, currentProfile: String?) async {
        let b = front.bounds
        guard b.width > 100, b.height > 100 else { log.error("bad front window bounds \(b.debugDescription, privacy: .public)"); return }
        SFSafariApplication.dispatchMessage(
            withName: "newWindow", toExtensionWithIdentifier: Shared.extensionBundleID,
            userInfo: ["profile": profileID, "left": Int(b.minX), "top": Int(b.minY),
                       "width": Int(b.width), "height": Int(b.height)]
        ) { @Sendable error in
            if let error { log.error("dispatch newWindow failed: \(error.localizedDescription, privacy: .public)") }
        }
        let events = bridge.events
        let known = Set(await events.windowIDs())
        // Every 50ms for about 3 seconds: one round trip per check, the full listing only once a
        // new window shows up.
        for _ in 0...60 {
            try? await Task.sleep(for: .milliseconds(50))
            guard let new = await events.newWindow(besides: known) else { continue }
            windowProfile[new.id] = profileID
            if let name = new.profileName, names[profileID] != name { names[profileID] = name }
            await events.adopt(new, bounds: b, hiding: front.id)
            hid(front, profile: currentProfile)
            shownProfile = profileID
            return
        }
        log.error("no new window for profile \(profileID, privacy: .public)")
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
        rehiding?.cancel()
        windowProfile = [:]
        lastWindow = [:]
        let wasHiding = !hiddenWindows.isEmpty
        hiddenWindows = []   // ids from Safari's last run
        log.info("Safari opened: was hiding \(wasHiding), shown \(self.shownProfile ?? "?", privacy: .public)")
        guard wasHiding, Settings.profileShortcuts, let shown = shownProfile else { return }
        let events = bridge.events
        rehiding = Task {
            var seen: Set<Int> = [], undecided = false, still = 0
            for _ in 0..<40 where still < 4 {
                try? await Task.sleep(for: .milliseconds(500))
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
        let windows = await bridge.events.windows()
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
        for w in others { hid(w, profile: profile(of: w)) }
        log.info("hid \(others.count) restored windows of other profiles after Safari reopened")
        return undecided
    }

    /// At launch: forgets hidden windows that no longer exist (Safari quit while tabby wasn't
    /// running), and remembers which profile is in front.
    func pruneHiddenWindows() {
        guard !hiddenWindows.isEmpty,
              !NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID).isEmpty else { return }
        let events = bridge.events
        Task {
            let windows = await events.windows()
            guard !windows.isEmpty else { return }   // Safari didn't answer: keep what's known
            hiddenWindows.formIntersection(windows.map(\.id))
            if shownProfile == nil, let front = windows.first(where: \.visible) { shownProfile = profile(of: front) }
        }
    }

    /// Shows every window tabby hid, when profile shortcuts are turned off, so no window stays
    /// hidden. Not held up by the menu the setting is in.
    func restoreHiddenWindows() {
        let hidden = hiddenWindows
        guard !hidden.isEmpty else { return }
        hiddenWindows = []
        let events = bridge.events
        Task.detached { await events.show(hidden) }
    }

    /// The same as tabby quits: waits for Safari (at most a few seconds), since tabby is about to exit.
    func restoreHiddenWindowsBeforeQuitting() {
        let hidden = hiddenWindows
        guard !hidden.isEmpty else { return }
        hiddenWindows = []
        let events = bridge.events
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await events.show(hidden)
            done.signal()
        }
        _ = done.wait(timeout: .now() + 5)
    }

    // MARK: Which profile a window belongs to

    /// Matches the window's current tab with the active tab the extension reported for each
    /// profile's windows; falls back to the profile name in the window title.
    private func profile(of window: SafariWindow) -> String? {
        if let id = windowProfile[window.id] ?? profileByTabs(window) { return id }
        if let name = window.profileName { return names.first(where: { $0.value == name })?.key }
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
            state.windows.contains { !$0.tabs.isEmpty && $0.tabs[0].url == window.url && $0.tabs[0].title == window.tabTitle }
        }
        return matches.count == 1 ? matches.first?.key : nil
    }
}
