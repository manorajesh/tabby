import AppKit

/// The switcher's state machine, on the main thread, driven by KeyTap actions.
///
/// - Control-Tab tapped quickly: switch straight to the previous tab, with no overlay.
/// - Control held after Tab is released (short grace), or Tab held: show the overlay.
/// - Tab / Shift-Tab, including key repeat: move the selection, wrapping around.
/// - Arrow keys: left and right like Shift-Tab and Tab; up and down to the nearest card in the
///   row above or below.
/// - Pointer: moving over a card selects it; clicking switches to it.
/// - Control released or Return: switch to the selection. Esc: cancel.
/// - W: close the selected tab, as Q quits the selected app in the app switcher.
/// - M: mute or unmute the selected tab.
final class SwitchController {
    private struct Session {
        var context: TabStore.Context
        var selected: Int
        var windowFrame: NSRect?
        let reverse: Bool
        /// The tab in front as the switch began; any of the rest once that one is closed.
        var front: [TabInfo]
    }

    /// Delay after Tab is released (with Control still held) before the overlay appears.
    /// Releasing Control inside this window counts as letting go of both keys.
    private let releaseGrace: TimeInterval = {
        let v = UserDefaults.standard.double(forKey: "releaseGraceMs")
        return (v > 0 ? v : 90) / 1000
    }()
    /// Delay after the first press before the overlay appears if Tab is still held down.
    private let holdDelay: TimeInterval = {
        let v = UserDefaults.standard.double(forKey: "holdDelayMs")
        return (v > 0 ? v : 220) / 1000
    }()

    private let store: TabStore
    private let bridge: SafariBridge
    private let overlay = OverlayPanel()
    private var session: Session?
    private var pendingShow: DispatchWorkItem?
    /// Asks Safari whether the session is about the window in front.
    private var frontCheck: Task<Void, Never>?
    var keys: KeyTap?

    init(store: TabStore, bridge: SafariBridge) {
        self.store = store
        self.bridge = bridge
        overlay.onClick = { [weak self] index in
            guard let self, self.session != nil else { return }
            self.session?.selected = index
            self.keys?.endSession()
            self.commit()
        }
        overlay.onHover = { [weak self] index in
            guard let self, self.session != nil else { return }
            self.frontCheck?.cancel()
            self.session?.selected = index
            self.overlay.select(index)
        }
    }

    func handle(_ action: KeyTap.Action) {
        switch action {
        case .begin(let reverse): begin(reverse: reverse)
        case .step(let reverse, let isRepeat): step(reverse: reverse, isRepeat: isRepeat)
        case .tabReleased: scheduleShow(after: releaseGrace)
        case .move(let direction): move(direction)
        case .close: closeSelected()
        case .mute: toggleMute()
        case .commit: commit()
        case .cancel: cancel()
        case .profile, .copyLink, .copyMarkdownLink: break
        }
    }

    /// Called when state or thumbnails change, to keep a visible overlay current.
    func storeChanged() {
        guard var s = session, overlay.isShown else { return }
        // Titles and sound can change while the switcher is up; its tabs and their order stay.
        if let fresh = store.tabs(profile: s.context.profile, windowId: s.context.windowId) {
            let byID = Dictionary(fresh.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            for i in s.context.tabs.indices {
                if let tab = byID[s.context.tabs[i].id] { s.context.tabs[i] = tab }
            }
            session = s
        }
        overlay.refresh(tabs: s.context.tabs, profile: s.context.profile, store: store)
    }

    // MARK: Transitions

    private func begin(reverse: Bool) {
        cancel()
        let window = bridge.focusedWindow()
        guard var context = store.context(windowTitle: window?.title), context.tabs.count >= 2 else {
            // A window the extension can't see (e.g. Private Browsing without the extension
            // allowed), or one with fewer than two visited tabs so far: behave like Safari's own
            // Control-Tab instead of swallowing the key.
            log.info("no recent tabs for the front window (title \(window?.title == nil ? "unknown" : "known")): Safari's own tab order")
            keys?.endSession()
            bridge.cycleInTabOrder(reverse: reverse)
            return
        }
        context.tabs = Array(context.tabs.prefix(Settings.historySize))
        session = Session(context: context, selected: reverse ? context.tabs.count - 1 : 1, windowFrame: window?.frame,
                          reverse: reverse, front: [context.tabs[0]])
        scheduleShow(after: holdDelay)
        bridge.requestCapture(profile: context.profile)
        checkFront(current: context.tabs[0], reverse: reverse)
    }

    /// The extension keeps reporting the last window it saw in front, even behind one it can't see
    /// (a private one). Safari itself is asked meanwhile, and nothing waits for the answer: if the
    /// page in front isn't in any window tabby knows, Safari's own tab order takes over. Not once
    /// the user has moved the selection or let go.
    private func checkFront(current: TabInfo, reverse: Bool) {
        frontCheck = Task.immediate {
            let isUnknown = { [store, bridge] in
                guard let page = await bridge.currentPage(title: true) else { return false }
                return page.isUnknown(current: current, known: store.profiles.values.flatMap { $0.windows.compactMap(\.tabs.first) })
            }
            guard await isUnknown() else { return }
            // A page that has just loaded reaches the store a moment after Safari shows it.
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            guard await isUnknown(), !Task.isCancelled, session != nil else { return }
            log.info("the front window isn't one the extension sees: Safari's own tab order")
            keys?.endSession()
            cancel()
            bridge.cycleInTabOrder(reverse: reverse)
        }
    }

    private func step(reverse: Bool, isRepeat: Bool) {
        guard var s = session else { return }
        let n = s.context.tabs.count
        // The first auto-repeat of a held Tab only reveals the overlay; later repeats cycle.
        if !(isRepeat && !overlay.isShown) {
            frontCheck?.cancel()
            s.selected = ((s.selected + (reverse ? -1 : 1)) % n + n) % n
        }
        session = s
        if overlay.isShown {
            overlay.select(s.selected)
        } else {
            show()
        }
    }

    private func move(_ direction: KeyTap.Direction) {
        guard var s = session else { return }
        frontCheck?.cancel()
        if !overlay.isShown { show() }
        let n = s.context.tabs.count
        switch direction {
        case .left: s.selected = (s.selected - 1 + n) % n
        case .right: s.selected = (s.selected + 1) % n
        case .up, .down: s.selected = overlay.cardAbove(s.selected, below: direction == .down) ?? s.selected
        }
        session = s
        overlay.select(s.selected)
    }

    /// Closes the selected tab and keeps the switcher up with the rest, the selection staying in
    /// place. With fewer than two tabs left there's nothing to switch to, and it goes.
    private func closeSelected() {
        guard var s = session, s.context.tabs.indices.contains(s.selected) else { return }
        frontCheck?.cancel()
        let tab = s.context.tabs.remove(at: s.selected)
        if s.front.contains(where: { $0.id == tab.id }) { s.front = s.context.tabs }
        // Safari's tab positions after it move up by one.
        for i in s.context.tabs.indices where s.context.tabs[i].index > tab.index { s.context.tabs[i].index -= 1 }
        store.markClosed(profile: s.context.profile, windowId: s.context.windowId, tabID: tab.id)
        bridge.close(tab: tab, profile: s.context.profile)
        guard s.context.tabs.count >= 2 else {
            keys?.endSession()
            cancel()
            return
        }
        s.selected = min(s.selected, s.context.tabs.count - 1)
        session = s
        pendingShow?.cancel()
        pendingShow = nil
        let frame = s.windowFrame ?? OverlayPanel.fallbackScreen?.visibleFrame ?? .zero
        overlay.show(tabs: s.context.tabs, profile: s.context.profile, selected: s.selected, over: frame, store: store)
        overlay.announceSelection(after: "Closed")
    }

    /// Mutes or unmutes the selected tab; the card shows it at once, ahead of Safari's update.
    private func toggleMute() {
        guard var s = session, s.context.tabs.indices.contains(s.selected) else { return }
        frontCheck?.cancel()
        if !overlay.isShown { show() }
        let muted = !(s.context.tabs[s.selected].muted ?? false)
        s.context.tabs[s.selected].muted = muted
        session = s
        let tab = s.context.tabs[s.selected]
        store.markMuted(profile: s.context.profile, windowId: s.context.windowId, tabID: tab.id, muted: muted)
        bridge.setMuted(tab: tab, profile: s.context.profile, muted: muted)
        overlay.refresh(tabs: s.context.tabs, profile: s.context.profile, store: store)
        overlay.announce(muted ? "Muted" : "Unmuted")
    }

    private func scheduleShow(after delay: TimeInterval) {
        guard session != nil, !overlay.isShown else { return }
        pendingShow?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.show() }
        pendingShow = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func show() {
        pendingShow?.cancel()
        pendingShow = nil
        guard let s = session, !overlay.isShown else { return }
        let frame = s.windowFrame ?? OverlayPanel.fallbackScreen?.visibleFrame ?? .zero
        overlay.show(tabs: s.context.tabs, profile: s.context.profile, selected: s.selected, over: frame, store: store)
    }

    private func commit() {
        pendingShow?.cancel()
        pendingShow = nil
        frontCheck?.cancel()
        // The switcher goes after Safari has been told to switch, not before.
        defer { overlay.hide() }
        guard let s = session else { return }
        session = nil
        guard s.selected > 0, s.selected < s.context.tabs.count else { return }
        let tab = s.context.tabs[s.selected]
        // The page in front may have changed since the switch began.
        let front = s.front + (store.tabs(profile: s.context.profile, windowId: s.context.windowId)?.prefix(1) ?? [])
        store.markActivated(profile: s.context.profile, windowId: s.context.windowId, tabID: tab.id)
        bridge.activate(tab: tab, front: front, profile: s.context.profile) { [weak self] in
            log.info("the tab isn't in the front window: Safari's own tab order")
            self?.store.reloadState()   // the tab wasn't activated after all
            self?.bridge.cycleInTabOrder(reverse: s.reverse)
        }
        SwitchCounter.increment()
    }

    func cancel() {
        pendingShow?.cancel()
        pendingShow = nil
        frontCheck?.cancel()
        overlay.hide()
        session = nil
    }
}
