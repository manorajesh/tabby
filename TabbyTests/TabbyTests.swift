import AppKit
import XCTest
@testable import tabby

/// The updater compares dotted versions; a wrong answer means offering a downgrade, or never updating.
final class VersionTests: XCTestCase {
    func testNewerVersions() {
        XCTAssertTrue(Updater.isNewer("1.5.1", than: "1.5.0"))
        XCTAssertTrue(Updater.isNewer("1.10.0", than: "1.9.9"))
        XCTAssertTrue(Updater.isNewer("2.0", than: "1.99.99"))
        XCTAssertTrue(Updater.isNewer("1.5.0.1", than: "1.5"))
    }

    func testSameOrOlderVersions() {
        XCTAssertFalse(Updater.isNewer("1.5.0", than: "1.5.0"))
        XCTAssertFalse(Updater.isNewer("1.5", than: "1.5.0"))
        XCTAssertFalse(Updater.isNewer("1.4.9", than: "1.5.0"))
        XCTAssertFalse(Updater.isNewer("1.9.9", than: "1.10.0"))
    }
}

/// The switcher's grid: one row while cards stay big, a centred short last row otherwise.
final class SwitcherLayoutTests: XCTestCase {
    private let metrics = OverlayPanel.Metrics(user: 1)

    func testOneRowWhenThereIsRoom() {
        let grid = metrics.grid(count: 5, in: NSSize(width: 1600, height: 1000))
        XCTAssertEqual(grid.rows, 1)
        XCTAssertEqual(grid.columns, 5)
        XCTAssertEqual(grid.cardWidth, metrics.maxCardWidth.rounded(.down))
    }

    func testRowsWhenNarrow() {
        let grid = metrics.grid(count: 16, in: NSSize(width: 900, height: 1000))
        XCTAssertGreaterThan(grid.rows, 1)
        XCTAssertGreaterThanOrEqual(grid.rows * grid.columns, 16)
        XCTAssertLessThan((grid.rows - 1) * grid.columns, 16, "no empty rows")
        XCTAssertGreaterThanOrEqual(grid.cardWidth, metrics.minCardWidth)
    }

    func testCardsNeverShrinkBelowTheMinimum() {
        let grid = metrics.grid(count: 16, in: NSSize(width: 200, height: 150))
        XCTAssertEqual(grid.cardWidth, metrics.minCardWidth)
    }

    func testRowRangesAndCentredLastRow() {
        let layout = SwitcherLayout(metrics: metrics, count: 7, grid: (rows: 2, columns: 4, cardWidth: 150))
        XCTAssertEqual(layout.rowRanges, [0..<4, 4..<7])
        let frames = layout.cardFrames
        XCTAssertEqual(frames.count, 7)
        // The short row is inset by half a card on each side.
        XCTAssertEqual(frames[4].minX - frames[0].minX, 75, accuracy: 0.001)
        XCTAssertEqual(frames[4].minY - frames[0].minY, layout.cardHeight, accuracy: 0.001)
        // Cards sit edge to edge.
        XCTAssertEqual(frames[1].minX, frames[0].maxX, accuracy: 0.001)
        XCTAssertEqual(layout.size.width, 2 * metrics.outerPadding + 4 * 150, accuracy: 0.001)
    }
}

/// Profile names come from Safari's window titles, "name — page".
final class ProfileTitleTests: XCTestCase {
    private func window(title: String, tab: String) -> ProfileSwitcher.SafariWindow {
        ProfileSwitcher.SafariWindow(id: 1, title: title, bounds: .zero, visible: true, url: "", tabTitle: tab)
    }

    func testProfileNameFromTitle() {
        XCTAssertEqual(window(title: "me — Example Domain", tab: "Example Domain").profileName, "me")
        XCTAssertEqual(window(title: "Work Stuff — A — B", tab: "A — B").profileName, "Work Stuff")
    }

    func testNoProfileName() {
        // One profile only: Safari shows just the page title.
        XCTAssertNil(window(title: "Example Domain", tab: "Example Domain").profileName)
        XCTAssertNil(window(title: "me — Example", tab: "").profileName)
        XCTAssertNil(window(title: " — Example", tab: "Example").profileName)
    }

    func testBoundsDescriptors() {
        // A list, {left, top, right, bottom}, as Safari's bounds coerce to.
        let list = NSAppleEventDescriptor.list()
        for (i, v) in [10, 20, 810, 620].enumerated() { list.insert(NSAppleEventDescriptor(int32: Int32(v)), at: i + 1) }
        XCTAssertEqual(ProfileSwitcher.rect(list), CGRect(x: 10, y: 20, width: 800, height: 600))
        // A QuickDraw rectangle, (top, left, bottom, right).
        var edges: [Int16] = [20, 10, 620, 810]
        let qd = NSAppleEventDescriptor(descriptorType: typeQDRectangle, bytes: &edges, length: 8)!
        XCTAssertEqual(ProfileSwitcher.rect(qd), CGRect(x: 10, y: 20, width: 800, height: 600))
    }
}

/// "Switched tabs N times" never overstates when it abbreviates.
final class SwitchCounterTests: XCTestCase {
    func testAbbreviationRoundsDown() throws {
        try XCTSkipUnless(Locale.current.decimalSeparator == ".", "formats depend on the locale")
        XCTAssertEqual(SwitchCounter.abbreviated(1_234_999, decimals: 3), "1.234 mil")
        XCTAssertEqual(SwitchCounter.abbreviated(1_999, decimals: 0), "1k")
        XCTAssertEqual(SwitchCounter.abbreviated(999), SwitchCounter.exact(999))
        XCTAssertEqual(SwitchCounter.abbreviated(2_500_000_000, decimals: 1), "2.5 bil")
    }
}

/// The glass tint follows the page behind the switcher.
final class GlassTests: XCTestCase {
    private func image(gray: CGFloat) -> CGImage {
        let ctx = CGContext(data: nil, width: 32, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)!
        ctx.setFillColor(gray: gray, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
        return ctx.makeImage()!
    }

    func testLightness() {
        XCTAssertEqual(Glass.lightness(of: image(gray: 0)), 0)
        XCTAssertEqual(Glass.lightness(of: image(gray: 1)), 1)
        let mid = Glass.lightness(of: image(gray: 0.55))
        XCTAssertGreaterThan(mid, 0.4)
        XCTAssertLessThan(mid, 0.6)
    }

    func testMix() {
        XCTAssertEqual(Glass.mix(0.5, 0.16, 0), 0.5)
        XCTAssertEqual(Glass.mix(0.5, 0.16, 1), 0.16, accuracy: 1e-9)
    }
}

/// Raw Apple Events are built by hand; the four-character codes must come out right.
final class AppleEventTests: XCTestCase {
    func testFourCharCodes() {
        XCTAssertEqual(SafariBridge.code("core"), 0x636F_7265)
        XCTAssertEqual(SafariBridge.code("ID  "), 0x4944_2020)
    }

    func testPropertySpecifier() {
        let window = SafariBridge.specifier("cwin", form: "indx", data: NSAppleEventDescriptor(int32: 1), in: .null())
        let url = SafariBridge.property("pURL", of: window)
        XCTAssertEqual(url.descriptorType, typeObjectSpecifier)
        XCTAssertEqual(url.forKeyword(AEKeyword(keyAEKeyData))?.typeCodeValue, SafariBridge.code("pURL"))
        XCTAssertEqual(url.forKeyword(AEKeyword(keyAEContainer))?.forKeyword(AEKeyword(keyAEDesiredClass))?.typeCodeValue,
                       SafariBridge.code("cwin"))
    }
}

final class TabStoreTests: XCTestCase {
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

    func testContextMatchesTheWindowTitle() throws {
        let store = store()
        let maps = try XCTUnwrap(store.context(windowTitle: "Maps"))
        XCTAssertEqual(maps.profile, "me")
        XCTAssertEqual(maps.windowId, 2)
        let tickets = try XCTUnwrap(store.context(windowTitle: "Tickets"))
        XCTAssertEqual(tickets.profile, "work")
        XCTAssertEqual(tickets.tabs.map(\.id), [30, 31])
    }

    func testContextFallsBackToTheMostRecentlyFocusedWindow() throws {
        let store = store()
        for title in [nil, "", "Not a tab"] {
            let context = try XCTUnwrap(store.context(windowTitle: title))
            XCTAssertEqual(context.profile, "me")
            XCTAssertEqual(context.windowId, 1)
        }
        XCTAssertNil(TabStore(states: []).context(windowTitle: "Mail"))
    }

    func testMarkClosedDropsTheTabAndShiftsLaterIndices() {
        let store = store()
        store.markClosed(profile: "me", windowId: 1, tabID: 12)
        let tabs = store.tabs(profile: "me", windowId: 1) ?? []
        XCTAssertEqual(tabs.map(\.id), [10, 11])
        XCTAssertEqual(tabs.map(\.index), [0, 1])
        store.markClosed(profile: "me", windowId: 1, tabID: 99)
        store.markClosed(profile: "nobody", windowId: 1, tabID: 10)
        XCTAssertEqual(store.tabs(profile: "me", windowId: 1)?.map(\.id), [10, 11])
    }

    func testMarkActivatedMovesTheTabToTheFront() {
        let store = store()
        store.markActivated(profile: "me", windowId: 1, tabID: 12)
        XCTAssertEqual(store.tabs(profile: "me", windowId: 1)?.map(\.id), [12, 10, 11])
        XCTAssertEqual(store.tabs(profile: "me", windowId: 2)?.map(\.id), [20, 21])
    }

    func testMarkMuted() {
        let store = store()
        store.markMuted(profile: "work", windowId: 3, tabID: 31, muted: true)
        XCTAssertEqual(store.tabs(profile: "work", windowId: 3)?.map(\.muted), [nil, true])
        store.markMuted(profile: "work", windowId: 3, tabID: 31, muted: false)
        XCTAssertEqual(store.tabs(profile: "work", windowId: 3)?.map(\.muted), [nil, false])
    }
}

final class SwitcherCardTests: XCTestCase {
    func testWhatVoiceOverReads() {
        var tab = TabInfo(id: 1, title: "Radio", url: "https://example.com", index: 0)
        XCTAssertEqual(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken, "Radio")
        tab.audible = true
        XCTAssertEqual(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken, "Radio, playing audio")
        tab.muted = true
        XCTAssertEqual(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken, "Radio, muted")
        tab.title = ""
        XCTAssertEqual(SwitcherCard(tab: tab, thumbnail: nil, favicon: nil).spoken, "example.com, muted")
    }
}

final class MarkdownLinkTests: XCTestCase {
    func testPlainLink() {
        XCTAssertEqual(MarkdownLink.make(title: "Example", url: "https://example.com/a"), "[Example](https://example.com/a)")
    }

    func testEscapesBracketsAndBackslashes() {
        XCTAssertEqual(MarkdownLink.make(title: "a [b] \\ c", url: "https://x.org"), "[a \\[b\\] \\\\ c](https://x.org)")
    }

    func testUntitledUsesTheURLAndNewlinesBecomeSpaces() {
        XCTAssertEqual(MarkdownLink.make(title: "  ", url: "https://x.org"), "[https://x.org](https://x.org)")
        XCTAssertEqual(MarkdownLink.make(title: "one\ntwo", url: "https://x.org"), "[one two](https://x.org)")
    }

    func testURLsWithSpacesOrParenthesesGoInAngleBrackets() {
        XCTAssertEqual(MarkdownLink.make(title: "Wiki", url: "https://en.wikipedia.org/wiki/Tab_(GUI)"),
                       "[Wiki](<https://en.wikipedia.org/wiki/Tab_(GUI)>)")
        XCTAssertEqual(MarkdownLink.make(title: "x", url: "https://x.org/a b<c>"), "[x](<https://x.org/a b%3Cc%3E>)")
    }
}

final class WindowRequestTests: XCTestCase {
    func testRetriesSpanPortReconnectAndStopAtDeadline() {
        var request = ProfileSwitcher.WindowRequest()
        XCTAssertEqual(request.action(after: 0.05), .wait)
        XCTAssertEqual(request.action(after: 0.6), .retry)
        XCTAssertEqual(request.action(after: 0.65), .wait)
        XCTAssertEqual(request.action(after: 2.5), .retry)
        XCTAssertEqual(request.action(after: 4.5), .retry)
        XCTAssertEqual(request.action(after: 5.5), .wait)
        XCTAssertEqual(request.action(after: 6), .timeout)
    }

    func testLatePollDoesNotSendAnotherRequest() {
        var request = ProfileSwitcher.WindowRequest()
        XCTAssertEqual(request.action(after: 7), .timeout)
    }
}

final class ProfileShortcutTests: XCTestCase {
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

    func testReplacementKeepsShortcutAndDoesNotShiftOtherProfiles() {
        XCTAssertEqual(shortcuts(old: 50, newName: "Work"), ["default", "new", "other"])
    }

    func testDoesNotGuessFromOrderOrMergeActiveProfiles() {
        let all = ["default", "old", "other", "new"]
        XCTAssertEqual(shortcuts(old: 50, newName: nil), all)
        XCTAssertEqual(shortcuts(old: 50, newName: "Personal"), all)
        XCTAssertEqual(shortcuts(old: 150, newName: "Work"), all)
    }
}
