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
        /// Control-/ while the switcher is up: search every open tab.
        case search
        case commit
        case cancel
        /// Control-1…9: switch to that Safari profile. Control-0: to the one before.
        case profile(Int)
        /// Shift-Command-C: copy the current page's URL.
        case copyLink
        /// Option-Shift-Command-C: copy it as a Markdown link, [title](url).
        case copyMarkdownLink
        /// Command-S, by the key that types S: collapse or open the vertical tabs.
        case toggleVerticalTabs(key: Int)
    }

    enum Direction { case left, right, up, down }

    private let onAction: (Action) -> Void
    private var handler: EventHandlerRef?
    private var tabRefs: [EventHotKeyRef] = []
    /// Escape, Return and arrows: registered only while a switch is in progress.
    private var sessionRefs: [EventHotKeyRef] = []
    /// W, M and /: the same, until a search makes them keys to type with.
    private var letterRefs: [EventHotKeyRef] = []
    private var profileRefs: [EventHotKeyRef] = []
    private var copyLinkRefs: [EventHotKeyRef] = []
    /// Holding Shift-Command-C copies once, until it's released.
    private var copyLinkDown = false
    private var verticalTabsRef: (hotKey: EventHotKeyRef, key: Int)?
    private var modifierPoll: DispatchSourceTimer?
    private var repeatTask: Task<Void, Never>?
    /// The held key the task repeats.
    private var repeatingKey: ID?

    private(set) var inSession = false
    /// The switcher is a search: letting go of Control doesn't switch, and it's up until something
    /// else ends the session.
    private var isSearching = false
    private var safariFrontmost = false
    private var ready = false

    private static let signature: OSType = 0x5442_4259 // 'TBBY'
    private enum ID: UInt32 {
        case tab = 1, shiftTab, escape, copyLink, enter, close, left, right, up, down
        case copyMarkdownLink = 20, mute, search, verticalTabs
        case profile0 = 30, profile1, profile2, profile3, profile4, profile5, profile6, profile7, profile8, profile9
    }
    private static let digitKeys = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
                                    kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]

    init(onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        installHandler()
        settingsObservation = Settings.observe { [weak self] _ in self?.updateRegistration() }
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(layoutChanged), name: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil)
    }

    private var settingsObservation: NotificationCenter.ObservationToken?

    /// C and S may be other keys now. The switcher's letters are looked up each time it opens.
    @objc private func layoutChanged() {
        guard !copyLinkRefs.isEmpty || verticalTabsRef != nil else { return }
        if let ref = verticalTabsRef { UnregisterEventHotKey(ref.hotKey) }
        verticalTabsRef = nil
        copyLinkRefs.forEach { UnregisterEventHotKey($0) }
        copyLinkRefs = []
        copyLinkDown = false
        updateRegistration()
    }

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
        // Digits are typed in a search, like letters.
        let wantProfiles = want && Settings.profileShortcuts && !isSearching
        if wantProfiles, profileRefs.isEmpty {
            profileRefs = Self.digitKeys.enumerated().compactMap { i, key in
                register(key, controlKey, ID(rawValue: ID.profile0.rawValue + UInt32(i))!)
            }
        } else if !wantProfiles, !profileRefs.isEmpty {
            profileRefs.forEach { UnregisterEventHotKey($0) }
            profileRefs = []
        }
        let wantCopyLink = want && Settings.copyLinkShortcut
        if wantCopyLink, copyLinkRefs.isEmpty {
            let c = Self.key(typing: "c", held: cmdKey)?.key ?? kVK_ANSI_C
            copyLinkRefs = [register(c, cmdKey | shiftKey, .copyLink),
                            register(c, cmdKey | shiftKey | optionKey, .copyMarkdownLink)].compactMap { $0 }
        } else if !wantCopyLink, !copyLinkRefs.isEmpty {
            copyLinkRefs.forEach { UnregisterEventHotKey($0) }
            copyLinkRefs = []
            copyLinkDown = false
        }
        // Doesn't need the extension. Without Accessibility it could do nothing: Safari keeps its Command-S.
        let wantVerticalTabs = safariFrontmost && Settings.verticalTabsShortcut && SafariBridge.accessibilityAllowed
        if wantVerticalTabs, verticalTabsRef == nil {
            let s = Self.key(typing: "s", held: cmdKey)?.key ?? kVK_ANSI_S
            verticalTabsRef = register(s, cmdKey, .verticalTabs).map { ($0, s) }
        } else if !wantVerticalTabs, let ref = verticalTabsRef {
            UnregisterEventHotKey(ref.hotKey)
            verticalTabsRef = nil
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
        // A press that was waiting as the search began was meant as a letter, not to close a tab.
        case (.close, true):
            guard inSession, !isSearching else { return }
            onAction(.close)
        case (.mute, true):
            guard inSession, !isSearching else { return }
            onAction(.mute)
        case (.search, true):
            guard inSession, !isSearching else { return }
            isSearching = true
            stopRepeat()
            letterRefs.forEach { UnregisterEventHotKey($0) }
            letterRefs = []
            updateRegistration()
            onAction(.search)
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
        case (.verticalTabs, true):
            guard !inSession, let ref = verticalTabsRef else { return }
            onAction(.toggleVerticalTabs(key: ref.key))
        case (_, true) where id.rawValue >= ID.profile0.rawValue:
            guard !inSession else { return }
            onAction(.profile(Int(id.rawValue - ID.profile0.rawValue)))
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
                                 (kVK_LeftArrow, .left), (kVK_RightArrow, .right), (kVK_UpArrow, .up), (kVK_DownArrow, .down)]
        sessionRefs = keys.compactMap { register($0.0, controlKey, $0.1) }
        letterRefs = [register(Self.key(typing: "w")?.key ?? kVK_ANSI_W, controlKey, .close),
                      register(Self.key(typing: "m")?.key ?? kVK_ANSI_M, controlKey, .mute),
                      register(kVK_ANSI_KeypadDivide, controlKey, .search)].compactMap { $0 }
        if let slash = Self.key(typing: "/"), let ref = register(slash.key, controlKey | slash.modifiers, .search) {
            letterRefs.append(ref)
        }
        // Control's release is what commits; poll it only while a switch is in progress.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self, self.inSession else { return }
            guard !CGEventSource.flagsState(.combinedSessionState).contains(.maskControl) else { return }
            if self.isSearching {
                // A search can stay up for long, but without Control its arrows are ordinary keys:
                // there's nothing left to watch, and Mission Control gets its own back at once.
                self.stopPolling()
                SystemShortcuts.resume()
            } else {
                self.end()
                self.onAction(.commit)
            }
        }
        timer.resume()
        modifierPoll = timer
    }

    private func stopPolling() {
        modifierPoll?.cancel()
        modifierPoll = nil
    }

    private func end() {
        inSession = false
        isSearching = false
        stopRepeat()
        stopPolling()
        (sessionRefs + letterRefs).forEach { UnregisterEventHotKey($0) }
        sessionRefs = []
        letterRefs = []
        SystemShortcuts.resume()
        updateRegistration()
    }

    // MARK: Keyboard layout

    /// The key that types `character` on the keyboard layout in use, and what's held with it: hot
    /// keys go by key, and "/" is Shift-7 in German, say. For a layout without it, the one macOS
    /// uses for shortcuts there. `held` is what's down as well: some layouts change with Command.
    static func key(typing character: String, held: Int = 0) -> (key: Int, modifiers: Int)? {
        for source in [TISCopyCurrentKeyboardLayoutInputSource(), TISCopyCurrentASCIICapableKeyboardLayoutInputSource()] {
            if let source = source?.takeRetainedValue(), let key = key(typing: character, held: held, on: source) { return key }
        }
        return nil
    }

    static func key(typing character: String, held: Int = 0, on source: TISInputSource) -> (key: Int, modifiers: Int)? {
        guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        return data.withUnsafeBytes { bytes in
            guard let layout = bytes.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return nil }
            for modifiers in [0, shiftKey, optionKey, shiftKey | optionKey] {
                // The main block only: the keypad's keys come after it.
                for key in 0...kVK_ANSI_Grave {
                    var dead: UInt32 = 0, length = 0, typed = [UniChar](repeating: 0, count: 4)
                    UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDown), UInt32((modifiers | held) >> 8), UInt32(LMGetKbdType()),
                                   OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, typed.count, &length, &typed)
                    if String(utf16CodeUnits: typed, count: length) == character { return (key, modifiers) }
                }
            }
            return nil
        }
    }

    // MARK: Key repeat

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
