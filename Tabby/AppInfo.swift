import AppKit

/// How many times tabby has switched tabs. One integer in the app's defaults: a 64-bit count
/// that saturates instead of overflowing (it can count past nine quintillion).
enum SwitchCounter {
    private static let key = "tabSwitchCount"

    static var count: Int { max(0, UserDefaults.standard.integer(forKey: key)) }

    static func increment() {
        let (next, overflow) = count.addingReportingOverflow(1)
        UserDefaults.standard.set(overflow ? Int.max : next, forKey: key)
    }

    /// "1,234,001"
    static func exact(_ n: Int = count) -> String {
        NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)
    }

    /// "1.234 mil": `decimals` at most, rounded down so it never overstates.
    static func abbreviated(_ n: Int = count, decimals: Int = 3) -> String {
        let units: [(Double, String)] = [(1e18, "quint"), (1e15, "quad"), (1e12, "tril"), (1e9, "bil"), (1e6, "mil"), (1e3, "k")]
        guard let (size, name) = units.first(where: { Double(n) >= $0.0 }) else { return exact(n) }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = decimals
        formatter.roundingMode = .down
        let value = formatter.string(from: NSNumber(value: Double(n) / size)) ?? "\(n)"
        return name == "k" ? "\(value)k" : "\(value) \(name)"
    }

    /// "Switched tabs 1,234,001 times". When `fits` rejects that, the number is abbreviated,
    /// dropping decimals ("1.234 mil", "1.23 mil", … "1 mil") until it fits.
    static func phrase(_ make: (String) -> String, fits: (String) -> Bool) -> (text: String, isAbbreviated: Bool) {
        let n = count
        let word = n == 1 ? "time" : "times"
        let full = make("\(exact(n)) \(word)")
        if fits(full) { return (full, false) }
        for decimals in [3, 2, 1] {
            let text = make("\(abbreviated(n, decimals: decimals)) \(word)")
            if fits(text) { return (text, true) }
        }
        return (make("\(abbreviated(n, decimals: 0)) \(word)"), true)
    }
}

/// Version and build details stamped into Info.plist at build time (see project.yml).
enum AppInfo {
    static let repoURL = URL(string: "https://github.com/manorajesh/tabby")!

    private static func info(_ key: String) -> String? {
        Bundle.main.object(forInfoDictionaryKey: key) as? String
    }

    /// The app icon as the system renders it, sharp at any size (the bundle's legacy .icns, which
    /// `NSApp.applicationIconImage` falls back to, stops at 256 px).
    static var icon: NSImage {
        let image = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        image.size = NSSize(width: 512, height: 512)   // nominally 32 pt, which views won't scale up
        return image
    }

    static var version: String { info("CFBundleShortVersionString") ?? "?" }
    static var build: String { info("CFBundleVersion") ?? "?" }
    static var commit: String { info("TabbyCommit") ?? "unknown" }
    static var branch: String { info("TabbyBranch") ?? "unknown" }

    /// Built by scripts/install.sh, Xcode or CI rather than scripts/package.sh. Releases before
    /// 1.4.3 carry no channel, and count as releases.
    static var isDev: Bool { info("TabbyChannel") == "dev" }

    /// "dev · main @ 28e6992-dirty", for telling dev builds apart.
    static var devLabel: String { "dev · \(branch) @ \(commit)" }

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
        // The count stays on one line no wider than the panel's other lines (the panel widens to
        // fit its longest line); too long, and it becomes "1.234 mil" with the exact count on hover.
        let built = isDev ? "Built \(buildDate) · \(devLabel)" : "Built \(buildDate) · commit \(commit)"
        let link = "github.com/manorajesh/tabby"
        let width = { (text: String) in NSAttributedString(string: text, attributes: [.font: small]).size().width }
        let limit = max(width(built), width(link))
        let count = SwitchCounter.phrase({ "You've switched tabs \($0)." }, fits: { width($0) <= limit })

        let credits = NSMutableAttributedString()
        credits.append(line("hi there :)", color: .labelColor))
        let countText = NSMutableAttributedString(attributedString: line(count.text))
        if count.isAbbreviated {
            countText.addAttribute(.toolTip, value: "\(SwitchCounter.exact()) tab switches",
                                   range: NSRange(location: 0, length: countText.length - 1))
        }
        credits.append(countText)
        credits.append(line(built))
        credits.append(line(link, color: .linkColor, link: repoURL))
        credits.deleteCharacters(in: NSRange(location: credits.length - 1, length: 1))

        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "tabby",
            .applicationIcon: icon,
            .applicationVersion: isDev ? "\(version) dev" : version,
            .version: "Build \(build)",
            .credits: credits,
        ])
    }
}
