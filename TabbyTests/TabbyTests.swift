import AppKit
import CryptoKit
import IOSurface
import Testing
@testable import tabby

/// The updater compares dotted versions; a wrong answer means offering a downgrade, or never updating.
@MainActor struct VersionTests {
    @Test(arguments: [("1.5.1", "1.5.0"), ("1.10.0", "1.9.9"), ("2.0", "1.99.99"), ("1.5.0.1", "1.5")])
    func newer(_ version: String, than current: String) {
        #expect(Updater.isNewer(version, than: current))
    }

    @Test(arguments: [("1.5.0", "1.5.0"), ("1.5", "1.5.0"), ("1.4.9", "1.5.0"), ("1.9.9", "1.10.0")])
    func sameOrOlder(_ version: String, than current: String) {
        #expect(!Updater.isNewer(version, than: current))
    }
}

/// The switcher's grid: one row while cards stay big, a centred short last row otherwise.
@MainActor struct SwitcherLayoutTests {
    private let metrics = OverlayPanel.Metrics(user: 1)

    @Test func oneRowWhenThereIsRoom() {
        let grid = metrics.grid(count: 5, in: NSSize(width: 1600, height: 1000))
        #expect(grid.rows == 1)
        #expect(grid.columns == 5)
        #expect(grid.cardWidth == metrics.maxCardWidth.rounded(.down))
    }

    @Test func rowsWhenNarrow() {
        let grid = metrics.grid(count: 16, in: NSSize(width: 900, height: 1000))
        #expect(grid.rows > 1)
        #expect(grid.rows * grid.columns >= 16)
        #expect((grid.rows - 1) * grid.columns < 16, "no empty rows")
        #expect(grid.cardWidth >= metrics.minCardWidth)
    }

    @Test func cardsNeverShrinkBelowTheMinimum() {
        let grid = metrics.grid(count: 16, in: NSSize(width: 200, height: 150))
        #expect(grid.cardWidth == metrics.minCardWidth)
    }

    @Test func rowRangesAndCentredLastRow() {
        let layout = SwitcherLayout(metrics: metrics, count: 7, grid: (rows: 2, columns: 4, cardWidth: 150))
        #expect(layout.rowRanges == [0..<4, 4..<7])
        let frames = layout.cardFrames
        #expect(frames.count == 7)
        // The short row is inset by half a card on each side.
        #expect(abs(frames[4].minX - frames[0].minX - 75) < 0.001)
        #expect(abs(frames[4].minY - frames[0].minY - layout.cardHeight) < 0.001)
        // Cards sit edge to edge.
        #expect(abs(frames[1].minX - frames[0].maxX) < 0.001)
        #expect(abs(layout.size.width - (2 * metrics.outerPadding + 4 * 150)) < 0.001)
    }
}

/// Profile names come from Safari's window titles, "name — page".
@MainActor struct ProfileTitleTests {
    private func window(title: String, tab: String) -> SafariWindow {
        SafariWindow(id: 1, title: title, bounds: .zero, visible: true, url: "", tabTitle: tab)
    }

    @Test func profileNameFromTitle() {
        #expect(window(title: "me — Example Domain", tab: "Example Domain").profileName == "me")
        #expect(window(title: "Work Stuff — A — B", tab: "A — B").profileName == "Work Stuff")
    }

    @Test func noProfileName() {
        // One profile only: Safari shows just the page title.
        #expect(window(title: "Example Domain", tab: "Example Domain").profileName == nil)
        #expect(window(title: "me — Example", tab: "").profileName == nil)
        #expect(window(title: " — Example", tab: "Example").profileName == nil)
    }

    @Test func boundsDescriptors() throws {
        // A list, {left, top, right, bottom}, as Safari's bounds coerce to.
        let list = NSAppleEventDescriptor.list()
        for (i, v) in [10, 20, 810, 620].enumerated() { list.insert(NSAppleEventDescriptor(int32: Int32(v)), at: i + 1) }
        #expect(SafariEvents.rect(list) == CGRect(x: 10, y: 20, width: 800, height: 600))
        // A QuickDraw rectangle, (top, left, bottom, right).
        var edges: [Int16] = [20, 10, 620, 810]
        let qd = try #require(NSAppleEventDescriptor(descriptorType: typeQDRectangle, bytes: &edges, length: 8))
        #expect(SafariEvents.rect(qd) == CGRect(x: 10, y: 20, width: 800, height: 600))
    }
}

/// "Switched tabs N times" never overstates when it abbreviates.
@MainActor struct SwitchCounterTests {
    @Test(.enabled(if: Locale.current.decimalSeparator == ".", "formats depend on the locale"))
    func abbreviationRoundsDown() {
        #expect(SwitchCounter.abbreviated(1_234_999, decimals: 3) == "1.234 mil")
        #expect(SwitchCounter.abbreviated(1_999, decimals: 0) == "1k")
        #expect(SwitchCounter.abbreviated(999) == SwitchCounter.exact(999))
        #expect(SwitchCounter.abbreviated(2_500_000_000, decimals: 1) == "2.5 bil")
    }
}

/// The glass tint follows the page behind the switcher.
@MainActor struct GlassTests {
    private func image(gray: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
        return ctx.makeImage()!
    }

    @Test func lightness() {
        #expect(Glass.lightness(of: image(gray: 0)) == 0)
        #expect(Glass.lightness(of: image(gray: 1)) == 1)
        let mid = Glass.lightness(of: image(gray: 0.55))
        #expect(mid > 0.4 && mid < 0.6)
    }

    /// A thumbnail's surface holds the picture as it was: size, pixels (top row first) and colours.
    @Test func thumbnailSurface() throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
        let ctx = try #require(CGContext(data: nil, width: 33, height: 20, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        ctx.setFillColor(CGColor(colorSpace: space, components: [1, 0, 0, 1])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 33, height: 20))
        ctx.setFillColor(CGColor(colorSpace: space, components: [0, 0, 1, 1])!)
        ctx.fill(CGRect(x: 0, y: 10, width: 33, height: 10))   // the top half
        let image = try #require(ctx.makeImage())
        let thumbnail = try #require(Thumbnail(image))
        let surface = thumbnail.surface
        #expect(surface.width == 33 && surface.height == 20)
        #expect(thumbnail.lightness == Glass.lightness(of: image))
        #expect(IOSurfaceCopyValue(surface, kIOSurfaceColorSpace) != nil)
        surface.lock(options: .readOnly, seed: nil)
        defer { surface.unlock(options: .readOnly, seed: nil) }
        func bgr(row: Int) -> [UInt8] {
            let start = surface.baseAddress + row * surface.bytesPerRow + 32 * 4   // the last column
            return (0..<3).map { start.load(fromByteOffset: $0, as: UInt8.self) }
        }
        #expect(bgr(row: 0) == [255, 0, 0])
        #expect(bgr(row: 19) == [0, 0, 255])
    }

    @Test func mix() {
        #expect(Glass.mix(0.5, 0.16, 0) == 0.5)
        #expect(abs(Glass.mix(0.5, 0.16, 1) - 0.16) < 1e-9)
    }
}

/// Raw Apple Events are built by hand; the four-character codes must come out right.
@MainActor struct AppleEventTests {
    @Test func fourCharCodes() {
        #expect(SafariEvents.code("core") == 0x636F_7265)
        #expect(SafariEvents.code("ID  ") == 0x4944_2020)
    }

    @Test func propertySpecifier() {
        let window = SafariEvents.specifier("cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: .null())
        let url = SafariEvents.property("pURL", of: window)
        #expect(url.descriptorType == typeObjectSpecifier)
        #expect(url.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue == SafariEvents.code("pURL"))
        #expect(url.forKeyword(AEKeyword(keyAEContainer))?.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue
                == SafariEvents.code("cwin"))
    }
}

/// Which window's history the switcher shows, and the optimistic edits made before Safari reports back.
@MainActor struct TabStoreTests {
    private func tab(_ id: Int, _ title: String, index: Int) -> TabInfo {
        TabInfo(id: id, title: title, url: "https://example.com/\(id)", index: index)
    }

    /// Two profiles, "me" focused more recently; each window's tabs most recent first.
    private func store() -> TabStore {
        TabStore(states: [
            ProfileState(profile: "me", focusedWindowId: 1, focusedAt: 200, updatedAt: 200, windows: [
                WindowState(id: 1, tabs: [tab(10, "Mail", index: 0), tab(11, "News", index: 2), tab(12, "Docs", index: 1)]),
                WindowState(id: 2, tabs: [tab(20, "Maps", index: 0), tab(21, "Music", index: 1)]),
            ]),
            ProfileState(profile: "work", focusedWindowId: 3, focusedAt: 100, updatedAt: 100, windows: [
                WindowState(id: 3, tabs: [tab(30, "Tickets", index: 0), tab(31, "Wiki", index: 1)]),
            ]),
        ])
    }

    @Test func contextMatchesTheWindowTitle() throws {
        let store = store()
        let maps = try #require(store.context(windowTitle: "Maps"))
        #expect(maps.profile == "me")
        #expect(maps.windowId == 2)
        let tickets = try #require(store.context(windowTitle: "Tickets"))
        #expect(tickets.profile == "work")
        #expect(tickets.tabs.map(\.id) == [30, 31])
    }

    @Test(arguments: [nil, "", "Not a tab"])
    func contextFallsBackToTheMostRecentlyFocusedWindow(title: String?) throws {
        let context = try #require(store().context(windowTitle: title))
        #expect(context.profile == "me")
        #expect(context.windowId == 1)
    }

    @Test func contextMatchesATitleThatStartsWithTheProfileName() throws {
        let store = store()
        let tickets = try #require(store.context(windowTitle: "work — Tickets"))
        #expect(tickets.profile == "work")
        #expect(tickets.windowId == 3)
        #expect(try #require(store.context(windowTitle: "me — Maps")).windowId == 2)
    }

    /// Safari reports no focused window while another app is in front, and for a moment after
    /// it comes back; tabs it loads ahead of time are in window -1.
    @Test func contextKeepsTheLastFocusedWindowWhileSafariReportsNone() throws {
        let store = store()
        store.update([
            ProfileState(profile: "me", focusedWindowId: -1, focusedAt: 200, updatedAt: 300, windows: [
                WindowState(id: 1, tabs: [tab(10, "Mail", index: 0), tab(11, "News", index: 2)]),
                WindowState(id: -1, tabs: [tab(40, "Preloaded", index: 0)]),
            ]),
            ProfileState(profile: "work", focusedWindowId: -1, focusedAt: 100, updatedAt: 300, windows: [
                WindowState(id: 3, tabs: [tab(30, "Tickets", index: 0), tab(31, "Wiki", index: 1)]),
            ]),
        ])
        let context = try #require(store.context(windowTitle: nil))
        #expect(context.profile == "me")
        #expect(context.windowId == 1)
        // The window has closed since.
        store.update([ProfileState(profile: "me", focusedWindowId: -1, focusedAt: 200, updatedAt: 400, windows: [
            WindowState(id: -1, tabs: [tab(40, "Preloaded", index: 0)]),
        ])])
        #expect(store.context(windowTitle: nil) == nil)
    }

    @Test func stateFromTheExtension() throws {
        let json = #"{"profile":"default","focusedWindowId":1,"focusedAt":5,"updatedAt":150,"version":"1.0","windows":[{"id":1,"tabs":[]},{"id":2,"private":true,"tabs":[{"id":3,"title":"T","url":"u","index":0,"icon":null,"audible":false,"muted":false}]}]}"#
        let state = try JSONDecoder().decode(ProfileState.self, from: Data(json.utf8))
        #expect(state.windows.map(\.isPrivate) == [nil, true])
        let store = TabStore(states: [state])
        #expect(!store.hasExtension(otherThan: "1.0", since: 100))
        #expect(store.hasExtension(otherThan: "1.1", since: 100))
        // Not from this Safari session, or Safari isn't running.
        #expect(!store.hasExtension(otherThan: "1.1", since: 200))
        #expect(!store.hasExtension(otherThan: "1.1", since: 0))
        // An extension from before versions were reported.
        let old = try JSONDecoder().decode(ProfileState.self, from: Data(json.replacingOccurrences(of: #""version":"1.0","#, with: "").utf8))
        #expect(TabStore(states: [old]).hasExtension(otherThan: "1.0", since: 100))
    }

    @Test func noContextWithoutState() {
        #expect(TabStore(states: []).context(windowTitle: "Mail") == nil)
    }

    @Test func markClosedDropsTheTabAndShiftsLaterIndices() {
        let store = store()
        store.markClosed(profile: "me", windowId: 1, tabID: 12)
        let tabs = store.tabs(profile: "me", windowId: 1) ?? []
        #expect(tabs.map(\.id) == [10, 11])
        #expect(tabs.map(\.index) == [0, 1])
        store.markClosed(profile: "me", windowId: 1, tabID: 99)
        store.markClosed(profile: "nobody", windowId: 1, tabID: 10)
        #expect(store.tabs(profile: "me", windowId: 1)?.map(\.id) == [10, 11])
    }

    @Test func markActivatedMovesTheTabToTheFront() {
        let store = store()
        store.markActivated(profile: "me", windowId: 1, tabID: 12)
        #expect(store.tabs(profile: "me", windowId: 1)?.map(\.id) == [12, 10, 11])
        #expect(store.tabs(profile: "me", windowId: 2)?.map(\.id) == [20, 21])
    }

    @Test func markMuted() {
        let store = store()
        store.markMuted(profile: "work", windowId: 3, tabID: 31, muted: true)
        #expect(store.tabs(profile: "work", windowId: 3)?.map(\.muted) == [nil, true])
        store.markMuted(profile: "work", windowId: 3, tabID: 31, muted: false)
        #expect(store.tabs(profile: "work", windowId: 3)?.map(\.muted) == [nil, false])
    }
}

/// What VoiceOver reads for a card.
@MainActor struct SwitcherCardTests {
    @Test func spoken() {
        var tab = TabInfo(id: 1, title: "Radio", url: "https://example.com", index: 0)
        #expect(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken == "Radio")
        tab.audible = true
        #expect(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken == "Radio, playing audio")
        tab.muted = true
        #expect(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken == "Radio, muted")
        tab.title = ""
        #expect(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken == "example.com, muted")
    }
}

/// ⌥⇧⌘C's `[title](url)`, safe to paste into Markdown.
@MainActor struct MarkdownLinkTests {
    @Test(arguments: [
        ("Example", "https://example.com/a", "[Example](https://example.com/a)"),
        // Brackets and backslashes in the title are escaped.
        ("a [b] \\ c", "https://x.org", "[a \\[b\\] \\\\ c](https://x.org)"),
        // An untitled page shows its URL; newlines become spaces.
        ("  ", "https://x.org", "[https://x.org](https://x.org)"),
        ("one\ntwo", "https://x.org", "[one two](https://x.org)"),
        // URLs with spaces or parentheses go in angle brackets.
        ("Wiki", "https://en.wikipedia.org/wiki/Tab_(GUI)", "[Wiki](<https://en.wikipedia.org/wiki/Tab_(GUI)>)"),
        ("x", "https://x.org/a b<c>", "[x](<https://x.org/a b%3Cc%3E>)"),
    ])
    func make(title: String, url: String, expected: String) {
        #expect(MarkdownLink.make(title: title, url: url) == expected)
    }
}

/// Settings changes reach observers at once, on the main actor.
@MainActor struct SettingsTests {
    @Test func changesAreObservedSynchronously() {
        var seen = 0
        let token = Settings.observe { _ in seen += 1 }
        defer { NotificationCenter.default.removeObserver(token) }
        NotificationCenter.default.post(Settings.Changed())
        #expect(seen == 1)
        NotificationCenter.default.post(Settings.Changed())
        #expect(seen == 2)
    }
}

@MainActor struct WindowRequestTests {
    @Test func retriesSpanPortReconnectAndStopAtDeadline() {
        var request = ProfileSwitcher.WindowRequest()
        #expect(request.action(after: .milliseconds(50)) == .wait)
        #expect(request.action(after: .milliseconds(600)) == .retry)
        #expect(request.action(after: .milliseconds(650)) == .wait)
        #expect(request.action(after: .milliseconds(2500)) == .retry)
        #expect(request.action(after: .milliseconds(4500)) == .retry)
        #expect(request.action(after: .milliseconds(5500)) == .wait)
        #expect(request.action(after: .milliseconds(6000)) == .timeout)
    }

    @Test func latePollDoesNotSendAnotherRequest() {
        var request = ProfileSwitcher.WindowRequest()
        #expect(request.action(after: .milliseconds(7000)) == .timeout)
    }
}

@MainActor struct SealedTests {
    @Test func onlyThePrivateKeyOpensAFileAndOnlyUnderItsName() throws {
        let key = Sealed.PrivateKey()
        let page = Data(#"{"title":"a private search"}"#.utf8)
        let sealed = try Sealed.seal(page, to: key.publicKey, as: "state/default.json")
        #expect(Sealed.isSealed(sealed))
        #expect(sealed.range(of: Data("search".utf8)) == nil)
        #expect(try Sealed.open(sealed, with: key, as: "state/default.json") == page)
        // Sealed afresh each time; closed to another key, another name, a changed or unsealed file.
        #expect(try Sealed.seal(page, to: key.publicKey, as: "state/default.json") != sealed)
        #expect(throws: (any Error).self) { try Sealed.open(sealed, with: Sealed.PrivateKey(), as: "state/default.json") }
        #expect(throws: (any Error).self) { try Sealed.open(sealed, with: key, as: "state/other.json") }
        var changed = sealed
        changed[changed.count - 1] ^= 1
        #expect(throws: (any Error).self) { try Sealed.open(changed, with: key, as: "state/default.json") }
        #expect(throws: (any Error).self) { try Sealed.open(page, with: key, as: "state/default.json") }
        #expect(!Sealed.isSealed(page))
    }

    @Test func iconNamesNeedTheKey() {
        let vault = Vault(key: Sealed.PrivateKey())
        let name = Sealed.iconName("https://example.com/favicon.ico", key: vault.iconNamesKey)
        #expect(name.count == 24)
        #expect(name == Sealed.iconName("https://example.com/favicon.ico", key: vault.iconNamesKey))
        #expect(name != Sealed.iconName("https://example.com/favicon.ico", key: Vault(key: Sealed.PrivateKey()).iconNamesKey))
        #expect(Set(vault.handlerKeys.keys) == ["key", "names"])
    }

    /// A 1.11 file: sealed to the key, without a name.
    private func old(_ data: Data, to key: Sealed.PublicKey) throws -> Data {
        var sender = try HPKE.Sender(recipientKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: Data("dev.mano.tabby container v1".utf8))
        let sealed = try sender.seal(data)
        return Sealed.oldMagic + sender.encapsulatedKey + sealed
    }

    @Test func vaultReadsOnlyWhatWasSealedForThatFile() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .appending(path: "state", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let vault = Vault(key: Sealed.PrivateKey())
        let exists = { (file: URL) in FileManager.default.fileExists(atPath: file.path) }
        let text = Data("tabs".utf8)

        let good = dir.appending(path: "good.json")
        try #require(vault.seal(text, for: good)).write(to: good)
        #expect(vault.read(good) == text)

        // Not sealed, sealed to a lost key, or moved from another name: deleted, not read.
        let plain = dir.appending(path: "plain.json"), lost = dir.appending(path: "lost.json"), moved = dir.appending(path: "moved.json")
        try text.write(to: plain)
        try Sealed.seal(text, to: Sealed.PrivateKey().publicKey, as: "state/lost.json").write(to: lost)
        try FileManager.default.copyItem(at: good, to: moved)
        var unopenable = 0
        for file in [plain, lost, moved] {
            #expect(vault.read(file, old: true) { unopenable += 1 } == nil)
            #expect(!exists(file))
        }
        #expect(unopenable == 2)

        // A 1.11 file is read where that's allowed, and sealed again under its name.
        let before = dir.appending(path: "before.json")
        try old(text, to: vault.key.publicKey).write(to: before)
        #expect(vault.read(before, old: true) == text)
        #expect(Sealed.isSealed(try Data(contentsOf: before)))
        #expect(vault.read(before) == text)
        try old(text, to: vault.key.publicKey).write(to: before)
        #expect(vault.read(before) == nil)
        #expect(!exists(before))
    }

    @Test func iconsAreDrawnAgainAsSmallPNGs() throws {
        let big = NSImage(size: NSSize(width: 400, height: 200), flipped: false) { rect in
            NSColor.systemRed.setFill(); rect.fill(); return true
        }
        let tiff = try #require(big.tiffRepresentation)
        let png = try #require(IconImage.png(from: tiff))
        #expect(IconImage.isPNG(png) && !IconImage.isPNG(tiff))
        let drawn = try #require(NSBitmapImageRep(data: png))
        #expect(max(drawn.pixelsWide, drawn.pixelsHigh) <= IconImage.maxPixels)
        #expect(drawn.pixelsWide == 2 * drawn.pixelsHigh)
        #expect(IconImage.png(from: Data("<html>not an image</html>".utf8)) == nil)
    }

    @Test func sitesAreNamedByHost() {
        #expect(Settings.site(of: "https://www.Example.com/inbox?x=1") == "example.com")
        #expect(Settings.site(of: "https://mail.example.com/") == "mail.example.com")
        #expect(Settings.site(of: "favorites://") == nil)
    }
}

@MainActor struct ProfileShortcutTests {
    private func shortcuts(old: Double, newName: String?) -> [String] {
        let ids = ["default", "old", "other", "new"]
        let states = Dictionary(uniqueKeysWithValues: ids.map { id in
            (id, ProfileState(profile: id, focusedWindowId: -1, focusedAt: 0,
                              updatedAt: id == "old" ? old : 200, windows: []))
        })
        var names = ["old": "Work"]
        names["new"] = newName
        return ProfileSwitcher.shortcutIDs(order: ids, names: names, states: states, since: 100)
    }

    @Test func replacementKeepsShortcutAndDoesNotShiftOtherProfiles() {
        #expect(shortcuts(old: 50, newName: "Work") == ["default", "new", "other"])
    }

    /// After Safari reopens, a profile without a window hasn't reported: of two IDs with one
    /// name, the one that reported last is the profile.
    @Test func olderIDOfAProfileThatHasNotReportedYetIsNotListedTwice() {
        let states = Dictionary(uniqueKeysWithValues: [("default", 150.0), ("old", 20), ("new", 60), ("other", 30)].map {
            ($0.0, ProfileState(profile: $0.0, focusedWindowId: -1, focusedAt: 0, updatedAt: $0.1, windows: []))
        })
        let names = ["old": "Work", "new": "Work", "other": "Personal"]
        #expect(ProfileSwitcher.shortcutIDs(order: ["default", "old", "new", "other"], names: names, states: states, since: 100)
                == ["default", "new", "other"])
        #expect(ProfileSwitcher.shortcutIDs(order: ["default", "new", "other", "old"], names: names, states: states, since: 100)
                == ["default", "new", "other"])
    }

    @Test func profileMenuItems() {
        let english = ["New me Window", "New dvs Window", "New cmu Window"]
        #expect(SafariBridge.profileMenuItem(named: "cmu", in: english) == 2)
        #expect(SafariBridge.profileMenuItem(named: "me", in: english) == 0)
        #expect(SafariBridge.profileMenuItem(named: "work", in: ["New work Window", "New work 2 Window"]) == 0)
        #expect(SafariBridge.profileMenuItem(named: "work 2", in: ["New work Window", "New work 2 Window"]) == 1)
        #expect(SafariBridge.profileMenuItem(named: "cmu", in: ["Neues Fenster „me“", "Neues Fenster „cmu“"]) == 1)
        #expect(SafariBridge.profileMenuItem(named: "New", in: english) == nil)
        #expect(SafariBridge.profileMenuItem(named: "gone", in: english) == nil)
        #expect(SafariBridge.profileMenuItem(named: "cmu", in: ["New cmu Window"]) == nil)
    }

    @Test func doesNotGuessFromOrderOrMergeActiveProfiles() {
        let all = ["default", "old", "other", "new"]
        #expect(shortcuts(old: 50, newName: nil) == all)
        #expect(shortcuts(old: 50, newName: "Personal") == all)
        #expect(shortcuts(old: 150, newName: "Work") == all)
    }
}

@MainActor struct SwitchQueueTests {
    private let home = ProfileSwitcher.Profile(id: "home")
    private let work = ProfileSwitcher.Profile(id: "work")

    @Test func lastShortcutWinsBeforeAndDuringSwitch() {
        var queue = ProfileSwitcher.SwitchQueue()
        queue.request(home)
        queue.request(work)
        #expect(queue.next()?.0.id == work.id)
        queue.request(home)
        queue.request(work)
        #expect(!queue.hasPending)
        queue.request(home)
        #expect(queue.next()?.0.id == home.id)
        #expect(queue.next() == nil)
        queue.request(home)
        #expect(queue.hasPending)
    }
}
