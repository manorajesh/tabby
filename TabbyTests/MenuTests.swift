import AppKit
import Testing
@testable import tabby

@MainActor private func key(_ code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) throws -> NSEvent {
    try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                                  context: nil, characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: code))
}
private let left: UInt16 = 123, right: UInt16 = 124, down: UInt16 = 125, up: UInt16 = 126, space: UInt16 = 49, enter: UInt16 = 36

/// The sliders in the menu, moved with Left and Right.
@MainActor struct SliderKeyTests {
    @Test(arguments: [(5.0, 1, 6.0), (5, -1, 4), (16, 1, 16), (2, -1, 2)])
    func movesByOneTick(from: Double, direction: Int, to: Double) {
        #expect(SliderRow.moved(from, direction, by: 1, in: 2...16) == to)
    }

    @Test(arguments: [(1.0, 1, 1.05), (1.03, 1, 1.05), (1.03, -1, 1), (0.98, 1, 1), (0.6, -1, 0.6), (1.58, 1, 1.6)])
    func movesInEvenSteps(from: Double, direction: Int, to: Double) {
        #expect(abs(SliderRow.moved(from, direction, by: 0.05, in: 0.6...1.6, detent: 1) - to) < 1e-9)
    }

    @Test func stopsAtTheDetentOnTheWay() {
        #expect(SliderRow.moved(0.9, 1, by: 0.3, in: 0.6...1.6, detent: 1) == 1)
        #expect(SliderRow.moved(1.3, -1, by: 0.4, in: 0.6...1.6, detent: 1) == 1)
        #expect(SliderRow.moved(1, 1, by: 0.3, in: 0.6...1.6, detent: 1) > 1)
    }

    /// From one end to the other and back, through the detent.
    @Test func reachesBothEnds() {
        var v = 0.6
        for _ in 0..<20 { v = SliderRow.moved(v, 1, by: 0.05, in: 0.6...1.6, detent: 1) }
        #expect(abs(v - 1.6) < 1e-9)
        for _ in 0..<20 { v = SliderRow.moved(v, -1, by: 0.05, in: 0.6...1.6, detent: 1) }
        #expect(abs(v - 0.6) < 1e-9)
    }

    @Test func thePreviewShowsWhileKeysAreUsed() throws {
        var values: [Double] = [], tracking: [Bool] = []
        let row = SliderRow(title: "Recent tabs", range: 2...16, value: 5, ticks: 15, format: { "\($0)" }, onChange: { values.append($0) })
        row.onTracking = { tracking.append($0) }
        row.keyDown(with: try key(right))
        row.keyDown(with: try key(right))
        row.keyDown(with: try key(left))
        #expect(values == [6, 7, 6])
        #expect(tracking == [true])
        #expect(row.isChosen)
        row.lostHighlight()
        #expect(tracking == [true, false])
        #expect(!row.isChosen)
    }
}

/// Return and Space on a highlighted switch.
@MainActor struct SwitchKeyTests {
    @Test func returnAndSpaceFlip() throws {
        var changes: [Bool] = []
        let row = SwitchRow(title: "Animate", isOn: true) { changes.append($0); return $0 }
        row.keyDown(with: try key(space))
        row.keyDown(with: try key(enter))
        row.keyDown(with: try key(down))
        #expect(changes == [false, true])
    }

    /// macOS can refuse, as it can Launch at Login.
    @Test func showsWhatCameOfIt() throws {
        let row = SwitchRow(title: "Launch at Login", isOn: false) { _ in false }
        row.press()
        #expect(row.subviews.compactMap { $0 as? MenuSwitch }.first?.state == .off)
    }

    /// Nothing moves outside a window, so nothing is left running either.
    @Test func noAnimationOffScreen() throws {
        let toggle = MenuSwitch()
        toggle.state = .on
        #expect(toggle.layer?.sublayers?.allSatisfy { ($0.animationKeys() ?? []).isEmpty } == true)
    }
}

/// The profile names, walked with Up and Down and moved with Option.
@MainActor struct ProfileKeyTests {
    @Test func walksAndMoves() throws {
        var moves: [[Int]] = []
        let list = ProfileOrderView(names: ["Personal", "Work", "School"]) { moves.append([$0, $1]) }
        #expect(list.chosen == nil)
        list.keyDown(with: try key(down))   // the key that brought the highlight
        #expect(list.chosen == 0)
        list.keyDown(with: try key(down))
        #expect(list.chosen == 1)
        list.keyDown(with: try key(down, .option))
        #expect(list.chosen == 2)
        list.keyDown(with: try key(down, .option))
        list.keyDown(with: try key(down))
        #expect(list.chosen == 2)
        list.keyDown(with: try key(up, .option))
        #expect(moves == [[1, 2], [2, 1]])
        list.lostHighlight()
        #expect(list.chosen == nil)
        list.keyDown(with: try key(up))   // from below
        #expect(list.chosen == 2)
    }

    /// VoiceOver's Up and Down leave the list, so Left and Right walk it.
    @Test func leftAndRightWithVoiceOver() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        var moves: [[Int]] = []
        let list = ProfileOrderView(names: ["Personal", "Work", "School"]) { moves.append([$0, $1]) }
        list.hasVoiceOver = false
        list.keyDown(with: try key(right))
        #expect(list.chosen == nil)
        list.hasVoiceOver = true
        for view in [NSView(), list] {
            let item = NSMenuItem()
            item.view = view
            menu.addItem(item)
        }
        list.keyDown(with: try key(down))
        list.keyDown(with: try key(right))
        #expect(list.chosen == 1)
        #expect(menu.items[0].isEnabled)
        list.keyDown(with: try key(right, .option))
        list.keyDown(with: try key(right))
        #expect(list.chosen == 2)
        list.keyDown(with: try key(left, .option))
        list.keyDown(with: try key(left))
        list.keyDown(with: try key(left))   // the menu's own: it closes the submenu
        #expect(list.chosen == 0)
        #expect(moves == [[1, 2], [2, 1]])
    }

    /// The rows around it are off only while there's a name to go to that way.
    @Test func keepsTheHighlightUntilItsEnds() throws {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let list = ProfileOrderView(names: ["Personal", "Work", "School"]) { _, _ in }
        for view in [NSView(), list, NSView()] {
            let item = NSMenuItem()
            item.view = view
            menu.addItem(item)
        }
        var open: [Bool] { [menu.items[0].isEnabled, menu.items[2].isEnabled] }
        #expect(open == [true, true])
        list.keyDown(with: try key(down))
        #expect(open == [true, false])
        list.keyDown(with: try key(down))
        #expect(open == [false, false])
        list.keyDown(with: try key(down))
        #expect(open == [false, true])
        list.keyDown(with: try key(up))
        list.lostHighlight()
        #expect(open == [true, true])
    }
}

/// What the setup guide's last page still lists.
@MainActor struct GuideTests {
    @Test func listsWhatIsOff() {
        #expect(missing(extensionOn: true, safariControl: true).isEmpty)
        #expect(missing(extensionOn: false, safariControl: true) == [.safariExtension])
        #expect(missing(extensionOn: true, safariControl: false) == [.safariControl])
        #expect(missing(extensionOn: false, safariControl: false) == [.safariExtension, .safariControl])
    }

    /// Whether tabby may control Safari can be asked only while Safari is open.
    @Test func controlIsOffOnlyIfKnown() {
        #expect(missing(extensionOn: true, safariControl: nil, safariIsOpen: false).isEmpty)
        #expect(missing(extensionOn: true, safariControl: nil) == [.safariControl])
        #expect(missing(extensionOn: true, safariControl: false, safariIsOpen: false) == [.safariControl])
    }

    private func missing(extensionOn: Bool, safariControl: Bool?, safariIsOpen: Bool = true) -> [OnboardingWindow.Step] {
        OnboardingWindow.missing(extensionOn: extensionOn, safariControl: safariControl, safariIsOpen: safariIsOpen)
    }
}
