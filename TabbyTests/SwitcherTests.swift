import AppKit
import Testing
@testable import tabby

/// The switcher's text and selection show on any page.
@MainActor struct SwitcherContrastTests {
    private let pages = stride(from: CGFloat(0), through: 1, by: 0.02)

    @Test func calibratedPanel() {
        #expect(abs(Glass.panel(0) * 255 - 46) < 0.01)
        #expect(abs(Glass.panel(1) * 255 - 169) < 0.01)
        #expect(Glass.contrast(0, 1) == 21)
    }

    @Test func textReadsOnEveryPage() {
        #expect(!Glass.wantsDarkText(over: 0, now: nil))
        #expect(Glass.wantsDarkText(over: 1, now: nil))
        for t in pages {
            #expect(Glass.contrast(Glass.panel(t), Glass.wantsDarkText(over: t, now: nil) ? 0 : 1) >= 4.5)
            // Kept while the page changes, the colour may be the lesser one, by a little.
            for now in [true, false] {
                #expect(Glass.contrast(Glass.panel(t), Glass.wantsDarkText(over: t, now: now) ? 0 : 1) > 4)
            }
        }
    }

    /// A page without a picture could be either, and counts as dark.
    @Test func textReadsOnUnknownPages() {
        #expect(!Glass.wantsDarkText(over: 0, now: nil))
        for backdrop in [Glass.panel(0) / (1 - Glass.tint(0)), Glass.panel(1) / (1 - Glass.tint(1))] {
            #expect(Glass.contrast(backdrop * (1 - Glass.tint(0)), 1) >= 4.5)
        }
    }

    /// Around the threshold, a page that flickers doesn't make the text flicker.
    @Test func textKeepsItsColour() throws {
        let threshold = try #require(pages.first { Glass.wantsDarkText(over: $0, now: nil) })
        for t in [threshold - 0.03, threshold + 0.03] {
            #expect(Glass.wantsDarkText(over: t, now: true))
            #expect(!Glass.wantsDarkText(over: t, now: false))
        }
        #expect(!Glass.wantsDarkText(over: 0.4, now: true))
        #expect(Glass.wantsDarkText(over: 0.9, now: false))
    }

    /// Where the text is black, the highlight's white alone wouldn't show: its outline does.
    @Test func selectionShowsOnLightPages() {
        for t in pages where Glass.wantsDarkText(over: t, now: nil) {
            let panel = Glass.panel(t), highlight = Glass.mix(0.28, 0.63, t)
            let fill = panel + (1 - panel) * highlight
            #expect(Glass.contrast(fill, fill * 0.5) >= 3)
        }
    }
}

/// Where the cards are, for the pointer.
@MainActor struct SwitcherHitTests {
    private let layout = SwitcherLayout(metrics: OverlayPanel.Metrics(user: 1), count: 5, grid: (rows: 2, columns: 3, cardWidth: 150))

    @Test func cardsUnderThePointer() {
        let margin = OverlayPanel.Metrics.shadowMargin
        let panel = CGSize(width: layout.size.width + 2 * margin, height: layout.size.height + 2 * margin)
        for (i, frame) in layout.cardFrames.enumerated() {
            #expect(layout.card(at: CGPoint(x: frame.midX + margin, y: frame.midY + margin), in: panel) == i)
        }
        #expect(layout.card(at: CGPoint(x: 1, y: 1), in: panel) == nil)
    }

    /// After a tab is closed the panel stays as big as it was, with the switcher in its centre.
    @Test func cardsInABiggerPanel() {
        let panel = CGSize(width: layout.size.width + 300, height: layout.size.height + 200)
        for (i, frame) in layout.cardFrames.enumerated() {
            #expect(layout.card(at: CGPoint(x: frame.midX + 150, y: frame.midY + 100), in: panel) == i)
        }
    }

    /// The caption comes later, under all the cards: the glass grows for it, the cards don't move.
    @Test func captionHasItsOwnRoom() throws {
        let m = layout.metrics
        let bottom = try #require(layout.cardFrames.map(\.maxY).max())
        #expect(abs(layout.size.height - bottom - m.outerPadding) < 0.001)
        let panel = CGSize(width: layout.size.width + 2 * m.panelMargin.width, height: layout.size.height + 2 * m.panelMargin.height)
        let line = CGPoint(x: panel.width / 2, y: (panel.height + layout.size.height + m.captionHeight) / 2)
        #expect(!layout.contains(line, in: panel, caption: false))
        #expect(layout.contains(line, in: panel, caption: true))
        #expect(panel.height - line.y > OverlayPanel.Metrics.shadowMargin)
        // It counts when the switcher has to fit a low window.
        let space = NSSize(width: 1600, height: 200)
        let low = SwitcherLayout(metrics: m, count: 5, grid: m.grid(count: 5, in: space))
        #expect(low.size.height <= space.height + 1)
    }
}

/// Whether letting go has anything to switch to.
@MainActor struct SwitcherFrontTests {
    private let tabs = (1...3).map { TabInfo(id: $0, title: "\($0)", url: "https://example.com/\($0)", index: $0) }

    private func session(_ tabs: [TabInfo], selected: Int, front: [TabInfo]) -> SwitchController.Session {
        .init(context: .init(profile: "p", windowId: 1, tabs: tabs), selected: selected, windowFrame: nil, reverse: false, front: front)
    }

    @Test func firstOfTheRecentTabs() {
        #expect(session(tabs, selected: 0, front: [tabs[0]]).isInFront)
        #expect(!session(tabs, selected: 1, front: [tabs[0]]).isInFront)
    }

    /// Safari chose what to show instead, so even the first of the rest has to be switched to.
    @Test func frontTabClosed() {
        let rest = Array(tabs.dropFirst())
        var session = session(rest, selected: 0, front: rest)
        #expect(!session.isInFront)
        session.search = TabSearch(recent: rest)
        #expect(!session.isInFront)
    }

    @Test func amongMatches() {
        var session = session([tabs[1], tabs[0]], selected: 1, front: [tabs[0]])
        session.search = TabSearch(recent: tabs)
        #expect(session.isInFront)
        session.selected = 0
        #expect(!session.isInFront)
        session.context.tabs = []
        #expect(!session.isInFront)
    }
}

/// The selected tab's site, beside its title and in what assistive apps read.
@MainActor struct SwitcherSiteTests {
    private func card(_ title: String, _ url: String, muted: Bool? = nil) -> SwitcherCard {
        SwitcherCard(tab: TabInfo(id: 1, title: title, url: url, index: 0, muted: muted), thumbnail: nil, favicon: nil)
    }

    @Test func site() {
        #expect(card("Tabby cat", "https://www.example.com/cat").site == "example.com")
        #expect(card("Start Page", "").site == nil)
        #expect(card("", "about:blank").site == nil)
    }

    /// A title that is the page's address isn't followed by its site again.
    @Test(arguments: ["", "example.com", "www.example.com/cat", "https://example.com/cat?a=b"])
    func nothingDoubled(title: String) {
        #expect(card(title, "https://www.example.com/cat").site == nil)
    }

    @Test func otherAddressesKeepTheSite() {
        #expect(card("example.org", "https://example.com").site == "example.com")
    }

    @Test func accessibilityLabel() {
        let radio = card("Radio", "https://example.com", muted: true)
        #expect(radio.accessibilityLabel(selected: false) == "Radio, muted, example.com")
        #expect(radio.accessibilityLabel(selected: true) == "Radio, muted, example.com, selected")
        #expect(card("New Tab", "").accessibilityLabel(selected: true) == "New Tab, selected")
    }
}

@MainActor struct ToastMessageTests {
    @Test func successesDrawACheckMark() {
        for message in [CopyToast.Message.url, .markdown, .cleanURL, .cleanMarkdown] {
            #expect(message.symbol == "checkmark")
            #expect(message.hold == CopyToast.Message.url.hold)
        }
        #expect(CopyToast.Message.cleanURL.text == "Copied clean URL")
        #expect(CopyToast.Message.cleanMarkdown.text == "Copied clean Markdown link")
    }

    @Test func problemsWarn() {
        let control = CopyToast.Message.needsSafariControl(for: "⌃1")
        #expect(control.symbol == "exclamationmark.triangle" && control.hold == 4)
        #expect(control.text.hasPrefix("⌃1 ") && control.text.contains("Automation"))
        #expect(CopyToast.Message.noAddress.symbol == "exclamationmark.triangle")
        #expect(CopyToast.Message.noAddress.hold == CopyToast.Message.url.hold)
    }
}
