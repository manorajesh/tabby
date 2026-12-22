import AppKit
import Testing
@testable import tabby

private func tab(_ id: Int, _ title: String) -> TabInfo {
    TabInfo(id: id, title: title, url: "https://example.com/\(id)", index: id % 10)
}

private func state(_ profile: String, focused: Int = -1, updatedAt: Double = 200, windows: [WindowState]) -> ProfileState {
    ProfileState(profile: profile, focusedWindowId: focused, focusedAt: updatedAt, updatedAt: updatedAt, windows: windows, version: "1.0")
}

/// What an earlier Safari session left behind is never offered, nor kept on disk.
@MainActor struct EndedSessionTests {
    private let mail = [WindowState(id: 1, tabs: [tab(10, "Mail"), tab(11, "News")])]

    @Test func windowsFromBeforeSafariStartedAreNotUsed() throws {
        let store = TabStore(states: [state("me", focused: 1, windows: mail)], since: 300)
        #expect(store.context(windowTitle: "Mail") == nil)
        #expect(store.context(windowTitle: nil) == nil)
        #expect(store.tabs(profile: "me", windowId: 1) == nil)
        #expect(store.picturedWindows.isEmpty)
        // The extension isn't missing, and the profile keeps its place.
        #expect(store.hasState)
        #expect(store.profiles["me"]?.updatedAt == 200)

        store.update([state("me", focused: 1, updatedAt: 400, windows: mail)], since: 300)
        #expect(try #require(store.context(windowTitle: nil)).windowId == 1)
    }

    @Test func aStateIsCurrentFromTheMomentSafariStarts() {
        let state = state("me", windows: mail)
        #expect(TabStore.current(state, since: 0) == state)
        #expect(TabStore.current(state, since: 200) == state)
        #expect(TabStore.current(state, since: 201).windows.isEmpty)
        #expect(TabStore.current(state, since: .infinity).windows.isEmpty)
    }

    @Test func filesOfAnEndedSessionAreEmptiedOnDisk() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            .appending(path: "state", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir.deletingLastPathComponent()) }
        let vault = Vault(key: Sealed.PrivateKey())
        let old = dir.appending(path: "old.json"), new = dir.appending(path: "new.json")
        for (file, state) in [(old, state("old", focused: 1, updatedAt: 100, windows: mail)),
                              (new, state("new", focused: 1, updatedAt: 200, windows: mail))] {
            try #require(vault.seal(try JSONEncoder().encode(state), for: file)).write(to: file)
        }
        let onDisk = { (file: URL) in
            try JSONDecoder().decode(ProfileState.self, from: try #require(vault.read(file)))
        }

        let first = TabStore.states(in: [old, new], vault: vault, since: 150)
        #expect(first.ended == ["old"])
        #expect(first.states["old"]?.windows == [])
        #expect(first.states["new"]?.windows == mail)
        #expect(try onDisk(old).windows.isEmpty)
        #expect(try onDisk(old).profile == "old")
        #expect(try onDisk(old).updatedAt == 100)
        #expect(try onDisk(old).version == "1.0")
        #expect(try onDisk(new).windows == mail)

        // Once emptied, a file isn't written again.
        let before = try Data(contentsOf: old)
        #expect(TabStore.states(in: [old, new], vault: vault, since: 150).ended.isEmpty)
        #expect(try Data(contentsOf: old) == before)

        // Safari has quit: nothing is current.
        #expect(TabStore.states(in: [old, new], vault: vault, since: .infinity).ended == ["new"])
        #expect(try onDisk(new).windows.isEmpty)
    }
}

/// Decoded pictures are held for one window of each profile, at the size the switcher draws them.
@MainActor struct PicturedWindowTests {
    private let two = [WindowState(id: 1, tabs: [tab(10, "Mail")]), WindowState(id: 2, tabs: [tab(20, "Maps")])]

    private func pictured(_ store: TabStore) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: store.picturedWindows.map { ($0.profile, $0.window.id) })
    }

    @Test func eachProfilesLastFocusedWindow() {
        let store = TabStore(states: [state("me", focused: 2, windows: two),
                                      state("work", focused: 3, windows: [WindowState(id: 3, tabs: []), WindowState(id: 4, tabs: [])])])
        #expect(pictured(store) == ["me": 2, "work": 3])
        // Another app is in front: still the window it was.
        store.update([state("me", windows: two)])
        #expect(pictured(store) == ["me": 2])
        store.update([state("me", focused: 1, windows: two)])
        #expect(pictured(store) == ["me": 1])
    }

    @Test func theOnlyWindowNeedsNoFocus() {
        let ahead = WindowState(id: -1, tabs: [tab(40, "Preloaded")])
        #expect(pictured(TabStore(states: [state("me", windows: [ahead, two[0]])])) == ["me": 1])
        #expect(pictured(TabStore(states: [state("me", windows: two)])) == [:])
    }

    @Test func aPictureForAnotherSizeIsOutOfDate() throws {
        let context = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let drawn = try #require(context.makeImage())
        let image = try #require(Thumbnail(drawn))
        let target = CGSize(width: 150, height: 100), date = Date(timeIntervalSince1970: 1000)
        let plain = TabStore.DecodeSize(target: target, backing: 1), retina = TabStore.DecodeSize(target: target, backing: 2)
        let picture = TabStore.Picture(date: date, size: plain, image: image)
        #expect(picture.isCurrent(date: date, size: plain))
        #expect(!picture.isCurrent(date: date, size: retina))
        #expect(!picture.isCurrent(date: date + 1, size: plain))
    }
}

/// The daily update check: a day after the last answer, sooner after a failure.
@MainActor struct UpdateScheduleTests {
    private func due(hoursSinceSuccess: Double, hoursSinceAttempt: Double) -> Bool {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        return Updater.isCheckDue(at: now, lastSuccess: now - hoursSinceSuccess * 3600, lastAttempt: now - hoursSinceAttempt * 3600)
    }

    @Test func onceADay() {
        #expect(Updater.isCheckDue(at: Date(), lastSuccess: .distantPast, lastAttempt: .distantPast))
        #expect(due(hoursSinceSuccess: 25, hoursSinceAttempt: 25))
        #expect(!due(hoursSinceSuccess: 23, hoursSinceAttempt: 23))
    }

    @Test func aFailureIsTriedAgainHalfAnHourLater() {
        #expect(!due(hoursSinceSuccess: 25, hoursSinceAttempt: 0.4))
        #expect(due(hoursSinceSuccess: 25, hoursSinceAttempt: 0.6))
    }

    /// The clock was wrong when the date was written down.
    @Test func aDateFarInTheFutureDoesNotStopChecks() {
        #expect(due(hoursSinceSuccess: -1000, hoursSinceAttempt: -1000))
    }
}

/// tabby opens even on a macOS that no longer has the private calls it uses.
@MainActor struct SystemShortcutsTests {
    @Test func missingCallsAreNil() {
        #expect(SystemShortcuts.function("CGSNoSuchCall", as: (@convention(c) () -> Void).self) == nil)
        #expect(SystemShortcuts.function("CGMainDisplayID", as: (@convention(c) () -> UInt32).self) != nil)
    }
}

/// A switch that depends on another does nothing while that one is off.
@MainActor struct SwitchRowTests {
    @Test func aDisabledRowDoesNotFlip() throws {
        _ = NSApplication.shared   // sends the switch's action
        var changes: [Bool] = []
        let row = SwitchRow(title: "Hide Text", isOn: true) { changes.append($0); return $0 }
        let toggle = try #require(row.subviews.compactMap { $0 as? MenuSwitch }.first)
        toggle.frame = NSRect(x: 0, y: 0, width: 28, height: 16)
        let click = try #require(NSEvent.mouseEvent(with: .leftMouseUp, location: NSPoint(x: 5, y: 5), modifierFlags: [], timestamp: 0,
                                                    windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        row.isEnabled = false
        row.press()
        toggle.mouseUp(with: click)
        #expect(!toggle.accessibilityPerformPress())
        #expect(!toggle.isAccessibilityEnabled())
        #expect(changes.isEmpty)
        #expect(toggle.state == .on)

        row.isEnabled = true
        #expect(toggle.isAccessibilityEnabled())
        row.press()
        toggle.mouseUp(with: click)
        #expect(toggle.accessibilityPerformPress())
        #expect(changes == [false, true, false])
    }
}
