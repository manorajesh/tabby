import Foundation

/// Safari's search engine, as chosen in Safari Settings → Search. macOS keeps the choice in the
/// global `NSPreferredWebServices` default, which any app can read. Each engine has the
/// suggestion feed and search URL Safari itself uses.
struct SearchEngine {
    let name: String
    private let suggestTemplate: String
    private let searchTemplate: String

    static var current: SearchEngine {
        let services = UserDefaults.standard.dictionary(forKey: "NSPreferredWebServices")
        let web = services?["NSWebServicesProviderWebSearch"] as? [String: Any]
        let id = (web?["NSProviderIdentifier"] as? String ?? "com.google.www").lowercased()
        if id.contains("bing") { return bing }
        if id.contains("duckduckgo") { return duckDuckGo }
        if id.contains("yahoo") { return yahoo }
        if id.contains("ecosia") { return ecosia }
        return google
    }

    static let google = SearchEngine(
        name: "Google",
        suggestTemplate: "https://www.google.com/complete/search?client=safari&hl={lang}&q={q}",
        searchTemplate: "https://www.google.com/search?client=safari&rls=en&q={q}&ie=UTF-8&oe=UTF-8")
    static let bing = SearchEngine(
        name: "Bing", suggestTemplate: "https://www.bing.com/osjson.aspx?query={q}",
        searchTemplate: "https://www.bing.com/search?q={q}&form=APMCS1&PC=APMC")
    static let duckDuckGo = SearchEngine(
        name: "DuckDuckGo", suggestTemplate: "https://duckduckgo.com/ac/?q={q}&type=list",
        searchTemplate: "https://duckduckgo.com/?q={q}&t=osx")
    static let yahoo = SearchEngine(
        name: "Yahoo", suggestTemplate: "https://search.yahoo.com/sugg/os?command={q}&output=fxjson",
        searchTemplate: "https://search.yahoo.com/search?p={q}&fr=aaplw")
    static let ecosia = SearchEngine(
        name: "Ecosia", suggestTemplate: "https://ac.ecosia.org/autocomplete?q={q}&type=list",
        searchTemplate: "https://www.ecosia.org/search?q={q}&tts=st_asaf_macos")

    func suggestURL(_ query: String) -> URL? { fill(suggestTemplate, query) }
    func searchURL(_ query: String) -> URL? { fill(searchTemplate, query) }

    private func fill(_ template: String, _ query: String) -> URL? {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        let q = query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        return URL(string: template.replacingOccurrences(of: "{q}", with: q).replacingOccurrences(of: "{lang}", with: lang))
    }
}
