import AppKit
import SwiftUI

/// "Copied current URL", in the top-right corner of Safari's window after Shift-Command-C (or
/// "Copied Markdown link" after Option-Shift-Command-C).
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
    private static let holdTime: TimeInterval = 1.1
    static let text = "Copied current URL"
    static let profileFailure = "Can’t open window. Check tabby in Safari → Settings → Profiles."
    static let markdownText = "Copied Markdown link"
    /// Safari hasn't started tabby in this profile since it opened, and tabby can't use its menus.
    static func firstWindow(of profile: String) -> String {
        "Open a \(profile) window from Safari’s File menu once."
    }

    /// The pill fits its message: 200pt for the URL one, wider by however much longer another is.
    private static func width(for text: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13, weight: .medium)
        let w = { (s: String) in NSAttributedString(string: s, attributes: [.font: font]).size().width }
        return max(size.width, (size.width + w(text) - w(Self.text)).rounded(.up))
    }
    private static let widest = [text, markdownText, profileFailure].map { width(for: $0) }.max() ?? size.width

    init() {
        let size = Self.size, m = Self.margin
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.widest + 2 * m, height: size.height + 2 * m),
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
    func show(over window: NSRect?, text: String = CopyToast.text) {
        generation += 1
        hideTimer?.invalidate()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        // Switching between the URL and Markdown messages while the pill is up is a repeat like
        // any other: the pill bumps, and the new message takes over at the top of the bump.
        let change = { [model] in
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) {
                model.text = text
                model.width = min(Self.width(for: text), Self.widest)
            }
        }
        if phase != .shown { change() }
        switch phase {
        case .shown:
            bump(then: change)
        case .leaving:
            withAnimation(appear) { model.shown = true }
        case .hidden:
            let area = window ?? NSScreen.main?.visibleFrame ?? .zero
            setFrameOrigin(NSPoint(x: area.maxX - Self.inset.width - Self.widest - Self.margin,
                                   y: area.maxY - Self.inset.height - Self.size.height - Self.margin))
            orderFrontRegardless()
            withAnimation(appear) { model.shown = true }
        }
        phase = .shown
        let hide = Timer(timeInterval: text == Self.profileFailure ? 4 : Self.holdTime, repeats: false) { [weak self] _ in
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
    var text = CopyToast.text
    var width: CGFloat = 200
}

private struct ToastView: View {
    let model: ToastModel
    let height: CGFloat
    let margin: CGFloat

    var body: some View {
        GlassEffectContainer {
            ZStack {
                if model.shown {
                    HStack(spacing: 7) {
                        Image(systemName: model.text == CopyToast.profileFailure ? "exclamationmark.triangle" : "link").font(.system(size: 13, weight: .semibold))
                        Text(model.text).font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    // A bump grows only the glass, evenly on every side; the text stays centred
                    // and still.
                    .frame(width: model.width + (model.bumped ? 10 : 0), height: height + (model.bumped ? 4 : 0))
                    .glassEffect(.regular.tint(.black.opacity(0.32)), in: .capsule)
                    .glassEffectTransition(.materialize)
                }
            }
            // The pill keeps its right edge under Safari's toolbar buttons, whatever its width.
            .frame(width: model.width + 2 * margin)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
        }
        // Always dark glass with white text, whatever the page.
        .environment(\.colorScheme, .dark)
    }
}
