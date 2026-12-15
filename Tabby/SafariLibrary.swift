import Foundation
import SQLite3
import SystemConfiguration

/// Safari's own history, bookmarks, Reading List and iCloud Tabs, read-only, for the command bar.
/// They live in Safari's folders, which macOS only lets tabby read with Full Disk Access; without
/// it, `isAvailable` is false and the bar falls back to tabby's own history.
final class SafariLibrary {
    struct Page {
        let url: String
        let title: String
        /// Safari's frecency score for history (visit_count_score); bookmarks get a floor.
        let score: Double
        var kind = Kind.history

        enum Kind { case history, bookmark, readingList }
        var isBookmark: Bool { kind != .history }
    }

    struct CloudTab {
        let url: String
        let title: String
        let device: String
    }

    private static let safariDir = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Safari")
    private var db: OpaquePointer?
    private var bookmarksCache: (date: Date, pages: [Page])?
    private var cloudTabsCache: (date: Date, tabs: [CloudTab])?
    private static let cloudTabsFile = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Containers/com.apple.Safari/Data/Library/Safari/CloudTabs.db")

    /// Whether Safari's history can be read (Full Disk Access granted).
    static var isAvailable: Bool {
        // POSIX permissions say yes either way; only opening the file meets the privacy check.
        guard let handle = try? FileHandle(forReadingFrom: safariDir.appending(path: "History.db")) else { return false }
        try? handle.close()
        return true
    }

    /// Opens History.db for one session of the bar; `close()` releases it.
    func open() {
        guard db == nil else { return }
        let path = Self.safariDir.appending(path: "History.db").path
        var handle: OpaquePointer?
        // Read-only: Safari keeps writing to it (WAL), and tabby must never change it.
        if sqlite3_open_v2("file:\(path)?mode=ro", &handle, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK {
            sqlite3_busy_timeout(handle, 50)
            db = handle
        } else {
            sqlite3_close(handle)
        }
    }

    func close() {
        sqlite3_close(db)
        db = nil
    }

    deinit { close() }

    // MARK: History

    /// Pages whose address or title contains every word of `query`, Safari's highest scores first.
    /// An empty query gives the most visited pages.
    func history(matching query: String, limit: Int = 40) -> [Page] {
        guard let db else { return [] }
        let words = query.lowercased().split(separator: " ").map(String.init).prefix(4)
        if words.isEmpty { return mostVisited(limit: limit) }
        // Last visit's title per item; matching on url and title.
        var sql = """
            SELECT i.url, COALESCE(v.title, ''), i.visit_count_score
            FROM history_items i
            JOIN history_visits v ON v.id = (SELECT id FROM history_visits WHERE history_item = i.id
                                             ORDER BY visit_time DESC LIMIT 1)
            WHERE i.status_code < 400
            """
        for _ in words { sql += " AND (i.url LIKE ? ESCAPE '\\' OR v.title LIKE ? ESCAPE '\\')" }
        sql += " ORDER BY i.visit_count_score DESC LIMIT \(limit)"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var index: Int32 = 1
        for word in words {
            let escaped = word.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            for _ in 0..<2 {
                sqlite3_bind_text(stmt, index, "%\(escaped)%", -1, transient)
                index += 1
            }
        }
        var pages: [Page] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let url = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            pages.append(Page(url: url, title: title, score: sqlite3_column_double(stmt, 2)))
        }
        return pages
    }

    /// Top pages by Safari's score; titles looked up only for those.
    private func mostVisited(limit: Int) -> [Page] {
        let sql = """
            SELECT i.url, COALESCE((SELECT title FROM history_visits WHERE history_item = i.id
                                    ORDER BY visit_time DESC LIMIT 1), ''), i.visit_count_score
            FROM history_items i WHERE i.status_code < 400
            ORDER BY i.visit_count_score DESC LIMIT \(limit)
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var pages: [Page] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            pages.append(Page(url: String(cString: sqlite3_column_text(stmt, 0)),
                              title: String(cString: sqlite3_column_text(stmt, 1)),
                              score: sqlite3_column_double(stmt, 2)))
        }
        return pages
    }

    // MARK: Bookmarks

    /// Every bookmark and Reading List item, re-read only when Bookmarks.plist changes.
    func bookmarks() -> [Page] {
        let file = Self.safariDir.appending(path: "Bookmarks.plist")
        let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
        if let cache = bookmarksCache, cache.date == date { return cache.pages }
        guard let data = try? Data(contentsOf: file),
              let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return [] }
        var pages: [Page] = []
        func walk(_ node: [String: Any], _ kind: Page.Kind) {
            let kind = node["Title"] as? String == "com.apple.ReadingList" ? .readingList : kind
            if let url = node["URLString"] as? String {
                let title = (node["URIDictionary"] as? [String: Any])?["title"] as? String ?? url
                pages.append(Page(url: url, title: title, score: 0, kind: kind))
            }
            for child in node["Children"] as? [[String: Any]] ?? [] { walk(child, kind) }
        }
        walk(root, .bookmark)
        bookmarksCache = (date, pages)
        return pages
    }

    // MARK: iCloud Tabs

    /// Tabs open in Safari on your other devices, most recently viewed first. Re-read only when
    /// Safari's sync writes to CloudTabs.db.
    func cloudTabs() -> [CloudTab] {
        let wal = URL(fileURLWithPath: Self.cloudTabsFile.path + "-wal")
        let date = [Self.cloudTabsFile, wal].compactMap {
            (try? $0.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        }.max() ?? .distantPast
        if let cache = cloudTabsCache, cache.date == date { return cache.tabs }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open_v2("file:\(Self.cloudTabsFile.path)?mode=ro", &handle,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return [] }
        sqlite3_busy_timeout(handle, 50)
        // This Mac syncs its own tabs too; Safari leaves them out, and so does the bar.
        let sql = """
            SELECT t.url, COALESCE(t.title, ''), COALESCE(d.device_name, '')
            FROM cloud_tabs t JOIN cloud_tab_devices d USING (device_uuid)
            WHERE d.device_name IS NOT ?
            ORDER BY t.last_viewed_time DESC LIMIT 2000
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        let thisMac = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? ""
        sqlite3_bind_text(stmt, 1, thisMac, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var tabs: [CloudTab] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            tabs.append(CloudTab(url: String(cString: sqlite3_column_text(stmt, 0)),
                                 title: String(cString: sqlite3_column_text(stmt, 1)),
                                 device: String(cString: sqlite3_column_text(stmt, 2))))
        }
        cloudTabsCache = (date, tabs)
        return tabs
    }
}
