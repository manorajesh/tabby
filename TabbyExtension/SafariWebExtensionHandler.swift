import Foundation
import ImageIO
import SafariServices
import UniformTypeIdentifiers
import os

private let log = Logger(subsystem: Shared.extensionBundleID, category: "handler")

/// Receives `browser.runtime.sendNativeMessage` calls from background.js and mirrors the data into
/// the shared App Group container, where Tabby.app picks it up.
final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {

    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let profile = (item?.userInfo?[SFExtensionProfileKey] as? UUID)?.uuidString ?? "default"
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any] ?? [:]

        switch message["type"] as? String {
        case "state": writeState(message, profile: profile)
        case "thumb": writeThumb(message, profile: profile)
        case "drop": dropThumbs(message["tabIds"] as? [Int] ?? [], profile: profile)
        case "reset": resetThumbs(profile: profile)
        case "visit": recordVisit(url: message["url"] as? String, title: message["title"] as? String)
        default: break
        }

        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: ["profile": profile]]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func ensureDir(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    private func writeState(_ message: [String: Any], profile: String) {
        ensureDir(Shared.stateDir)
        guard let file = Shared.stateFile(profile: profile) else { return }
        let state: [String: Any] = [
            "profile": profile,
            "focusedWindowId": message["focusedWindowId"] as? Int ?? -1,
            "focusedAt": message["focusedAt"] as? Double ?? 0,
            "updatedAt": Date().timeIntervalSince1970 * 1000,
            "windows": message["windows"] as? [Any] ?? [],
        ]
        do {
            let data = try JSONSerialization.data(withJSONObject: state)
            try data.write(to: file, options: .atomic)
            Shared.postDarwin(Shared.stateChangedNote)
        } catch {
            log.error("state write failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func writeThumb(_ message: [String: Any], profile: String) {
        guard let tabID = message["tabId"] as? Int,
              let dataURL = message["data"] as? String,
              let comma = dataURL.firstIndex(of: ","),
              let raw = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(raw as CFData, nil)
        else { return }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Shared.thumbMaxPixels,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return }

        ensureDir(Shared.thumbsDir)
        guard let file = Shared.thumbFile(profile: profile, tabID: tabID) else { return }
        let tmp = file.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).jpg")
        guard let dest = CGImageDestinationCreateWithURL(tmp as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return }
        guard rename(tmp.path, file.path) == 0 else {
            try? FileManager.default.removeItem(at: tmp)
            return
        }
        Shared.postDarwin(Shared.thumbsChangedNote)
    }

    private static let historyLock = NSLock()
    private static let historyLimit = 4000

    private func recordVisit(url: String?, title: String?) {
        guard let url, !url.isEmpty, let file = Shared.historyFile else { return }
        Self.historyLock.lock(); defer { Self.historyLock.unlock() }
        var history = (try? JSONDecoder().decode([String: Visit].self, from: Data(contentsOf: file))) ?? [:]
        let now = Date().timeIntervalSince1970
        var visit = history[url] ?? Visit(title: "", count: 0, last: now)
        visit.count += 1
        visit.last = now
        if let title, !title.isEmpty { visit.title = title }
        history[url] = visit
        if history.count > Self.historyLimit {
            // Keep the pages visited most, most recently.
            let keep = history.sorted { $0.value.count * 86400 + Int($0.value.last) > $1.value.count * 86400 + Int($1.value.last) }
                .prefix(Self.historyLimit * 9 / 10)
            history = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        try? JSONEncoder().encode(history).write(to: file, options: .atomic)
    }

    private func dropThumbs(_ tabIDs: [Int], profile: String) {
        for id in tabIDs {
            if let file = Shared.thumbFile(profile: profile, tabID: id) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    /// Safari reuses tab ids after a relaunch, so a fresh extension start clears that profile's thumbnails.
    private func resetThumbs(profile: String) {
        guard let dir = Shared.thumbsDir,
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in files where name.hasPrefix("\(profile)_") {
            try? FileManager.default.removeItem(at: dir.appending(path: name))
        }
        Shared.postDarwin(Shared.thumbsChangedNote)
    }
}
