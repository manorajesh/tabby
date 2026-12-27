import AppKit
import SwiftUI

/// "Copied current URL", in the top-right corner of Safari's window after Shift-Command-C (or
/// "Copied Markdown link" after Option-Shift-Command-C); also where tabby says that a website used
/// Command-S, or what went wrong.
///
/// The pill is Liquid Glass with the system's materialize transition: the glass and its
/// refraction form in place, then dissolve away. The panel is built on first use and reused.
final class CopyToast: NSPanel {
    private let model = ToastModel()
    private var generation = 0
    private var hideTimer: Timer?
    private enum Phase { case hidden, shown, leaving }
    private var phase = Phase.hidden

    /// As tall as Safari's toolbar buttons (a 36pt capsule).
    private static let size = NSSize(width: 200, height: 36)
    /// Room around the pill for the glass's edge and the bump.
    private static let margin: CGFloat = 14
    /// Lined up with Safari's toolbar buttons: the same 8pt from the window's right edge, and 8pt
    /// below the 53pt toolbar, as the buttons sit 8pt below the window's top.
    private static let inset = NSSize(width: 8, height: 53 + 8)

    struct Message {
        let text: String
        let symbol: String
        /// How long it stays up, in seconds.
        let hold: TimeInterval

        static let url = success("Copied current URL")
        static let markdown = success("Copied Markdown link")
        static let cleanURL = success("Copied clean URL")
        static let cleanMarkdown = success("Copied clean Markdown link")
        /// Command-S went to the page, not to the vertical tabs.
        static let pageUsedCommandS = Message(text: "This website used ⌘S", symbol: "globe", hold: 1.4)
        static let noAddress = failure("This page has no address to copy", hold: 1.1)
        static let profileFailure = failure("Can’t open window. Check tabby in Safari → Settings → Profiles.")
        /// Safari hasn't started tabby in this profile since it opened, and tabby can't use its menus.
        static func firstWindow(of profile: String) -> Message {
            failure("Open a \(profile) window from Safari’s File menu once.")
        }

        /// `shortcut` ("⌃1", say) can't work: macOS doesn't let tabby control Safari.
        static func needsSafariControl(for shortcut: String) -> Message {
            failure("\(shortcut) needs Safari control: System Settings → Privacy & Security → Automation → tabby")
        }

        private static func success(_ text: String) -> Message {
            Message(text: text, symbol: "checkmark", hold: 1.1)
        }

        /// Something to read and act on stays up longer than something to notice.
        private static func failure(_ text: String, hold: TimeInterval = 4) -> Message {
            Message(text: text, symbol: "exclamationmark.triangle", hold: hold)
        }
    }

    /// The pill fits its message: 200pt for the URL one, wider by however much longer another is.
    static func width(for message: Message) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let w = { (s: String) in NSAttributedString(string: s, attributes: [.font: font]).size().width }
        return max(size.width, (size.width + w(message.text) - w(Message.url.text)).rounded(.up))
    }

    /// The most a pill at the right edge of `area` can take and stay on the screen; a longer
    /// message is cut short.
    static func room(over area: NSRect, on screen: NSRect) -> CGFloat {
        max(size.width, area.maxX - screen.minX - 2 * inset.width)
    }

    init() {
        let size = Self.size, m = Self.margin
        super.init(contentRect: NSRect(x: 0, y: 0, width: size.width + 2 * m, height: size.height + 2 * m),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        ignoresMouseEvents = true
        let host = NSHostingView(rootView: ToastView(model: model, height: size.height, margin: m))
        host.sizingOptions = []
        host.frame = NSRect(origin: .zero, size: frame.size)
        contentView = host
        setAccessibilityElement(false)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Active appearance keeps the glass's rim and refraction (see OverlayPanel).
    @objc(_hasActiveAppearance) func glassHasActiveAppearance() -> Bool { !Glass.simulateFallback }

    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// Shows the toast over `window` (Safari's front window frame), or the top-right of the screen.
    /// Pressing again while it's up gives the pill a small bump and keeps it up a little longer;
    /// pressing while it leaves brings it back.
    func show(_ message: Message, over window: NSRect?) {
        generation += 1
        hideTimer?.invalidate()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: message.text, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        let area = window ?? NSScreen.main?.visibleFrame ?? .zero
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: area.midX, y: area.midY)) } ?? NSScreen.main
        let width = min(Self.width(for: message), Self.room(over: area, on: screen?.visibleFrame ?? area))
        // Switching between the URL and Markdown messages while the pill is up is a repeat like
        // any other: the pill bumps, and the new message takes over at the top of the bump.
        let change = { [model] in
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                model.message = message
                model.width = width
                model.count += 1
            }
        }
        // The panel fits the pill. While one is up, it only grows, and keeps its right edge.
        let panelWidth = width + 2 * Self.margin
        if phase != .hidden, panelWidth > frame.width {
            setFrame(NSRect(x: frame.maxX - panelWidth, y: frame.minY, width: panelWidth, height: frame.height), display: true)
        }
        if phase != .shown { change() }
        switch phase {
        case .shown:
            bump(then: change)
        case .leaving:
            withAnimation(appear) { model.shown = true }
        case .hidden:
            setFrame(NSRect(x: area.maxX - Self.inset.width - width - Self.margin,
                            y: area.maxY - Self.inset.height - Self.size.height - Self.margin,
                            width: panelWidth, height: frame.height), display: false)
            orderFrontRegardless()
            withAnimation(appear) { model.shown = true }
        }
        phase = .shown
        let hide = Timer(timeInterval: message.hold, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        RunLoop.main.add(hide, forMode: .common)
        hideTimer = hide
    }

    private var appear: Animation { reduceMotion ? .easeOut(duration: 0.15) : .bouncy(duration: 0.3, extraBounce: 0.05) }

    private func bump(then change: (() -> Void)? = nil) {
        guard !reduceMotion else { change?(); return }
        let current = generation
        withAnimation(.snappy(duration: 0.08)) { model.bumped = true } completion: { [weak self] in
            change?()
            guard let self, self.generation == current else { return }
            withAnimation(.bouncy(duration: 0.25, extraBounce: 0.2)) { self.model.bumped = false }
        }
    }

    private func dismiss() {
        phase = .leaving
        let current = generation
        model.bumped = false
        withAnimation(reduceMotion ? .easeIn(duration: 0.15) : .smooth(duration: 0.24)) {
            model.shown = false
        } completion: { [weak self] in
            guard let self, self.generation == current else { return }
            self.phase = .hidden
            self.orderOut(nil)
        }
    }
}

@Observable
private final class ToastModel {
    var shown = false
    var bumped = false
    var message = CopyToast.Message.url
    /// How many messages there have been: each draws its own check mark.
    var count = 0
    var width: CGFloat = 200
}

private struct ToastView: View {
    let model: ToastModel
    let height: CGFloat
    let margin: CGFloat

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        GlassEffectContainer {
            ZStack {
                if model.shown {
                    if contrast == .increased || reduceTransparency {
                        pill.background(Glass.solid, in: .capsule(style: .circular))
                            .overlay { if contrast == .increased { Capsule(style: .circular).strokeBorder(.white, lineWidth: 1) } }
                    } else {
                        pill.glassEffect(.regular.tint(.black.opacity(0.32)), in: .capsule)
                            .glassEffectTransition(.materialize)
                    }
                }
            }
            // The pill keeps its right edge under Safari's toolbar buttons, whatever its width.
            .frame(width: model.width + 2 * margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        // Always dark glass with white text, whatever the page.
        .environment(\.colorScheme, .dark)
    }

    private var pill: some View {
        HStack(spacing: 7) {
            ToastSymbol(name: model.message.symbol).id(model.count).font(.system(size: 13, weight: .semibold))
            Text(model.message.text).font(.system(size: 13, weight: .medium))
                .lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal, 16)
        .foregroundStyle(contrast == .increased ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
        // A bump grows only the glass, evenly on every side; the text stays centred
        // and still.
        .frame(width: model.width + (model.bumped ? 10 : 0), height: height + (model.bumped ? 4 : 0))
    }
}

/// The message's symbol. A check mark draws itself; a warning is there from the start.
private struct ToastSymbol: View {
    let name: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn = false

    var body: some View {
        let waits = name == "checkmark" && !drawn && !reduceMotion
        Image(systemName: name)
            .symbolEffect(.drawOn, options: .speed(2), isActive: waits)
            .opacity(waits ? 0 : 1)   // before it starts, there would be a dot
            .onAppear { drawn = true }
    }
}
