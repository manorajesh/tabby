import AppKit
import Testing
@testable import tabby

/// Launch at Login turned off in the copy launchd runs: macOS would stop it, so it waits.
@MainActor struct LoginItemTests {
    @Test func nothingToFinish() {
        #expect(LoginItem.launchStep(pendingOff: nil, session: "boot/1", isAgent: true) == .carryOn)
        #expect(LoginItem.launchStep(pendingOff: nil, session: "boot/1", isAgent: false) == .carryOn)
    }

    @Test func startedAgainInTheSameLogin() {
        #expect(LoginItem.launchStep(pendingOff: "boot/1", session: "boot/1", isAgent: true) == .carryOn)
    }

    @Test(arguments: ["boot/2", "later boot/1"])
    func openedByALaterLogin(session: String) {
        #expect(LoginItem.launchStep(pendingOff: "boot/1", session: session, isAgent: true) == .unregisterAndExit)
    }

    @Test(arguments: ["boot/1", "boot/2"])
    func openedByHand(session: String) {
        #expect(LoginItem.launchStep(pendingOff: "boot/1", session: session, isAgent: false) == .unregister)
    }
}

/// Whether Safari's front window is the one the extension reported.
@MainActor struct FrontPageTests {
    private func tab(_ title: String, _ url: String) -> TabInfo { TabInfo(id: 1, title: title, url: url, index: 0) }
    private var news: TabInfo { tab("News", "https://news.example/") }

    @Test func addressOrTitleIsEnough() {
        #expect(FrontPage(url: "https://news.example/", title: "News").matches(news))
        #expect(FrontPage(url: "https://news.example/", title: "(1) News").matches(news))
        #expect(FrontPage(url: "https://news.example/story", title: "News").matches(news))
        #expect(!FrontPage(url: "https://news.example/story", title: "Story").matches(news))
    }

    @Test func emptyNeverMatchesEmpty() {
        #expect(!FrontPage(url: nil, title: "").matches(tab("", "")))
        #expect(!FrontPage(url: "", title: nil).matches(tab("", "")))
    }

    @Test func aTabTheExtensionCannotReadIsNotRuledOut() {
        let page = FrontPage(url: "https://bank.example/", title: "Bank")
        #expect(page.canBe(oneOf: [tab("", "")]))
        #expect(!page.canBe(oneOf: [news]))
        #expect(!page.canBe(oneOf: []))
    }

    @Test func unknownWindow() {
        let mail = tab("Mail", "https://mail.example/")
        let secret = FrontPage(url: "https://secret.example/", title: "Secret")
        #expect(secret.isUnknown(current: news, known: [news, mail]))
        #expect(FrontPage(url: nil, title: "Start Page").isUnknown(current: news, known: [news, mail]))
        // Another window the extension sees, or one of a tab it can't read.
        #expect(!FrontPage(url: "https://mail.example/", title: "Mail").isUnknown(current: news, known: [news, mail]))
        #expect(!secret.isUnknown(current: tab("", ""), known: [mail]))
        // That some other window shows an unreadable tab says nothing about this one.
        #expect(secret.isUnknown(current: news, known: [news, tab("", "")]))
    }

    @Test func noAnswerDecidesNothing() {
        #expect(!FrontPage(url: nil, title: nil).isUnknown(current: news, known: [news]))
    }

    @Test func copiesSafarisAnswer() {
        let page = FrontPage(url: "https://secret.example/", title: "Secret")
        #expect(FrontPage.toCopy(safari: page, reported: news) == page)
    }

    @Test func aPageWithoutAnAddressIsNotReplacedByTheReport() {
        #expect(FrontPage.toCopy(safari: FrontPage(url: nil, title: "Start Page"), reported: news).url == nil)
    }

    @Test func theReportCountsWhenSafariCannotBeAsked() {
        #expect(FrontPage.toCopy(safari: nil, reported: news) == FrontPage(url: news.url, title: news.title))
        #expect(FrontPage.toCopy(safari: nil, reported: nil) == FrontPage())
    }

    @Test func reportedTitleOnlyForTheSamePage() {
        #expect(FrontPage.toCopy(safari: FrontPage(url: news.url), reported: news).title == "News")
        #expect(FrontPage.toCopy(safari: FrontPage(url: "https://secret.example/"), reported: news).title == nil)
    }
}

/// Which of a profile's windows Control-1…9 brings up.
@MainActor struct ProfileWindowTests {
    private func window(_ id: Int, visible: Bool = false, minimized: Bool = false) -> SafariWindow {
        SafariWindow(id: id, title: "", bounds: .zero, visible: visible, url: "", tabTitle: "", minimized: minimized)
    }

    @Test func lastThenHiddenThenVisible() {
        let windows = [window(1, visible: true), window(2), window(3)]
        #expect(ProfileSwitcher.pick(from: windows, last: 3)?.id == 3)
        #expect(ProfileSwitcher.pick(from: windows, last: 9)?.id == 2)
        #expect(ProfileSwitcher.pick(from: [windows[0]], last: nil)?.id == 1)
        #expect(ProfileSwitcher.pick(from: [], last: 1) == nil)
    }

    @Test func aWindowInTheDockIsTheLastResort() {
        let docked = window(1, minimized: true)
        #expect(ProfileSwitcher.pick(from: [docked, window(2)], last: 1)?.id == 2)
        #expect(ProfileSwitcher.pick(from: [docked, window(3, visible: true)], last: 1)?.id == 3)
        #expect(ProfileSwitcher.pick(from: [docked], last: nil)?.id == 1)
    }

    @Test(arguments: [NSRect(x: 0, y: 0, width: 1512, height: 944), NSRect(x: -2560, y: 200, width: 2560, height: 1415),
                      NSRect(x: 0, y: 0, width: 1024, height: 640)])
    func newWindowFitsTheScreen(screen: NSRect) {
        let frame = ProfileSwitcher.newWindowFrame(in: screen)
        #expect(screen.contains(frame))
        #expect(abs(frame.midX - screen.midX) <= 1 && abs(frame.midY - screen.midY) <= 1)
        #expect(frame.width > 800 && frame.height > 500)
    }
}

/// The pill fits its message, and never the other way round past the screen's edge.
@MainActor struct ToastTests {
    @Test func failuresStayUpLongerAndWarn() {
        for message in [CopyToast.Message.profileFailure, .firstWindow(of: "Work")] {
            #expect(message.hold == 4)
            #expect(message.symbol == "exclamationmark.triangle")
        }
        #expect(CopyToast.Message.url.hold < 2 && CopyToast.Message.markdown.symbol == "checkmark")
    }

    @Test func widthFollowsTheMessage() {
        #expect(CopyToast.width(for: .url) == 200)
        let short = CopyToast.width(for: .firstWindow(of: "Work"))
        #expect(short > 200)
        #expect(CopyToast.width(for: .firstWindow(of: "A much longer profile name")) > short)
    }

    @Test func roomEndsAtTheScreensEdge() {
        let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
        #expect(CopyToast.room(over: NSRect(x: 100, y: 0, width: 600, height: 700), on: screen) == 684)
        // A window mostly off the screen still gets the smallest pill.
        #expect(CopyToast.room(over: NSRect(x: -500, y: 0, width: 600, height: 700), on: screen) == 200)
    }
}

/// Command-S on Safari's vertical tabs.
struct VerticalTabsTests {
    @Test func collapsingRemembersTheWidth() {
        let next = VerticalTabs.toggle(width: 260, remembered: 210)
        #expect(next.divider == 0 && next.remembered == 260)
    }

    @Test(arguments: [(260.0, 260.0), (0, 210), (52, 210)])
    func openingGoesBackToIt(remembered: Double, divider: Double) {
        let next = VerticalTabs.toggle(width: 52, remembered: remembered)
        #expect(next.divider == divider && next.remembered == remembered)
    }
}
