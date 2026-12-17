import AppKit

/// The switcher's state machine, on the main thread, driven by KeyTap actions.
///
/// - Control-Tab tapped quickly: switch straight to the previous tab, with no overlay.
/// - Control held after Tab is released (short grace), or Tab held: show the overlay.
/// - Tab / Shift-Tab (or arrows), including key repeat: move the selection, wrapping around.
/// - Pointer: moving over a card selects it; clicking switches to it.
/// - Control released or Return: switch to the selection. Esc: cancel.
final class SwitchController {
    private struct Session {
        var context: TabStore.Context
        var selected: Int
        var windowFrame: NSRect?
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
            self.session?.selected = index
            self.overlay.select(index)
        }
    }

    func handle(_ action: KeyTap.Action) {
        switch action {
        case .begin(let reverse): begin(reverse: reverse)
        case .step(let reverse, let isRepeat): step(reverse: reverse, isRepeat: isRepeat)
        case .tabReleased: scheduleShow(after: releaseGrace)
        case .commit: commit()
        case .cancel: cancel()
        case .profile, .copyLink: break
        }
    }

    /// Called when state or thumbnails change, to keep a visible overlay current.
    func storeChanged() {
        guard let s = session, overlay.isShown else { return }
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
            keys?.endSession()
            bridge.cycleInTabOrder(reverse: reverse)
            return
        }
        context.tabs = Array(context.tabs.prefix(Settings.historySize))
        session = Session(context: context, selected: reverse ? context.tabs.count - 1 : 1, windowFrame: window?.frame)
        scheduleShow(after: holdDelay)
        bridge.requestCapture()
    }

    private func step(reverse: Bool, isRepeat: Bool) {
        guard var s = session else { return }
        let n = s.context.tabs.count
        // The first auto-repeat of a held Tab only reveals the overlay; later repeats cycle.
        if !(isRepeat && !overlay.isShown) {
            s.selected = ((s.selected + (reverse ? -1 : 1)) % n + n) % n
        }
        session = s
        if overlay.isShown {
            overlay.select(s.selected)
        } else {
            show()
        }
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
        let frame = s.windowFrame ?? NSScreen.main?.visibleFrame ?? .zero
        overlay.show(tabs: s.context.tabs, profile: s.context.profile, selected: s.selected, over: frame, store: store)
    }

    private func commit() {
        pendingShow?.cancel()
        pendingShow = nil
        overlay.hide()
        guard let s = session else { return }
        session = nil
        guard s.selected > 0, s.selected < s.context.tabs.count else { return }
        let tab = s.context.tabs[s.selected]
        store.markActivated(profile: s.context.profile, windowId: s.context.windowId, tabID: tab.id)
        // While the switcher animates away, keep the main thread free for it.
        bridge.activate(tab: tab, profile: s.context.profile, inBackground: Settings.switcherAnimation != .none)
        SwitchCounter.increment()
    }

    func cancel() {
        pendingShow?.cancel()
        pendingShow = nil
        overlay.hide()
        session = nil
    }
}
