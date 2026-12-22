import Foundation

/// Takes tracking codes out of a link: parameters that only tell a site where its visitor came
/// from, and never change what the page shows.
nonisolated enum LinkCleaner {
    private static let codes: Set<String> = [
        "fbclid", "gclid", "gbraid", "wbraid", "dclid", "msclkid", "twclid", "ttclid", "yclid", "igshid",
        "mc_cid", "mc_eid", "_hsenc", "_hsmi", "mkt_tok",
    ]
    /// Names that can mean something on other sites.
    private static let siteCodes: [(sites: [String], codes: Set<String>)] = [
        (["youtube.com", "youtu.be", "spotify.com"], ["si"]),
        (["instagram.com"], ["igsh"]),
    ]

    /// `url` without its tracking codes. The rest stays byte for byte, so the link is cut as text:
    /// taking it apart and building it again could change how it's encoded.
    static func clean(_ url: String) -> String {
        guard let site = Settings.site(of: url) else { return url }   // web addresses only
        let end = url.firstIndex(of: "#") ?? url.endIndex
        guard let mark = url[..<end].firstIndex(of: "?") else { return url }
        // An address inside the path, as web archives have it: the parameters belong to that one.
        guard url[..<mark].components(separatedBy: "://").count == 2 else { return url }
        let codes = siteCodes.filter { SiteList.covers(site, $0.sites) }.reduce(codes) { $0.union($1.codes) }
        let parameters = url[url.index(after: mark)..<end].split(separator: "&", omittingEmptySubsequences: false)
        let kept = parameters.filter {
            // Some sites separate parameters with these too: what follows may matter to the page.
            if $0.contains(where: { $0 == ";" || $0 == "?" }) { return true }
            let name = $0.prefix { $0 != "=" }.lowercased()
            return !name.hasPrefix("utm_") && !codes.contains(name)
        }
        guard kept.count < parameters.count else { return url }
        return url[..<mark] + (kept.isEmpty ? "" : "?" + kept.joined(separator: "&")) + url[end...]
    }
}
