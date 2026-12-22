import AppKit
import Synchronization

/// Every Apple Event tabby sends Safari goes out from here, one at a time on a queue of its own,
/// so the main thread never waits on Safari, and a busy Safari never ties up a thread the rest of
/// the app's concurrency needs.
///
/// Events are built by hand instead of compiling AppleScript: on macOS 27 every AppleScript
/// compile runs an in-process XProtect scan whose YARA rules stay cached (~12 MB) for the process
/// lifetime.
actor SafariEvents {
    private let queue = DispatchSerialQueue(label: "dev.mano.tabby.safari", qos: .userInteractive)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    /// Whether macOS lets tabby control Safari, nil until known; kept in step with the main
    /// thread's `SafariBridge.automationAllowed`. Nothing is sent once it's false.
    nonisolated let allowed = Mutex<Bool?>(nil)
    /// Called when Safari turns an event away for lack of permission.
    nonisolated let onDenied = Mutex<(@Sendable () -> Void)?>(nil)

    // MARK: Tabs in the front window

    /// One round trip: Safari makes current the tab at `index` (1-based) only if it still shows
    /// `url`, and replies with an error when no tab matches.
    func switchTo(index: Int, url: String) -> Bool {
        let window = Self.frontWindow
        let match = Self.tab(where: [("pidx", NSAppleEventDescriptor(int32: Int32(index))),
                                     ("pURL", NSAppleEventDescriptor(string: url))], in: window)
        return perform(Self.set(Self.property("cTab", of: window), to: match))
    }

    /// Makes current the first tab that shows `url`, wherever it has moved to.
    func switchTo(url: String) -> Bool {
        let window = Self.frontWindow
        let match = Self.tab(where: [("pURL", NSAppleEventDescriptor(string: url))], in: window)
        return perform(Self.set(Self.property("cTab", of: window), to: match))
    }

    /// Every tab of the front window, left to right, in two round trips however many there are; nil
    /// if Safari couldn't be asked, or the tabs changed in between.
    func openTabs() -> [OpenTab]? {
        let tabs = Self.allTabs(of: Self.frontWindow)
        guard !Task.isCancelled, let titles = every("pnam", of: tabs),
              !Task.isCancelled, let urls = every("pURL", of: tabs), !urls.isEmpty else { return nil }
        return Self.tabs(titles, urls)
    }

    /// Every window with all its tabs, front to back and the hidden ones last, in five round trips
    /// however many there are; nil if Safari couldn't be asked, or something changed in between.
    func openWindows() -> [OpenWindow]? {
        let tabs = Self.allTabs(of: Self.allWindows)
        guard !Task.isCancelled, let ids = every("ID  "), let visible = every("pvis"), let inDock = every("pmnd"), !Task.isCancelled,
              let titles = every("pnam", of: tabs), !Task.isCancelled, let urls = every("pURL", of: tabs),
              !ids.isEmpty, [visible.count, inDock.count, titles.count, urls.count].allSatisfy({ $0 == ids.count }) else { return nil }
        var windows: [OpenWindow] = []
        for i in ids.indices {
            guard let tabs = Self.tabs(Self.items(titles[i]), Self.items(urls[i])) else { return nil }
            windows.append(OpenWindow(id: Int(ids[i].int32Value), tabs: tabs,
                                      isShown: visible[i].booleanValue || inDock[i].booleanValue))
        }
        let shown = windows.filter(\.isShown)
        return shown.isEmpty ? nil : shown + windows.filter { !$0.isShown }
    }

    private static func tabs(_ titles: [NSAppleEventDescriptor], _ urls: [NSAppleEventDescriptor]) -> [OpenTab]? {
        guard titles.count == urls.count else { return nil }
        return zip(titles, urls).map { OpenTab(title: text($0), url: text($1)) }
    }

    /// Makes a tab of another window current, as `switchTo(index:url:)` does, or the first one there
    /// that shows `url` if it has moved, and brings that window to the front.
    func switchTo(index: Int, url: String, inWindow id: Int) -> Bool {
        let window = Self.window(id), current = Self.property("cTab", of: window)
        let shows = ("pURL", NSAppleEventDescriptor(string: url))
        guard perform(Self.set(current, to: Self.tab(where: [("pidx", NSAppleEventDescriptor(int32: Int32(index))), shows], in: window)))
                || perform(Self.set(current, to: Self.tab(where: [shows], in: window))) else { return false }
        set("pmnd", of: id, to: NSAppleEventDescriptor(boolean: false))
        return setIndex(id, 1)
    }

    /// Closes the tab at `index` (1-based) only if it still shows `url`.
    func close(index: Int, url: String) -> Bool {
        let match = Self.tab(where: [("pidx", NSAppleEventDescriptor(int32: Int32(index))),
                                     ("pURL", NSAppleEventDescriptor(string: url))], in: Self.frontWindow)
        let close = Self.event("core", "clos")
        close.setParam(match, forKeyword: keyDirectObject)
        return perform(close)
    }

    /// Safari's ordinary next or previous tab.
    func cycle(reverse: Bool) {
        let window = Self.frontWindow
        guard let count = send(Self.countTabs(in: window))?.int32Value, count > 1,
              let current = send(Self.get(Self.property("pidx", of: Self.property("cTab", of: window))))?.int32Value
        else { return }
        let next = ((Int(current) - 1 + (reverse ? -1 : 1)) % Int(count) + Int(count)) % Int(count) + 1
        _ = send(Self.set(Self.property("cTab", of: window), to: Self.tab(next, of: window)))
    }

    /// The page in the front window, with its title if `title`; nil if Safari couldn't be asked, or
    /// the answer is no longer wanted.
    func currentPage(title wantsTitle: Bool) -> FrontPage? {
        let tab = Self.property("cTab", of: Self.frontWindow)
        guard !Task.isCancelled, let url = send(Self.get(Self.property("pURL", of: tab))), !Task.isCancelled else { return nil }
        let title = wantsTitle ? send(Self.get(Self.property("pnam", of: tab)))?.stringValue : nil
        return FrontPage(url: url.stringValue.flatMap { $0.isEmpty ? nil : $0 }, title: title)
    }

    // MARK: Windows

    /// Brings Safari in front of the other apps.
    func activate() { _ = perform(Self.event("misc", "actv")) }

    /// Every window's id, front to back, in one round trip.
    func windowIDs() -> [Int] { (every("ID  ") ?? []).map { Int($0.int32Value) } }

    /// Front to back; nil if Safari didn't answer. Seven round trips, whatever the number of windows.
    func windows() -> [SafariWindow]? {
        guard let ids = every("ID  ") else { return nil }
        if ids.isEmpty { return [] }
        let titles = every("pnam") ?? [], bounds = every("pbnd") ?? [], visible = every("pvis") ?? []
        let minimized = every("pmnd") ?? []
        let currentTabs = Self.property("cTab", of: Self.allWindows)
        let urls = every("pURL", of: currentTabs) ?? [], tabTitles = every("pnam", of: currentTabs) ?? []
        guard ids.count == titles.count, ids.count == bounds.count, ids.count == visible.count else {
            log.error("safari windows: \(ids.count) ids, \(titles.count) titles, \(bounds.count) bounds, \(visible.count) visible")
            return nil
        }
        return ids.indices.map { i in
            let inDock = i < minimized.count && minimized[i].booleanValue
            return SafariWindow(id: Int(ids[i].int32Value), title: titles[i].stringValue ?? "",
                                bounds: Self.rect(bounds[i]), visible: visible[i].booleanValue && !inDock,
                                url: i < urls.count ? urls[i].stringValue ?? "" : "",
                                tabTitle: i < tabTitles.count ? tabTitles[i].stringValue ?? "" : "", minimized: inDock)
        }
    }

    /// Shows `window` in place of `front` and hides `front`: the frame first, so nothing flashes.
    func swap(in window: SafariWindow, for front: SafariWindow) -> Bool {
        guard !Task.isCancelled else { return false }
        if window.bounds != front.bounds { setBounds(window.id, front.bounds) }
        guard reveal(window) else { return false }
        return setVisible(front.id, false)
    }

    /// Shows `window` where it is, in front of the others.
    func reveal(_ window: SafariWindow) -> Bool {
        guard !Task.isCancelled else { return false }
        if window.minimized { set("pmnd", of: window.id, to: NSAppleEventDescriptor(boolean: false)) }
        return setVisible(window.id, true) && setIndex(window.id, 1)
    }

    /// Whether a window has any tabs. Safari goes on listing some windows after they're closed, as
    /// hidden ones without tabs. True if Safari doesn't answer.
    func hasTabs(_ id: Int) -> Bool {
        (send(Self.countTabs(in: Self.window(id)))?.int32Value ?? 1) > 0
    }

    /// Brings a window the extension just opened to the front with `bounds`, and hides `front`, if
    /// there was one.
    func adopt(_ new: SafariWindow, bounds: CGRect, hiding front: Int?) -> Bool {
        guard !Task.isCancelled else { return false }
        if new.bounds != bounds { setBounds(new.id, bounds) }
        guard setIndex(new.id, 1) else { return false }
        return front.map { setVisible($0, false) } ?? true
    }

    /// Hides `ids` and brings `front` to the front.
    func hide(_ ids: [Int], keeping front: Int) {
        for id in ids { setVisible(id, false) }
        setIndex(front, 1)
    }

    /// Shows the windows among `ids` that still exist, keeping the front window in front. Returns
    /// the ones Safari showed.
    func show(_ ids: Set<Int>) -> Set<Int> {
        guard let windows = windows() else { return [] }
        let front = windows.first(where: \.visible)
        let shown = ids.intersection(windows.map(\.id)).filter { setVisible($0, true) }
        if let front { setIndex(front.id, 1) }  // shown windows come forward; keep the user's in front
        return shown
    }

    /// One property of every window (or of `object`); nil if Safari didn't answer.
    private func every(_ property: String, of object: NSAppleEventDescriptor = allWindows) -> [NSAppleEventDescriptor]? {
        guard let list = send(Self.get(Self.property(property, of: object))) else { return nil }
        // A reply that holds an error instead of a list: Safari has no such objects, or failed.
        if let error = list.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value {
            return error == Int32(errAENoSuchObject) ? [] : nil
        }
        return Self.items(list)
    }

    private static func items(_ list: NSAppleEventDescriptor) -> [NSAppleEventDescriptor] {
        (0..<list.numberOfItems).compactMap { list.atIndex($0 + 1) }
    }

    @discardableResult
    private func set(_ property: String, of id: Int, to value: NSAppleEventDescriptor) -> Bool {
        perform(Self.set(Self.property(property, of: Self.window(id)), to: value))
    }

    private func setBounds(_ id: Int, _ r: CGRect) {
        let list = NSAppleEventDescriptor.list()
        for (i, v) in [r.minX, r.minY, r.maxX, r.maxY].enumerated() {
            list.insert(NSAppleEventDescriptor(int32: Int32(v)), at: i + 1)
        }
        set("pbnd", of: id, to: list)
    }

    @discardableResult
    private func setVisible(_ id: Int, _ visible: Bool) -> Bool {
        set("pvis", of: id, to: NSAppleEventDescriptor(boolean: visible))
    }

    @discardableResult
    private func setIndex(_ id: Int, _ index: Int) -> Bool {
        set("pidx", of: id, to: NSAppleEventDescriptor(int32: Int32(index)))
    }

    // MARK: Sending

    /// Sends a command and reports whether Safari carried it out.
    private func perform(_ event: NSAppleEventDescriptor) -> Bool {
        guard allowed.withLock({ $0 }) != false else { return false }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            let error = reply.paramDescriptor(forKeyword: keyErrorNumber)?.int32Value ?? 0
            if error != 0 { log.info("apple event refused: \(error)") }
            return error == 0
        } catch {
            failed(error)
            return false
        }
    }

    /// The reply's direct object (or the whole reply); nil if Safari couldn't be asked.
    private func send(_ event: NSAppleEventDescriptor) -> NSAppleEventDescriptor? {
        guard allowed.withLock({ $0 }) != false else { return nil }
        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: 1)
            return reply.paramDescriptor(forKeyword: keyDirectObject) ?? reply
        } catch {
            failed(error)
            return nil
        }
    }

    private func failed(_ error: any Error) {
        let code = (error as NSError).code
        if code == Int(errAEEventNotPermitted) {
            allowed.withLock { $0 = false }
            onDenied.withLock { $0 }?()
        }
        log.error("apple event failed: \(code)")
    }

    // MARK: Building events

    nonisolated static let bundleID = "com.apple.Safari"

    nonisolated static func code(_ s: String) -> FourCharCode {
        s.utf8.reduce(0) { ($0 << 8) | FourCharCode($1) }
    }

    nonisolated static func specifier(_ want: String, form: String, data: NSAppleEventDescriptor,
                                      in container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let spec = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeObjectSpecifier)!
        spec.setDescriptor(NSAppleEventDescriptor(typeCode: code(want)), forKeyword: AEKeyword(keyAEDesiredClass))
        spec.setDescriptor(NSAppleEventDescriptor(enumCode: code(form)), forKeyword: AEKeyword(keyAEKeyForm))
        spec.setDescriptor(data, forKeyword: AEKeyword(keyAEKeyData))
        spec.setDescriptor(container, forKeyword: AEKeyword(keyAEContainer))
        return spec
    }

    nonisolated private static var frontWindow: NSAppleEventDescriptor {
        specifier("cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: .null())
    }

    nonisolated private static var all: NSAppleEventDescriptor {
        NSAppleEventDescriptor(descriptorType: typeAbsoluteOrdinal, bytes: [kAEAll], length: MemoryLayout<OSType>.size)!
    }

    nonisolated private static var allWindows: NSAppleEventDescriptor {
        specifier("cwin", form: "indx", data: all, in: .null())
    }

    nonisolated private static func allTabs(of window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("bTab", form: "indx", data: all, in: window)
    }

    nonisolated private static func window(_ id: Int) -> NSAppleEventDescriptor {
        specifier("cwin", form: "ID  ", data: NSAppleEventDescriptor(int32: Int32(id)), in: .null())
    }

    nonisolated private static func tab(_ index: Int, of window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("bTab", form: "indx", data: NSAppleEventDescriptor(int32: Int32(index)), in: window)
    }

    /// `first tab of window whose p1 = v1 and p2 = v2 …`, resolved by Safari in one request.
    nonisolated static func tab(where tests: [(property: String, value: NSAppleEventDescriptor)],
                                in window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let examined = NSAppleEventDescriptor(descriptorType: typeObjectBeingExamined, data: nil)!
        let terms = NSAppleEventDescriptor.list()
        for (i, test) in tests.enumerated() {
            let comparison = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeCompDescriptor)!
            comparison.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(kAEEquals)), forKeyword: AEKeyword(keyAECompOperator))
            comparison.setDescriptor(property(test.property, of: examined), forKeyword: AEKeyword(keyAEObject1))
            comparison.setDescriptor(test.value, forKeyword: AEKeyword(keyAEObject2))
            terms.insert(comparison, at: i + 1)
        }
        let all = NSAppleEventDescriptor.record().coerce(toDescriptorType: typeLogicalDescriptor)!
        all.setDescriptor(NSAppleEventDescriptor(enumCode: OSType(kAEAND)), forKeyword: AEKeyword(keyAELogicalOperator))
        all.setDescriptor(terms, forKeyword: AEKeyword(keyAELogicalTerms))
        let matching = specifier("bTab", form: "test", data: all, in: window)
        return specifier("bTab", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: matching)
    }

    nonisolated static func property(_ name: String, of object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        specifier("prop", form: "prop", data: NSAppleEventDescriptor(typeCode: code(name)), in: object)
    }

    nonisolated static func event(_ eventClass: String, _ id: String) -> NSAppleEventDescriptor {
        NSAppleEventDescriptor(eventClass: code(eventClass), eventID: code(id),
                               targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: bundleID),
                               returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
    }

    nonisolated static func get(_ object: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "getd")
        e.setParam(object, forKeyword: keyDirectObject)
        return e
    }

    nonisolated static func set(_ object: NSAppleEventDescriptor, to value: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "setd")
        e.setParam(object, forKeyword: keyDirectObject)
        e.setParam(value, forKeyword: code("data"))
        return e
    }

    nonisolated private static func countTabs(in window: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let e = event("core", "cnte")
        e.setParam(window, forKeyword: keyDirectObject)
        e.setParam(NSAppleEventDescriptor(typeCode: code("bTab")), forKeyword: code("kocl"))
        return e
    }

    /// A title or address; empty for a tab without one, whose "missing value" would read "msng".
    nonisolated static func text(_ d: NSAppleEventDescriptor) -> String {
        d.descriptorType == typeType ? "" : d.stringValue ?? ""
    }

    /// Safari reports bounds as a rectangle descriptor (top, left, bottom, right), or as a list
    /// {left, top, right, bottom} when coerced.
    nonisolated static func rect(_ d: NSAppleEventDescriptor) -> CGRect {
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
}

/// One Safari window, as its Apple Events describe it.
nonisolated struct SafariWindow: Sendable {
    let id: Int
    let title: String
    let bounds: CGRect   // top-left origin, as Safari reports it
    let visible: Bool    // on screen: neither hidden nor in the Dock
    let url: String
    let tabTitle: String
    /// In the Dock.
    var minimized = false

    /// "me — Page" -> "me". Safari puts the profile's name first once there's more than one.
    var profileName: String? {
        guard !tabTitle.isEmpty, title.hasSuffix(" — " + tabTitle) else { return nil }
        let name = String(title.dropLast(tabTitle.count + 3))
        return name.isEmpty ? nil : name
    }
}

/// The page in Safari's front window, as Safari itself answers.
nonisolated struct FrontPage: Equatable, Sendable {
    /// nil for a page without an address, such as the Start Page.
    var url: String?
    var title: String?

    /// Whether this is the page of `tab`, as the extension last reported it. Its address or its
    /// title is enough: right after a page loads, the report can still be a moment behind on one.
    func matches(_ tab: TabInfo) -> Bool {
        (!tab.url.isEmpty && tab.url == url) || (!tab.title.isEmpty && tab.title == title)
    }

    /// Whether this can be the page of one of `tabs`. A tab the extension may not read (a site
    /// without website access, the Start Page) has neither address nor title, and can't be ruled out.
    func canBe(oneOf tabs: [TabInfo]) -> Bool {
        tabs.contains { matches($0) || ($0.url.isEmpty && $0.title.isEmpty) }
    }

    /// Whether the front window is one the extension can't see: its page is neither that of the
    /// window tabby took it for, whose tab in front is `current`, nor that of any window it knows.
    func isUnknown(current: TabInfo, known: [TabInfo]) -> Bool {
        guard url != nil || title != nil else { return false }   // nothing to go by
        return !canBe(oneOf: [current]) && !known.contains(where: matches)
    }

    /// What Shift-Command-C copies: Safari's own answer, even when it's that the page has no
    /// address. The extension's report of the window counts only when Safari couldn't be asked.
    static func toCopy(safari: FrontPage?, reported: TabInfo?) -> FrontPage {
        guard let safari else { return FrontPage(url: reported?.url, title: reported?.title) }
        let title = safari.title ?? (reported?.url == safari.url ? reported?.title : nil)
        return FrontPage(url: safari.url, title: title)
    }
}
