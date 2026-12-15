import AppKit

/// How many times Tabby has switched tabs. One integer in the app's defaults: a 64-bit count
/// that saturates instead of overflowing (it can count past nine quintillion).
enum SwitchCounter {
    private static let key = "tabSwitchCount"

    static var count: Int { max(0, UserDefaults.standard.integer(forKey: key)) }

    static func increment() {
        let (next, overflow) = count.addingReportingOverflow(1)
        UserDefaults.standard.set(overflow ? Int.max : next, forKey: key)
    }

    /// "1 time", "1,234,567 times", "2,500,000,000,000 times".
    static var timesDescription: String {
        let n = count
        let formatted = NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
        return n == 1 ? "\(formatted) time" : "\(formatted) times"
    }
}

/// Version and build details stamped into Info.plist at build time (see project.yml).
enum AppInfo {
    static let repoURL = URL(string: "https://github.com/manorajesh/tabby")!

    private static func info(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }

    static var version: String { info("CFBundleShortVersionString") ?? "?" }
    static var build: String { info("CFBundleVersion") ?? "?" }
    static var commit: String { info("TabbyCommit") ?? "unknown" }

    static var buildDate: String {
        guard let raw = info("TabbyBuildDate"),
              let date = ISO8601DateFormatter().date(from: raw) else { return "unknown" }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    static func showAboutPanel() {
        let small = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        centred.lineSpacing = 3
        centred.paragraphSpacing = 9
        func line(_ text: String, color: NSColor = .secondaryLabelColor, link: URL? = nil) -> NSAttributedString {
            var attrs: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: color, .paragraphStyle: centred]
            if let link { attrs[.link] = link }
            return NSAttributedString(string: text + "\n", attributes: attrs)
        }
        let credits = NSMutableAttributedString()
        credits.append(line("hi there :)", color: .labelColor))
        // The count gets a line of its own so even a 19-digit number fits; anything longer than
        // the panel wraps rather than spilling past its edge.
        credits.append(line("You've switched tabs\u{2028}\(SwitchCounter.timesDescription)."))
        credits.append(line("Built \(buildDate) · commit \(commit)"))
        credits.append(line("github.com/manorajesh/tabby", color: .linkColor, link: repoURL))
        credits.deleteCharacters(in: NSRange(location: credits.length - 1, length: 1))

        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Tabby",
            .applicationVersion: version,
            .version: "Build \(build)",
            .credits: credits,
        ])
    }
}
