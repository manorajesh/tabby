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

    // Files for removed profiles survive in the shared container. Only a report since
    // Safari launched proves that an extension instance is active in this session.
    private static var safariStart: Double {
        let app = NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID).first
        return (app?.launchDate?.timeIntervalSince1970 ?? 0) * 1000
    }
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
    static func shortcutIDs(order: [String], names: [String: String], states: [String: ProfileState],
                            since start: Double) -> [String] {
        let available = order.filter { states[$0] != nil }
        var used = Set<String>()
        return available.compactMap { id in
            var resolved = id
            if id != "default", let name = names[id], let state = states[id], state.updatedAt < start {
                let live = available.filter {
                    $0 != "default" && names[$0] == name && (states[$0]?.updatedAt ?? 0) >= start
                }
                if live.count == 1 { resolved = live[0] }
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

    /// The profile pressed most recently, waiting to be switched to.
    private var pendingNumber: Int?

    /// Presses that come faster than a switch (each is a few Apple Events) don't queue up and
    /// replay one after another: the switch runs on the next turn of the main loop, by which time
    /// presses that arrived during the last one have all landed, and only the latest is used.
    func switchTo(number: Int) {
        let scheduled = pendingNumber != nil
        pendingNumber = number
        guard !scheduled else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let number = self.pendingNumber else { return }
            self.pendingNumber = nil
            self.perform(number: number)
        }
    }

    private func perform(number: Int) {
        let start = DispatchTime.now()
        let list = profiles
        guard number >= 1, number <= list.count else { NSSound.beep(); return }
        let requested = list[number - 1]
        // A shortcut takes precedence over restoring the previous session.
        rehideTimer?.invalidate()
        if openingProfile == requested.id { return }
        cancelOpening()
        let windows = safariWindows()
        let listed = DispatchTime.now()
        learnNames(windows)
        // This listing may have identified a replacement for the requested profile.
        let updated = profiles
        var target = requested
        if let name = requested.name, !updated.contains(where: { $0.id == requested.id }),
           let replacement = updated.first(where: { $0.name == name }) { target = replacement }
        guard let front = windows.first(where: { $0.visible }) else { log.error("no visible Safari window"); return }
        let current = profile(of: front)
        if let current { windowProfile[front.id] = current }
        log.info("profile switch: \(windows.count) windows, front \(front.id) in \(current ?? "?", privacy: .public), target \(target.id, privacy: .public)")
        if current == target.id { shownProfile = target.id; return }

        if let window = pickWindow(for: target.id, in: windows, excluding: front.id), front.bounds.width > 100 {
            // Show the target in place before hiding the current window, so nothing flashes.
            if window.bounds != front.bounds { setBounds(window.id, front.bounds) }
            setVisible(window.id, true)
            setIndex(window.id, 1)
            hide(front, profile: current)
            hiddenWindows.remove(window.id)
            shownProfile = target.id
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            let listMs = Double(listed.uptimeNanoseconds - start.uptimeNanoseconds) / 1e6
            log.info("profile switch to \(target.id, privacy: .public) in \(ms, privacy: .public)ms (listing windows \(listMs, privacy: .public)ms)")
        } else {
            createWindow(for: target, like: front, currentProfile: current, known: Set(windows.map(\.id)))
        }
    }

    /// Prefers the window this profile was last switched away from, then any hidden one, then
    /// any visible one.
    private func pickWindow(for profileID: String, in windows: [SafariWindow], excluding: Int) -> SafariWindow? {
        let mine = windows.filter { $0.id != excluding && profile(of: $0) == profileID }
        if let id = lastWindow[profileID], let w = mine.first(where: { $0.id == id }) { return w }
        return mine.first(where: { !$0.visible }) ?? mine.first
    }

    private func hide(_ window: SafariWindow, profile: String?) {
        setVisible(window.id, false)
        hiddenWindows.insert(window.id)
        if let profile { lastWindow[profile] = window.id }
    }

    private var openingProfile: String?
    private var openingTimer: Timer?
    var onWindowFailure: ((NSRect) -> Void)?

    private func cancelOpening() {
        openingTimer?.invalidate()
        openingTimer = nil
        openingProfile = nil
    }

    /// A profile's native messaging port may still be reconnecting. Retry the same request
    /// while waiting for Safari. Older extensions ignore the retry command.
    struct WindowRequest {
        private var retries = 0
        enum Action { case wait, retry, timeout }

        mutating func action(after seconds: TimeInterval) -> Action {
            if seconds >= 6 { return .timeout }
            let delays = [0.6, 2.5, 4.5]
            guard retries < delays.count, seconds >= delays[retries] else { return .wait }
            retries += 1
            return .retry
        }
    }

    private func createWindow(for target: Profile, like front: SafariWindow, currentProfile: String?, known: Set<Int>) {
        let b = front.bounds
        guard b.width > 100, b.height > 100 else { log.error("bad front window bounds \(b.debugDescription, privacy: .public)"); return }
        let info: [String: Any] = ["profile": target.id, "requestID": UUID().uuidString,
                                   "left": Int(b.minX), "top": Int(b.minY),
                                   "width": Int(b.width), "height": Int(b.height)]
        func send(_ name: String) {
            SFSafariApplication.dispatchMessage(withName: name, toExtensionWithIdentifier: Shared.extensionBundleID,
                                                userInfo: info) { error in
                if let error { log.error("dispatch newWindow failed: \(error.localizedDescription, privacy: .public)") }
            }
        }

        // A hidden window might have been closed since the previous switch.
        let hidden = hiddenWindows
        if !hidden.isSubset(of: known) { hiddenWindows = hidden.intersection(known) }
        openingProfile = target.id
        let start = ProcessInfo.processInfo.systemUptime
        var request = WindowRequest()
        send("newWindow")
        openingTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            let ids = self.windowIDs()
            let appeared = ids.contains { !known.contains($0) }
            if appeared, let new = self.safariWindows().first(where: {
                guard $0.visible, !known.contains($0.id) else { return false }
                if let name = target.name, let actual = $0.profileName { return name == actual }
                if let id = self.profileByTabs($0) { return id == target.id }
                return target.name == nil
            }) {
                self.cancelOpening()
                self.windowProfile[new.id] = target.id
                if let name = new.profileName, self.names[target.id] != name { self.names[target.id] = name }
                if new.bounds != b { self.setBounds(new.id, b) }
                self.setIndex(new.id, 1)
                self.hide(front, profile: currentProfile)
                self.shownProfile = target.id
                return
            }
            // Poll quickly for the normal case, then back off while the port reconnects.
            let elapsed = ProcessInfo.processInfo.systemUptime - start
            if elapsed > 0.5 { timer.fireDate = Date(timeIntervalSinceNow: 0.25) }
            switch request.action(after: elapsed) {
            case .wait: break
            case .retry:
                if !appeared && ids.contains(front.id) {
                    log.info("retrying profile window request")
                    send("retryNewWindow")
                }
            case .timeout:
                self.cancelOpening()
                log.error("no new window for profile \(target.id, privacy: .public)")
                self.bridge.refreshExtensionState()
                self.onWindowFailure?(front.cocoaFrame)
            }
        }
    }

    /// The profile tabby last switched to: after Safari reopens, its windows stay and the others
    /// are hidden again.
    private var shownProfile: String? {
        get { UserDefaults.standard.string(forKey: "shownProfile") }
        set { UserDefaults.standard.set(newValue, forKey: "shownProfile") }
    }

    private var rehideTimer: Timer?

    /// Safari reopens the windows tabby had hidden, visible and under new ids. Once they're back,
    /// those of other profiles than the one shown are hidden again, and the shown one comes to the
    /// front. Safari restores windows over a few seconds: the id list is checked every half second
    /// (one round trip), and windows are listed in full only when it changes, until it has held
    /// still for two seconds.
    func safariLaunched() {
        sessionStart = Self.safariStart
        cancelOpening()
        rehideTimer?.invalidate()
        windowProfile = [:]
        lastWindow = [:]
        let wasHiding = !hiddenWindows.isEmpty
        hiddenWindows = []   // ids from Safari's last run
        log.info("Safari opened: was hiding \(wasHiding), shown \(self.shownProfile ?? "?", privacy: .public)")
        guard wasHiding, Settings.profileShortcuts, let shown = shownProfile else { return }
        var seen: Set<Int> = [], undecided = false, still = 0, polls = 0
        rehideTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            guard let self else { return timer.invalidate() }
            polls += 1
            let ids = Set(self.windowIDs())
            if ids.isEmpty || (ids == seen && !undecided) {
                still = ids.isEmpty ? 0 : still + 1
            } else {
                seen = ids
                still = 0
                undecided = self.hideOthers(than: shown)
            }
            if still >= 4 || polls >= 40 { timer.invalidate() }
        }
    }

    /// Hides visible windows of other profiles while one of `shown` is visible, and brings that one
    /// to the front. Returns whether some window's profile couldn't be told yet (its page still
    /// loading).
    private func hideOthers(than shown: String) -> Bool {
        let windows = safariWindows()
        learnNames(windows)
        var undecided = false
        var others: [SafariWindow] = []
        var keep: SafariWindow?
        for w in windows where w.visible {
            guard let p = profile(of: w) else { undecided = true; continue }
            if p == shown { keep = keep ?? w } else { others.append(w) }
        }
        guard let keep, !others.isEmpty else { return undecided || keep == nil }
        for w in others { hide(w, profile: profile(of: w)) }
        setIndex(keep.id, 1)
        log.info("hid \(others.count) restored windows of other profiles after Safari reopened")
        return undecided
    }

    /// At launch: forgets hidden windows that no longer exist, and notes which profile is shown if
    /// that isn't known yet (tabby updated from a version that didn't keep it).
    func pruneHiddenWindows() {
        guard !hiddenWindows.isEmpty,
              !NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID).isEmpty else { return }
        let windows = safariWindows()
        guard !windows.isEmpty else { return }   // Safari didn't answer: keep what's known
        hiddenWindows.formIntersection(windows.map(\.id))
        if shownProfile == nil, let front = windows.first(where: \.visible) { shownProfile = profile(of: front) }
    }

    /// Shows every window tabby hid; used when tabby quits, or profile shortcuts are turned off,
    /// so no window stays hidden.
    func restoreHiddenWindows() {
        cancelOpening()
        guard !hiddenWindows.isEmpty else { return }
        let windows = safariWindows()
        let existing = Set(windows.map(\.id))
        let front = windows.first(where: \.visible)
        for id in hiddenWindows where existing.contains(id) { setVisible(id, true) }
        if let front { setIndex(front.id, 1) }  // shown windows come forward; keep the user's in front
        hiddenWindows = []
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

    // MARK: Safari windows over raw Apple Events

    struct SafariWindow {
        let id: Int
        let title: String
        let bounds: CGRect   // top-left origin, as Safari reports it
        let visible: Bool
        let url: String
        let tabTitle: String

        /// "me — Page" -> "me". Safari puts the profile's name first once there's more than one.
        var profileName: String? {
            guard !tabTitle.isEmpty, title.hasSuffix(" — " + tabTitle) else { return nil }
            let name = String(title.dropLast(tabTitle.count + 3))
            return name.isEmpty ? nil : name
        }

        var cocoaFrame: NSRect {
            let h = NSScreen.screens.first?.frame.height ?? 0
            return NSRect(x: bounds.minX, y: h - bounds.maxY, width: bounds.width, height: bounds.height)
        }
    }

    private static let allWindows = SafariBridge.specifier(
        "cwin", form: "indx", data: NSAppleEventDescriptor(descriptorType: typeAbsoluteOrdinal, bytes: [kAEAll],
                                                           length: MemoryLayout<OSType>.size)!, in: .null())

    private func every(_ property: String, of object: NSAppleEventDescriptor = allWindows) -> [NSAppleEventDescriptor] {
        guard let list = bridge.send(SafariBridge.get(SafariBridge.property(property, of: object))) else { return [] }
        return (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1) }
    }

    /// Every window's id, front to back, in one round trip.
    private func windowIDs() -> [Int] { every("ID  ").map { Int($0.int32Value) } }

    /// Front to back. Six round trips, whatever the number of windows.
    func safariWindows() -> [SafariWindow] {
        let ids = every("ID  "), titles = every("pnam"), bounds = every("pbnd"), visible = every("pvis")
        let currentTabs = SafariBridge.property("cTab", of: Self.allWindows)
        let urls = every("pURL", of: currentTabs), tabTitles = every("pnam", of: currentTabs)
        guard ids.count == titles.count, ids.count == bounds.count, ids.count == visible.count else {
            log.error("safari windows: \(ids.count) ids, \(titles.count) titles, \(bounds.count) bounds, \(visible.count) visible")
            return []
        }
        return ids.indices.map { i in
            SafariWindow(id: Int(ids[i].int32Value), title: titles[i].stringValue ?? "",
                         bounds: Self.rect(bounds[i]), visible: visible[i].booleanValue,
                         url: i < urls.count ? urls[i].stringValue ?? "" : "",
                         tabTitle: i < tabTitles.count ? tabTitles[i].stringValue ?? "" : "")
        }
    }

    /// Safari reports bounds as a rectangle descriptor (top, left, bottom, right), or as a list
    /// {left, top, right, bottom} when coerced.
    static func rect(_ d: NSAppleEventDescriptor) -> CGRect {
        func fromEdges(top: Int, left: Int, bottom: Int, right: Int) -> CGRect {
            CGRect(x: left, y: top, width: right - left, height: bottom - top)
        }
        let data = d.data
        switch d.descriptorType {
        case typeQDRectangle where data.count == 8:
            let v = (0..<4).map { i in Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 2, as: Int16.self) }) }
            return fromEdges(top: v[0], left: v[1], bottom: v[2], right: v[3])
        case typeLongRectangle where data.count == 16:
            let v = (0..<4).map { i in Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: i * 4, as: Int32.self) }) }
            return fromEdges(top: v[0], left: v[1], bottom: v[2], right: v[3])
        default:
            let list = d.descriptorType == typeAEList ? d : (d.coerce(toDescriptorType: typeAEList) ?? d)
            guard list.numberOfItems == 4 else {
                log.error("bounds descriptor \(d.descriptorType, privacy: .public) \(data.count) bytes")
                return .zero
            }
            let v = (1...4).map { Int(list.atIndex($0)?.int32Value ?? 0) }
            return fromEdges(top: v[1], left: v[0], bottom: v[3], right: v[2])
        }
    }

    private static func window(_ id: Int) -> NSAppleEventDescriptor {
        SafariBridge.specifier("cwin", form: "ID  ", data: NSAppleEventDescriptor(int32: Int32(id)), in: .null())
    }

    private func set(_ property: String, of id: Int, to value: NSAppleEventDescriptor) {
        _ = bridge.send(SafariBridge.set(SafariBridge.property(property, of: Self.window(id)), to: value))
    }

    private func setBounds(_ id: Int, _ r: CGRect) {
        let list = NSAppleEventDescriptor.list()
        for (i, v) in [r.minX, r.minY, r.maxX, r.maxY].enumerated() {
            list.insert(NSAppleEventDescriptor(int32: Int32(v)), at: i + 1)
        }
        set("pbnd", of: id, to: list)
    }

    private func setVisible(_ id: Int, _ visible: Bool) { set("pvis", of: id, to: NSAppleEventDescriptor(boolean: visible)) }
    private func setIndex(_ id: Int, _ index: Int) { set("pidx", of: id, to: NSAppleEventDescriptor(int32: Int32(index))) }
}
