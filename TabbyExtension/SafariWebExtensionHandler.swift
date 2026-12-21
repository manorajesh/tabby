import AppKit
import CryptoKit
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

        var reply: [String: Any] = ["profile": profile]
        switch message["type"] as? String {
        case "state": reply["stored"] = writeState(message, profile: profile)
        case "icon-check": reply["icons"] = existingIcons(message["urls"] as? [String] ?? [])
        case "icon": reply["icon"] = writeIcon(message)
        case "forget-private": forgetPrivateIcons()
        case "thumb": writeThumb(message, profile: profile)
        case "drop": dropThumbs(message["tabIds"] as? [Int] ?? [], profile: profile)
        case "reset": resetThumbs(profile: profile)
        case "settings": reply["autoPiP"] = Shared.autoPictureInPicture
        case "log": log.info("extension [\(profile, privacy: .public)]: \(message["text"] as? String ?? "", privacy: .public)")
        default: break
        }

        let response = NSExtensionItem()
        response.userInfo = [SFExtensionMessageKey: reply]
        context.completeRequest(returningItems: [response], completionHandler: nil)
    }

    private func ensureDir(_ url: URL?) {
        guard let url else { return }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Everything written to the container is sealed to tabby's key (see `Sealed`). Without the
    /// key (tabby hasn't been opened yet) nothing is written.
    private func sealed(_ data: Data) -> Data? {
        guard let key = Sealed.publicKey() else { return nil }
        return try? Sealed.seal(data, to: key)
    }

    /// False if the state couldn't be stored, so the extension sends it again.
    private func writeState(_ message: [String: Any], profile: String) -> Bool {
        ensureDir(Shared.stateDir)
        guard let file = Shared.stateFile(profile: profile) else { return false }
        var state: [String: Any] = [
            "profile": profile,
            "focusedWindowId": message["focusedWindowId"] as? Int ?? -1,
            "focusedAt": message["focusedAt"] as? Double ?? 0,
            "updatedAt": Date().timeIntervalSince1970 * 1000,
            "windows": message["windows"] as? [Any] ?? [],
        ]
        if let version = message["version"] as? String { state["version"] = version }
        do {
            guard let data = sealed(try JSONSerialization.data(withJSONObject: state)) else { return false }
            try data.write(to: file, options: .atomic)
            Shared.postDarwin(Shared.stateChangedNote)
            return true
        } catch {
            log.error("state write failed: \(error.localizedDescription, privacy: .public)")
            return false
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
        let jpeg = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest), let data = sealed(jpeg as Data),
              (try? data.write(to: file, options: .atomic)) != nil else { return }
        Shared.postDarwin(Shared.thumbsChangedNote)
    }

    private func dropThumbs(_ tabIDs: [Int], profile: String) {
        for id in tabIDs {
            if let file = Shared.thumbFile(profile: profile, tabID: id) {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    // MARK: Icons

    /// Icons are named by a hash of their URL; private windows' icons live in `private/`.
    private func iconName(_ url: String, isPrivate: Bool) -> String {
        let hash = SHA256.hash(data: Data(url.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return isPrivate ? "private/\(hash)" : hash
    }

    private func existingIcons(_ urls: [String]) -> [String: String] {
        guard let dir = Shared.iconsDir else { return [:] }
        var found: [String: String] = [:]
        for url in urls {
            for name in [iconName(url, isPrivate: false), iconName(url, isPrivate: true)]
            where FileManager.default.fileExists(atPath: dir.appending(path: name).path) {
                found[url] = name
                // Still in use: icons no tab has asked for in a month are deleted.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.appending(path: name).path)
                break
            }
        }
        return found
    }

    /// Stores an icon the extension fetched, if it's an image; returns its file name.
    private func writeIcon(_ message: [String: Any]) -> String? {
        guard let url = message["url"] as? String, let dataURL = message["data"] as? String,
              let comma = dataURL.firstIndex(of: ","),
              let data = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let image = NSImage(data: data), image.isValid,
              let dir = Shared.iconsDir
        else { return nil }
        let name = iconName(url, isPrivate: message["private"] as? Bool ?? false)
        let file = dir.appending(path: name)
        ensureDir(file.deletingLastPathComponent())
        do {
            guard let sealed = sealed(data) else { return nil }
            try sealed.write(to: file, options: .atomic)
            return name
        } catch {
            log.error("icon write failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func forgetPrivateIcons() {
        guard let dir = Shared.iconsDir else { return }
        try? FileManager.default.removeItem(at: dir.appending(path: "private", directoryHint: .isDirectory))
    }

    /// Safari reuses tab ids after a relaunch, so a fresh extension start clears that profile's thumbnails.
    private func resetThumbs(profile: String) {
        // No private window outlives Safari.
        forgetPrivateIcons()
        guard let dir = Shared.thumbsDir,
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return }
        for name in files where name.hasPrefix("\(profile)_") || Self.isStale(dir.appending(path: name), name: name) {
            try? FileManager.default.removeItem(at: dir.appending(path: name))
        }
        pruneIcons()
        Shared.postDarwin(Shared.thumbsChangedNote)
    }

    /// A thumbnail whose writing was cut short, or one of a profile that hasn't run for a month.
    private static func isStale(_ file: URL, name: String) -> Bool {
        guard let date = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        else { return false }
        let age = -date.timeIntervalSinceNow
        return name.hasPrefix(".") && name.hasSuffix(".jpg") ? age > 60 : age > iconLifetime
    }

    private static let iconLifetime: TimeInterval = 30 * 24 * 3600

    /// Icons are kept by URL, and sites change theirs: the ones nothing has used for a month go.
    private func pruneIcons() {
        guard let dir = Shared.iconsDir,
              let files = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey]) else { return }
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let date = values.contentModificationDate,
                  -date.timeIntervalSinceNow > Self.iconLifetime else { continue }
            try? FileManager.default.removeItem(at: file)
        }
    }
}
