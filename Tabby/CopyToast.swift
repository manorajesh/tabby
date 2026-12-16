import AppKit
import SwiftUI

/// "Copied current URL", in the top-right corner of Safari's window after Shift-Command-C.
///
/// The pill is Liquid Glass with the system's materialize transition: the glass and its
/// refraction form in place, then dissolve away. The panel is built on first use and reused.
final class CopyToast: NSPanel {
    private let model = ToastModel()
    private var generation = 0
    private var hideTimer: Timer?
    private enum Phase { case hidden, shown, leaving }
    private var phase = Phase.hidden

    private static let size = NSSize(width: 204, height: 40)
    /// Room around the pill for the glass's edge and the bump.
    private static let margin: CGFloat = 14
    /// Below Safari's toolbar, inset from the window's right edge.
    private static let inset = NSSize(width: 14, height: 62)
    private static let holdTime: TimeInterval = 1.1
    static let text = "Copied current URL"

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
        let host = NSHostingView(rootView: ToastView(model: model, size: size))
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
    /// `pageLightness` (0 dark … 1 light) picks the tint and text colour, as the switcher does.
    /// Pressing again while it's up gives the pill a small bump and keeps it up a little longer;
    /// pressing while it leaves brings it back.
    func show(over window: NSRect?, pageLightness: CGFloat?) {
        generation += 1
        hideTimer?.invalidate()
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: Self.text, .priority: NSAccessibilityPriorityLevel.high.rawValue])

        switch phase {
        case .shown:
            bump()
        case .leaving:
            withAnimation(appear) { model.shown = true }
        case .hidden:
            let area = window ?? NSScreen.main?.visibleFrame ?? .zero
            setFrameOrigin(NSPoint(x: area.maxX - Self.inset.width - Self.size.width - Self.margin,
                                   y: area.maxY - Self.inset.height - Self.size.height - Self.margin))
            let t = pageLightness ?? (NSApp.effectiveAppearance.isDark ? 0 : 1)
            model.isLight = t > 0.55
            model.tint = Glass.mix(0.32, 0.04, t)
            orderFrontRegardless()
            withAnimation(appear) { model.shown = true }
        }
        phase = .shown
        let hide = Timer(timeInterval: Self.holdTime, repeats: false) { [weak self] _ in self?.dismiss() }
        RunLoop.main.add(hide, forMode: .common)
        hideTimer = hide
    }

    private var appear: Animation { reduceMotion ? .easeOut(duration: 0.15) : .bouncy(duration: 0.3, extraBounce: 0.05) }

    private func bump() {
        guard !reduceMotion else { return }
        let current = generation
        withAnimation(.snappy(duration: 0.08)) { model.bumped = true } completion: { [weak self] in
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
    var isLight = false
    var tint: CGFloat = 0.3
}

private struct ToastView: View {
    let model: ToastModel
    let size: NSSize

    var body: some View {
        GlassEffectContainer {
            ZStack {
                if model.shown {
                    HStack(spacing: 7) {
                        Image(systemName: "link").font(.system(size: 13, weight: .semibold))
                        Text(CopyToast.text).font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(width: size.width, height: size.height)
                    .glassEffect(.regular.tint(.black.opacity(model.tint)), in: .capsule)
                    .glassEffectTransition(.materialize)
                    .scaleEffect(model.bumped ? 1.045 : 1)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .environment(\.colorScheme, model.isLight ? .light : .dark)
    }
}
