import AppKit
import CryptoKit
import Foundation
import ImageIO
import SafariServices
import Synchronization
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
        Self.firstProfile.withLock { $0 = $0 ?? profile }

        var reply: [String: Any] = ["profile": profile]
        switch message["type"] as? String {
        case "state": reply["stored"] = writeState(message, profile: profile)
        case "icon-check": reply["icons"] = existingIcons(message["urls"] as? [String] ?? [])
        case "icon": reply["icon"] = writeIcon(message)
        case "forget-private": forgetPrivateIcons()
        case "thumb": reply["stored"] = autoreleasepool { writeThumb(message, profile: profile) }
        case "drop": dropThumbs(message["tabIds"] as? [Int] ?? [], profile: profile)
        case "reset": resetThumbs(profile: profile)
        case "settings":
            let known = Self.keys.withLock { $0 }
            reply["autoPiP"] = known?.autoPiP ?? Shared.autoPictureInPicture
            reply["thumbnails"] = known?.thumbnails ?? true
            if let known { reply["noThumbnails"] = known.noThumbnails }
        case "key": takeKeys(message)
        case "command-s":
            if let answer = (message["answer"] as? String).flatMap(Shared.CommandSAnswer.init) { Shared.postDarwin(answer.note) }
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
    private func sealed(_ data: Data, for file: URL) -> Data? {
        guard let key = Self.keys.withLock({ $0 })?.seal else { askForKey(); return nil }
        return try? Sealed.seal(data, to: key, as: Sealed.name(of: file))
    }

    /// What tabby.app handed over through the extension, held only in memory: the key files are
    /// sealed to, the key icon files are named with, and the settings the handler enforces.
    private struct Keys {
        var seal: Sealed.PublicKey
        var names: SymmetricKey
        var autoPiP: Bool
        var thumbnails: Bool
        /// Thumbnails are kept with their text painted over (see `TextHiding`).
        var hideText: Bool
        /// Sites that never get a thumbnail, as the extension names them (see `SiteList`).
        var noThumbnails: [String]
    }
    private static let keys = Mutex<Keys?>(nil)
    private static let lastAsked = Mutex<Date>(.distantPast)

    private func takeKeys(_ message: [String: Any]) {
        guard let seal = (message["key"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let key = try? Sealed.PublicKey(rawRepresentation: seal),
              let names = (message["names"] as? String).flatMap({ Data(base64Encoded: $0) }), names.count == 32
        else { return }
        Self.keys.withLock {
            $0 = Keys(seal: key, names: SymmetricKey(data: names), autoPiP: message["autoPiP"] as? Bool ?? true,
                      thumbnails: message["thumbnails"] as? Bool ?? true,
                      // An extension from before this setting doesn't pass it on: text stays hidden.
                      hideText: message["hideText"] as? Bool ?? true,
                      noThumbnails: message["noThumbnails"] as? [String] ?? [])
        }
    }

    /// Tells tabby.app, if it's running, that the handler needs the key again.
    private func askForKey() {
        let ask = Self.lastAsked.withLock { last in
            guard -last.timeIntervalSinceNow > 2 else { return false }
            last = Date()
            return true
        }
        if ask { Shared.postDarwin(Shared.needKeyNote) }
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
            guard let data = sealed(try JSONSerialization.data(withJSONObject: state), for: file) else { return false }
            try data.write(to: file, options: .atomic)
            Shared.postDarwin(Shared.stateChangedNote)
            return true
        } catch {
            log.error("state write failed: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }

    /// True once the thumbnail is on disk: the extension then doesn't send the same picture again.
    private func writeThumb(_ message: [String: Any], profile: String) -> Bool {
        guard let settings = Self.keys.withLock({ $0 }) else { askForKey(); return false }
        // The extension leaves listed sites alone; this makes sure. One from before this says no host.
        if let host = message["host"] as? String, SiteList.covers(host, settings.noThumbnails) { return false }
        guard settings.thumbnails,
              let tabID = message["tabId"] as? Int,
              let dataURL = message["data"] as? String,
              let comma = dataURL.firstIndex(of: ","),
              let raw = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(raw as CFData, nil)
        else { return false }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Shared.thumbMaxPixels,
        ]
        guard var image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return false }
        if settings.hideText {
            // If the text can't be looked for, no picture is kept.
            guard let hidden = TextHiding.hidingText(in: image, from: source) else { return false }
            image = hidden
        }

        ensureDir(Shared.thumbsDir)
        guard let file = Shared.thumbFile(profile: profile, tabID: tabID) else { return false }
        let jpeg = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.88] as CFDictionary)
        guard CGImageDestinationFinalize(dest), let data = sealed(jpeg as Data, for: file),
              (try? data.write(to: file, options: .atomic)) != nil else { return false }
        Shared.postDarwin(Shared.thumbsChangedNote)
        return true
    }

    private func dropThumbs(_ tabIDs: [Int], profile: String) {
        for id in tabIDs {
            if let file = Shared.thumbFile(profile: profile, tabID: id) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        Shared.postDarwin(Shared.thumbsChangedNote)
    }

    // MARK: Icons

    /// Icons are named by a keyed hash of their URL; private windows' icons live in `private/`.
    private func iconName(_ url: String, isPrivate: Bool) -> String? {
        guard let key = Self.keys.withLock({ $0 })?.names else { askForKey(); return nil }
        let hash = Sealed.iconName(url, key: key)
        return isPrivate ? "private/\(hash)" : hash
    }

    private func existingIcons(_ urls: [String]) -> [String: String] {
        guard let dir = Shared.iconsDir else { return [:] }
        var found: [String: String] = [:]
        for url in urls {
            for name in [iconName(url, isPrivate: false), iconName(url, isPrivate: true)].compactMap({ $0 })
            where FileManager.default.fileExists(atPath: dir.appending(path: name).path) {
                found[url] = name
                // Still in use: icons no tab has asked for in a month are deleted.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: dir.appending(path: name).path)
                break
            }
        }
        return found
    }

    /// Stores an icon the extension fetched, if it's an image, as a small PNG drawn here (the
    /// site's own bytes go no further than this sandbox); returns its file name.
    private func writeIcon(_ message: [String: Any]) -> String? {
        guard let url = message["url"] as? String, let dataURL = message["data"] as? String,
              let comma = dataURL.firstIndex(of: ","),
              let fetched = Data(base64Encoded: String(dataURL[dataURL.index(after: comma)...])),
              let data = IconImage.png(from: fetched),
              let dir = Shared.iconsDir,
              let name = iconName(url, isPrivate: message["private"] as? Bool ?? false)
        else { return nil }
        let file = dir.appending(path: name)
        ensureDir(file.deletingLastPathComponent())
        do {
            guard let sealed = sealed(data, for: file) else { return nil }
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

    /// The first profile to report since this process started, which is as Safari starts. No private
    /// window outlives Safari, so what the last session left goes when that profile's page starts,
    /// once. A profile that starts later leaves the icons alone: another's private window may be open.
    private static let firstProfile = Mutex<String?>(nil)
    private static let forgotPrivateIcons = Mutex<Bool>(false)

    /// Safari reuses tab ids after a relaunch, so a fresh extension start clears that profile's thumbnails.
    private func resetThumbs(profile: String) {
        if Self.firstProfile.withLock({ $0 }) == profile, Self.forgotPrivateIcons.withLock({ done in
            defer { done = true }
            return !done
        }) { forgetPrivateIcons() }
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
