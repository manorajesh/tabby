import AppKit
import Testing
@testable import tabby

/// Copied links lose their tracking codes, and nothing else.
@MainActor struct LinkCleanerTests {
    @Test(arguments: [
        ("https://a.example/p?utm_source=x&utm_medium=y", "https://a.example/p"),
        ("https://a.example/p?id=1&utm_source=x&b=2", "https://a.example/p?id=1&b=2"),
        ("https://a.example/?fbclid=1#part", "https://a.example/#part"),
        ("https://a.example/p?gclid=1&q=a%20b+c%2f&q=&&r#x?utm_source=y", "https://a.example/p?q=a%20b+c%2f&q=&&r#x?utm_source=y"),
        ("HTTP://A.example/p?UTM_Source=x&A=1", "HTTP://A.example/p?A=1"),
        ("https://a.example/ä?mc_eid&q=ü", "https://a.example/ä?q=ü"),
        ("https://a.example:8080/?msclkid=1", "https://a.example:8080/"),
    ])
    func removes(url: String, expected: String) { #expect(LinkCleaner.clean(url) == expected) }

    @Test(arguments: [
        "https://a.example/p?",
        "https://a.example/p?id=1&ref=me&source=mail&&b=",
        "https://a.example/p#utm_source=x",
        "https://a.example/utm_source=x",
        "https://a.example/p?next=https%3A%2F%2Fb.example%2F%3Futm_source%3Dx",
        "https://a.example/p?q=utm_source&xutm_source=1&my_fbclid=2",
        "https://web.archive.org/web/2020/https://b.example/?utm_source=x",
        "https://a.example/p?utm_source=x;id=5", "https://a.example/p?utm_source=x?id=5",
        "mailto:me@a.example?utm_source=x", "file:///tmp/a.html?utm_source=x", "about:blank", "",
    ])
    func leavesAlone(url: String) { #expect(LinkCleaner.clean(url) == url) }

    @Test(arguments: [
        ("https://youtu.be/abc?si=xyz&t=42", "https://youtu.be/abc?t=42"),
        ("https://www.youtube.com/watch?v=abc&si=xyz", "https://www.youtube.com/watch?v=abc"),
        ("https://open.spotify.com/track/1?si=xyz", "https://open.spotify.com/track/1"),
        ("https://www.instagram.com/p/1/?igsh=xyz", "https://www.instagram.com/p/1/"),
        ("https://a.example/?si=xyz&igsh=1", "https://a.example/?si=xyz&igsh=1"),
        ("https://notyoutube.com/?si=xyz", "https://notyoutube.com/?si=xyz"),
    ])
    func someOnlyOnTheirOwnSites(url: String, expected: String) { #expect(LinkCleaner.clean(url) == expected) }
}

/// Control-0 goes back and forth between two profiles.
@MainActor struct PreviousProfileTests {
    private func previous(to wanted: String?, shown: String?, before: String?) -> String? {
        ProfileSwitcher.previous(to: wanted, shown: shown, before: before)
    }

    @Test func theOneBefore() {
        #expect(previous(to: "work", shown: "work", before: "me") == "me")
        #expect(previous(to: "me", shown: "me", before: "work") == "work")
    }

    @Test func noneYet() {
        #expect(previous(to: nil, shown: nil, before: nil) == nil)
        #expect(previous(to: "me", shown: "me", before: nil) == nil)
        #expect(previous(to: "me", shown: "me", before: "me") == nil)
    }

    /// The user went to another profile's window without tabby, which still has "me" as shown.
    @Test func afterGoingElsewhereWithoutTabby() {
        #expect(previous(to: "work", shown: "me", before: "work") == "me")
        #expect(previous(to: "school", shown: "me", before: "work") == "me")
        #expect(previous(to: "work", shown: "me", before: nil) == "me")

        var queue = ProfileSwitcher.SwitchQueue()
        queue.request(.init(id: "work", name: nil), goesBack: true)
        #expect(queue.next()?.goesBack == true)
        queue.redirect(to: .init(id: "me", name: nil))
        #expect(queue.wanted == "me")
        queue.request(.init(id: "me", name: nil))
        #expect(!queue.hasPending)
    }

    @Test func whileASwitchIsUnderWay() {
        // From "me" to "work", which isn't shown yet: another tap turns back.
        #expect(previous(to: "work", shown: "me", before: "school") == "me")

        var queue = ProfileSwitcher.SwitchQueue()
        #expect(queue.wanted == nil)
        queue.request(.init(id: "work", name: nil))
        #expect(queue.wanted == "work")
        _ = queue.next()
        #expect(queue.wanted == "work")
        queue.request(.init(id: "me", name: nil))
        #expect(queue.wanted == "me")
        _ = queue.next()
        _ = queue.next()
        #expect(queue.wanted == nil)
    }
}

/// What tabby keeps of the tabs once Safari quits: hashes, for the profile's next session.
@MainActor struct RecentTabsTests {
    private static let now = Date().timeIntervalSince1970 * 1000

    private func window(_ id: Int, _ names: [String], isPrivate: Bool = false) -> WindowState {
        WindowState(id: id, tabs: names.enumerated().map { i, name in
            TabInfo(id: id * 100 + i, title: name, url: name.isEmpty ? "" : "https://a.example/\(name)", index: i)
        }, isPrivate: isPrivate ? true : nil)
    }

    private func state(_ windows: [WindowState], focused: Int = 1, profile: String = "me", at: Double = now) -> ProfileState {
        ProfileState(profile: profile, focusedWindowId: focused, focusedAt: at, updatedAt: at, windows: windows)
    }

    /// The names of the pages in `recent`, out of the ones the tests use.
    private func names(_ recent: RecentTabs?) -> [String]? {
        recent.map { recent in
            let known = Dictionary(uniqueKeysWithValues: (["a", "b", "c", "d", "e"] + (0..<20).map(String.init))
                .map { (RecentTabs.hash("https://a.example/\($0)", salt: recent.salt), $0) })
            return recent.tabs.map { known[$0] ?? "?" }
        }
    }

    @Test func hashIsTheExtensions() {
        #expect(RecentTabs.hash("https://example.com/ä?q=1", salt: "c2FsdA==") == "1170da44ab7ba97738e8213f963fcfd2")
    }

    @Test func everySaltIsNew() {
        let state = state([window(1, ["a"])])
        #expect(RecentTabs(of: state, focused: nil)?.tabs != RecentTabs(of: state, focused: nil)?.tabs)
    }

    @Test func focusedWindowFirstAndEveryWindowsLatest() {
        let windows = [window(1, ["a", "b", ""]), window(2, ["c", "d", "e"])]
        #expect(names(RecentTabs(of: state(windows), focused: 2)) == ["c", "a", "d", "b", "e"])
        #expect(names(RecentTabs(of: state(windows), focused: nil)) == ["a", "c", "b", "d", "e"])
    }

    @Test func neverPrivateWindowsNorTabsInNoWindow() {
        #expect(names(RecentTabs(of: state([window(1, ["a"], isPrivate: true), window(-1, ["b"]), window(2, ["c"])]), focused: 1)) == ["c"])
        #expect(RecentTabs(of: state([window(1, ["a"], isPrivate: true)]), focused: 1) == nil)
        #expect(RecentTabs(of: state([]), focused: nil) == nil)
    }

    @Test func sixteenAtMost() {
        #expect(RecentTabs(of: state([window(1, (0..<20).map(String.init))]), focused: 1)?.tabs.count == 16)
    }

    @Test func keptWhenSafariQuitsUntilTheProfileReports() {
        let store = TabStore(states: [state([window(1, ["a", "b"])])])
        #expect(store.recent.isEmpty)
        let last = state([window(1, ["b", "a"])])
        store.update([last])
        #expect(store.recent.isEmpty)
        store.update([last], since: .infinity)
        #expect(names(store.recent["me"]) == ["b", "a"])

        // Safari is back, the profile isn't yet: any number of hellos say it.
        let empty = state([])
        store.update([empty])
        #expect(store.recentForHello()["me"]?["tabs"] as? [String] == store.recent["me"]?.tabs)
        #expect(store.recent["me"] != nil)

        // It has reported: one more hello, and tabby forgets.
        var asked = 0
        store.onRecentWanted = { asked += 1 }
        store.update([state([window(5, ["b"])], focused: 5)])
        #expect(asked == 1)
        #expect(store.recentForHello()["me"] != nil)
        #expect(store.recent.isEmpty)
        #expect(store.recentForHello().isEmpty)
        store.update([state([window(5, ["b", "c"])], focused: 5)])
        #expect(asked == 1)
    }

    @Test func tabsClosedByQuittingAreStillKept() {
        let store = TabStore(states: [state([window(1, ["a", "b"]), window(2, ["c"])])])
        store.update([state([window(2, ["c"])], focused: -1)])
        store.update([state([], focused: -1)])
        #expect(store.recent.isEmpty)
        store.update([state([], focused: -1)], since: .infinity)
        #expect(names(store.recent["me"]) == ["a", "c", "b"])
    }

    @Test func aSessionThatEndedWithoutTabby() {
        // Safari quit, and may be open again: the state is from before it started.
        #expect(names(TabStore(states: [state([window(1, ["a", "b"])])], since: .infinity).recent["me"]) == ["a", "b"])
        #expect(names(TabStore(states: [state([window(1, ["a", "b"])])], since: Self.now + 1).recent["me"]) == ["a", "b"])
        #expect(TabStore(states: [state([window(1, ["a", "b"])])], since: Self.now - 1).recent.isEmpty)
    }

    /// The profile's window was open all along: nothing had changed in it.
    @Test func openButUntouchedForAWeek() {
        let old = state([window(1, ["a", "b"])], at: Self.now - 8 * 24 * 3600 * 1000)
        let store = TabStore(states: [old])
        store.update([old], since: .infinity)
        #expect(names(store.recent["me"]) == ["a", "b"])
    }

    /// Safari stays closed, so nothing is reported before the next hello.
    @Test func notSentOnceAWeekOld() async throws {
        let almost = Date().timeIntervalSince1970 * 1000 - RecentTabs.lifetime * 1000 + 1000
        let store = TabStore(states: [state([window(1, ["a"])], at: almost)], since: .infinity)
        #expect(store.recent["me"] != nil)
        try await Task.sleep(for: .milliseconds(1100))
        #expect(store.recentForHello().isEmpty)
        #expect(store.recent.isEmpty)
    }

    @Test func goneAfterAWeekOrWithTheProfile() {
        let old = state([window(1, ["a"])], at: Self.now - 8 * 24 * 3600 * 1000)
        #expect(TabStore(states: [old], since: .infinity).recent.isEmpty)
        let store = TabStore(states: [state([window(1, ["a"])]), state([window(2, ["b"])], profile: "work")], since: .infinity)
        #expect(Set(store.recent.keys) == ["me", "work"])
        store.update([state([])], since: .infinity)
        #expect(Set(store.recent.keys) == ["me"])
    }
}
