import AppKit
import Carbon.HIToolbox

/// Control-Tab handling without Input Monitoring or Accessibility: Control-Tab and
/// Control-Shift-Tab are registered as system hot keys only while Safari is frontmost (so every
/// other app keeps its own Control-Tab), and the Control key is polled only while a switch is in
/// progress. Everything runs on the main thread.
final class KeyTap {
    enum Action {
        case begin(reverse: Bool)
        case step(reverse: Bool, isRepeat: Bool)
        case tabReleased
        /// An arrow key while the switcher is up.
        case move(Direction)
        /// Control-W while the switcher is up: close the selected tab.
        case close
        /// Control-M while the switcher is up: mute or unmute the selected tab.
        case mute
        case commit
        case cancel
        /// Control-1…9: switch to that Safari profile.
        case profile(Int)
        /// Shift-Command-C: copy the current page's URL.
        case copyLink
        /// Option-Shift-Command-C: copy it as a Markdown link, [title](url).
        case copyMarkdownLink
    }

    enum Direction { case left, right, up, down }

    private let onAction: (Action) -> Void
    private var handler: EventHandlerRef?
    private var tabRefs: [EventHotKeyRef] = []
    /// Escape, Return, arrows, W and M: registered only while a switch is in progress.
    private var sessionRefs: [EventHotKeyRef] = []
    private var profileRefs: [EventHotKeyRef] = []
    private var copyLinkRefs: [EventHotKeyRef] = []
    /// Holding Shift-Command-C copies once, until it's released.
    private var copyLinkDown = false
    private var modifierPoll: DispatchSourceTimer?
    private var repeatTask: Task<Void, Never>?
    /// The held key the task repeats.
    private var repeatingKey: ID?

    private(set) var inSession = false
    private var safariFrontmost = false
    private var ready = false

    private static let signature: OSType = 0x5442_4259 // 'TBBY'
    private enum ID: UInt32 {
        case tab = 1, shiftTab, escape, copyLink, enter, close, left, right, up, down
        case copyMarkdownLink = 20, mute
        case profile1 = 11, profile2, profile3, profile4, profile5, profile6, profile7, profile8, profile9
    }
    private static let digitKeys = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                                    kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    init(onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        installHandler()
        settingsObservation = Settings.observe { [weak self] _ in self?.updateRegistration() }
    }

    private var settingsObservation: NotificationCenter.ObservationToken?

    var isActive: Bool { !tabRefs.isEmpty }

    func setSafariFrontmost(_ value: Bool) {
        safariFrontmost = value
        if !value, inSession { end(); onAction(.cancel) }
        updateRegistration()
    }

    func setReady(_ value: Bool) {
        ready = value
        updateRegistration()
    }

    /// Ends the session from outside, e.g. after a click on the overlay.
    func endSession() { end() }

    // MARK: Hot keys

    private func installHandler() {
        var types = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        InstallEventHandler(GetEventDispatcherTarget(), { _, event, userData in
            guard let event, let userData else { return OSStatus(eventNotHandledErr) }
            var hotKey = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                              nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKey)
            let me = Unmanaged<KeyTap>.fromOpaque(userData).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            me.hotKey(ID(rawValue: hotKey.id), pressed: pressed)
            return noErr
        }, types.count, &types, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }

    private func register(_ key: Int, _ modifiers: Int, _ id: ID) -> EventHotKeyRef? {
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: Self.signature, id: id.rawValue),
                                         GetEventDispatcherTarget(), 0, &ref)
        if status != noErr { log.error("RegisterEventHotKey \(id.rawValue) failed: \(status)") }
        return ref
    }

    private func updateRegistration() {
        let want = safariFrontmost && ready
        if want, tabRefs.isEmpty {
            tabRefs = [register(kVK_Tab, controlKey, .tab), register(kVK_Tab, controlKey | shiftKey, .shiftTab)]
                .compactMap { $0 }
        } else if !want, !tabRefs.isEmpty, !inSession {
            tabRefs.forEach { UnregisterEventHotKey($0) }
            tabRefs = []
        }
        let wantProfiles = want && Settings.profileShortcuts
        if wantProfiles, profileRefs.isEmpty {
            profileRefs = Self.digitKeys.enumerated().compactMap { i, key in
                register(key, controlKey, ID(rawValue: ID.profile1.rawValue + UInt32(i))!)
            }
        } else if !wantProfiles, !profileRefs.isEmpty {
            profileRefs.forEach { UnregisterEventHotKey($0) }
            profileRefs = []
        }
        let wantCopyLink = want && Settings.copyLinkShortcut
        if wantCopyLink, copyLinkRefs.isEmpty {
            copyLinkRefs = [register(kVK_ANSI_C, cmdKey | shiftKey, .copyLink),
                            register(kVK_ANSI_C, cmdKey | shiftKey | optionKey, .copyMarkdownLink)].compactMap { $0 }
        } else if !wantCopyLink, !copyLinkRefs.isEmpty {
            copyLinkRefs.forEach { UnregisterEventHotKey($0) }
            copyLinkRefs = []
            copyLinkDown = false
        }
    }

    private func hotKey(_ id: ID?, pressed: Bool) {
        guard let id else { return }
        switch (id, pressed) {
        case (.tab, true), (.shiftTab, true):
            let reverse = id == .shiftTab
            if inSession {
                onAction(.step(reverse: reverse, isRepeat: false))
            } else {
                begin()
                onAction(.begin(reverse: reverse))
            }
            // With nothing to switch to, the action has already ended the session.
            if inSession { startRepeat(id) { .step(reverse: reverse, isRepeat: true) } }
        case (.tab, false), (.shiftTab, false):
            stopRepeat(id)
            if inSession { onAction(.tabReleased) }
        case (.escape, true):
            guard inSession else { return }
            end()
            onAction(.cancel)
        case (.escape, false):
            break
        case (.enter, true):
            guard inSession else { return }
            end()
            onAction(.commit)
        case (.close, true):
            guard inSession else { return }
            onAction(.close)
        case (.mute, true):
            guard inSession else { return }
            onAction(.mute)
        case (.left, true), (.right, true), (.up, true), (.down, true):
            guard inSession else { return }
            let direction: Direction = id == .left ? .left : id == .right ? .right : id == .up ? .up : .down
            onAction(.move(direction))
            startRepeat(id) { .move(direction) }
        case (.left, false), (.right, false), (.up, false), (.down, false):
            stopRepeat(id)
        case (.copyLink, false), (.copyMarkdownLink, false):
            copyLinkDown = false
        case (.copyLink, true), (.copyMarkdownLink, true):
            guard !inSession, !copyLinkDown else { return }
            copyLinkDown = true
            onAction(id == .copyLink ? .copyLink : .copyMarkdownLink)
        case (_, true) where id.rawValue >= ID.profile1.rawValue:
            guard !inSession else { return }
            onAction(.profile(Int(id.rawValue - ID.profile1.rawValue) + 1))
        default:
            break
        }
    }

    // MARK: Session

    private func begin() {
        inSession = true
        // Control is held throughout, so these are all Control-something.
        SystemShortcuts.suspendArrows()
        let keys: [(Int, ID)] = [(kVK_Escape, .escape), (kVK_Return, .enter), (kVK_ANSI_KeypadEnter, .enter),
                                 (kVK_ANSI_W, .close), (kVK_ANSI_M, .mute), (kVK_LeftArrow, .left), (kVK_RightArrow, .right),
                                 (kVK_UpArrow, .up), (kVK_DownArrow, .down)]
        sessionRefs = keys.compactMap { register($0.0, controlKey, $0.1) }
        // Control's release is what commits; poll it only while a switch is in progress.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.inSession else { return }
            if !CGEventSource.flagsState(.combinedSessionState).contains(.maskControl) {
                self.end()
                self.onAction(.commit)
            }
        }
        timer.resume()
        modifierPoll = timer
    }

    private func end() {
        inSession = false
        stopRepeat()
        modifierPoll?.cancel()
        modifierPoll = nil
        sessionRefs.forEach { UnregisterEventHotKey($0) }
        sessionRefs = []
        SystemShortcuts.resume()
        updateRegistration()
    }

    /// Hot keys don't auto-repeat, so holding Tab or an arrow is emulated at the user's key repeat
    /// rate. The last key pressed is the one that repeats.
    private func startRepeat(_ key: ID, action: @escaping () -> Action) {
        stopRepeat()
        repeatingKey = key
        let delay = Duration.seconds(NSEvent.keyRepeatDelay)
        let interval = Duration.seconds(max(NSEvent.keyRepeatInterval, 0.03))
        repeatTask = Task { [weak self] in
            let clock = ContinuousClock()
            var due = clock.now + delay
            while true {
                // Like a repeating timer: each step is due an interval after the last was, and
                // steps missed while the main thread was busy are skipped, not caught up.
                do { try await Task.sleep(until: due, tolerance: .zero, clock: clock) } catch { return }
                guard !Task.isCancelled, let self else { return }
                if self.inSession { self.onAction(action()) }
                repeat { due += interval } while due <= clock.now
            }
        }
    }

    /// Stops repeating; with a key, only if that key is the one repeating.
    private func stopRepeat(_ key: ID? = nil) {
        if let key, key != repeatingKey { return }
        repeatTask?.cancel()
        repeatTask = nil
        repeatingKey = nil
    }
}
