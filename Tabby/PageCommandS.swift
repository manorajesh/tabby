import AppKit
import SafariServices

/// Asks the page in front whether it uses Command-S itself, so tabby only takes what the page leaves.
///
/// The extension puts a listener in the page that hears one key press, after the page's own
/// listeners. It says it's listening, tabby sends Safari the real Command-S, and it says whether the
/// page used it. If not, it has kept Safari's Save As from opening.
final class PageCommandS {
    /// How long the extension may take to reach the page. A page it can't reach is not asked.
    private static let reach: Duration = .milliseconds(500)
    /// How long a page may take over the key press.
    private static let press: Duration = .milliseconds(800)

    private var waiting: CheckedContinuation<Shared.CommandSAnswer?, Never>?
    /// Any other answer is a late one, or one given twice.
    private var expected: Set<Shared.CommandSAnswer> = []
    private var timeout: Task<Void, Never>?

    init() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        for answer in Shared.CommandSAnswer.allCases {
            CFNotificationCenterAddObserver(center, Unmanaged.passUnretained(self).toOpaque(), { _, observer, name, _, _ in
                guard let observer, let name else { return }
                let me = Unmanaged<PageCommandS>.fromOpaque(observer).takeUnretainedValue()
                let note = name.rawValue as String
                DispatchQueue.main.async {
                    guard let answer = Shared.CommandSAnswer.allCases.first(where: { $0.note == note }), me.expected.contains(answer) else { return }
                    me.resume(answer)
                }
            }, answer.note as CFString, nil, .deliverImmediately)
        }
    }

    isolated deinit {
        CFNotificationCenterRemoveEveryObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque())
    }

    /// Whether the page with the keyboard now listens. False with the address bar in use, on the Start
    /// Page, or where the extension has no access.
    func listen(profile: String, windowId: Int) async -> Bool {
        await answer([.listening, .unused], within: Self.reach) {
            SFSafariApplication.dispatchMessage(
                withName: "commandS", toExtensionWithIdentifier: Shared.extensionBundleID,
                userInfo: ["profile": profile, "windowId": windowId]
            ) { @Sendable error in
                if let error { log.error("dispatch commandS failed: \(error.localizedDescription, privacy: .public)") }
            }
        } == .listening
    }

    /// What the page did with the key `send` presses; nil if the listener never heard of it.
    func press(_ send: () -> Void) async -> Shared.CommandSAnswer? {
        await answer([.used, .unused], within: Self.press, to: send)
    }

    private func answer(_ expected: Set<Shared.CommandSAnswer>, within limit: Duration, to question: () -> Void) async -> Shared.CommandSAnswer? {
        await withCheckedContinuation { continuation in
            resume(nil)
            waiting = continuation
            self.expected = expected
            timeout = Task { [weak self] in
                try? await Task.sleep(for: limit)
                if !Task.isCancelled { self?.resume(nil) }
            }
            question()
        }
    }

    private func resume(_ answer: Shared.CommandSAnswer?) {
        timeout?.cancel()
        timeout = nil
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: answer)
    }
}
