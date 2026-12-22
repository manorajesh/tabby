import AppKit
import Security

/// Checks GitHub for a newer release and installs it in place: downloads the zip, checks that the
/// new app is signed by the same team as this one, swaps it in and relaunches.
///
/// Checks run once a day in the background (a single small request to GitHub's API), unless
/// Settings → Check for Updates Daily is off, and whenever the menu's Check for Updates is clicked.
/// Used on the main thread only.
final class Updater {
    nonisolated struct Release: Equatable {
        let version: String
        let zip: URL
        let page: URL
        /// The zip's size in bytes, as GitHub lists it.
        var size: Int? = nil
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, Double)
        case installing(Release)
        case failed(String)
    }

    private(set) var state: State = .idle {
        didSet { if state != oldValue { onChange?() } }
    }
    /// Called on the main thread whenever `state` changes.
    var onChange: (() -> Void)?
    /// The app being updated and its version; replaceable for testing.
    var appURL = Bundle.main.bundleURL
    var currentVersion = AppInfo.version
    /// Runs once the new app is in place: by default, quits and reopens it.
    var relaunch: @MainActor (URL) -> Void = Updater.relaunchApp

    private static let latestURL = URL(string: "https://api.github.com/repos/manorajesh/tabby/releases/latest")!
    nonisolated private static let downloadPrefix = "https://github.com/manorajesh/tabby/releases/download/"
    private static let lastCheckKey = "lastUpdateCheck"
    nonisolated private static let interval: TimeInterval = 24 * 60 * 60
    nonisolated private static let retryInterval: TimeInterval = 30 * 60
    /// When GitHub was last asked, whether or not it answered.
    private var lastAttempt = Date.distantPast
    private var timer: Timer?
    private var progress: NSKeyValueObservation?

    /// Starts or stops the daily background check to match the setting. Safe to call again.
    func start() {
        timer?.invalidate()
        timer = nil
        // A dev build is never replaced behind your back; Check for Updates still works.
        guard Settings.automaticUpdateChecks, !AppInfo.isDev else { return }
        // For a Mac that never leaves Safari. A timer stands still while the Mac sleeps, so one a
        // day long would come round every few days: this one only asks whether a check is due.
        let timer = Timer(fire: Date(timeIntervalSinceNow: 10), interval: 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
        timer.tolerance = 15 * 60
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer
    }

    /// The daily check, if it's time for it. Called when Safari comes to the front, when the Mac
    /// wakes and every hour or so. Whatever the menu's row shows, a failure included, stays until
    /// there's something new to show.
    func checkIfDue() {
        guard Settings.automaticUpdateChecks, !AppInfo.isDev else { return }
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        if Self.isCheckDue(at: Date(), lastSuccess: last, lastAttempt: lastAttempt) { check(quietly: true) }
    }

    /// A day after the last answer, and half an hour after the last try. A date in the future, from
    /// a clock that was wrong, doesn't put checks off for longer than that.
    nonisolated static func isCheckDue(at now: Date, lastSuccess: Date, lastAttempt: Date) -> Bool {
        abs(now.timeIntervalSince(lastSuccess)) > interval && abs(now.timeIntervalSince(lastAttempt)) > retryInterval
    }

    /// A finished "up to date" or a failure only shows until the menu next opens.
    func menuWillOpen() {
        switch state {
        case .upToDate, .failed: state = .idle
        default: break
        }
    }

    // MARK: Checking

    /// Asks GitHub for the latest release. A quiet check never reports "up to date" or errors.
    func check(quietly: Bool = false) {
        switch state {
        case .checking, .downloading, .installing: return
        default: break
        }
        lastAttempt = Date()
        if !quietly { state = .checking }
        var request = URLRequest(url: Self.latestURL, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("tabby/\(AppInfo.version)", forHTTPHeaderField: "User-Agent")
        let session = URLSession(configuration: .ephemeral)
        session.dataTask(with: request) { data, response, error in
            session.finishTasksAndInvalidate()
            let result = Self.parse(data: data, response: response, error: error)
            Self.onMain { self.finishCheck(result, quietly: quietly) }
        }.resume()
    }

    nonisolated private static func parse(data: Data?, response: URLResponse?, error: Error?) -> Result<Release, UpdateError> {
        if let error { return .failure(.network(error.localizedDescription)) }
        guard let data, (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let page = (json["html_url"] as? String).flatMap(URL.init(string:)),
              let assets = json["assets"] as? [[String: Any]],
              let asset = assets.first(where: { ($0["browser_download_url"] as? String)?.hasSuffix(".zip") == true }),
              let zip = (asset["browser_download_url"] as? String).flatMap(URL.init(string:)),
              // Only this project's own releases on GitHub are downloaded.
              zip.absoluteString.hasPrefix(downloadPrefix)
        else { return .failure(.network("GitHub didn't answer as expected.")) }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return .success(Release(version: version, zip: zip, page: page, size: asset["size"] as? Int))
    }

    private func finishCheck(_ result: Result<Release, UpdateError>, quietly: Bool) {
        if case .downloading = state { return }
        if case .installing = state { return }
        switch result {
        case .success(let release):
            UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
            if Self.isNewer(release.version, than: currentVersion) {
                log.info("update available: \(release.version, privacy: .public)")
                state = .available(release)
            } else if !quietly {
                state = .upToDate
            } else if case .checking = state {
                state = .idle
            }
        case .failure(let error):
            log.error("update check: \(error.message, privacy: .public)")
            if !quietly { state = .failed("Couldn't check for updates") }
        }
    }

    nonisolated static func isNewer(_ candidate: String, than current: String) -> Bool {
        let a = candidate.split(separator: ".").map { Int($0) ?? 0 }
        let b = current.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0, y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    // MARK: Installing

    /// Downloads and installs `release` over the running app, then relaunches it.
    func install() {
        guard case .available(let release) = state else { return }
        let appURL = self.appURL, currentVersion = self.currentVersion
        // Without write access (say, an admin installed tabby), the release page does the job.
        guard FileManager.default.isWritableFile(atPath: appURL.deletingLastPathComponent().path),
              FileManager.default.isWritableFile(atPath: appURL.path) else {
            NSWorkspace.shared.open(release.page)
            return
        }
        state = .downloading(release, 0)
        let session = URLSession(configuration: .ephemeral)
        let task = session.downloadTask(with: release.zip) { location, response, error in
            session.finishTasksAndInvalidate()
            // The file at `location` is removed when this returns: unpack it now.
            let result: Result<URL, UpdateError>
            if let error {
                result = .failure(.network(error.localizedDescription))
            } else if let location, let expected = release.size,
                      let size = (try? location.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size != expected {
                // Cut short: fail here, not halfway through unzipping.
                result = .failure(.network("The download is \(size) bytes, not \(expected)."))
            } else if let location, (response as? HTTPURLResponse)?.statusCode == 200 {
                do throws(UpdateError) { result = .success(try Self.unpack(location, replacing: appURL, newerThan: currentVersion)) }
                catch { result = .failure(error) }
            } else {
                result = .failure(.network("The download didn't finish."))
            }
            Self.onMain { self.finishDownload(result, release: release, appURL: appURL) }
        }
        progress = task.progress.observe(\Progress.fractionCompleted) { @Sendable [weak self] p, _ in
            let fraction = p.fractionCompleted
            Self.onMain {
                guard let self, case .downloading(let r, let old) = self.state, fraction - old >= 0.02 || fraction >= 1 else { return }
                self.state = .downloading(r, fraction)
            }
        }
        task.resume()
    }

    /// Unzips the download next to the app (same volume, so the swap is a rename) and checks it.
    nonisolated private static func unpack(_ zip: URL, replacing appURL: URL,
                                           newerThan currentVersion: String) throws(UpdateError) -> URL {
        let app: URL?
        do {
            let fm = FileManager.default
            let folder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: appURL, create: true)
            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = ["-x", "-k", zip.path, folder.path]
            try ditto.run()
            ditto.waitUntilExit()
            app = ditto.terminationStatus == 0
                ? try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).first { $0.pathExtension == "app" }
                : nil
        } catch {
            throw .invalid(error.localizedDescription)
        }
        guard let app else { throw .invalid("The download couldn't be opened.") }
        try verify(app, against: appURL, newerThan: currentVersion)
        return app
    }

    /// The new app must be tabby, newer, and signed by the same team as the installed one.
    nonisolated private static func verify(_ app: URL, against current: URL,
                                           newerThan currentVersion: String) throws(UpdateError) {
        // Not Bundle, which remembers what it first read at a path: the app is checked twice.
        guard let info = CFBundleCopyInfoDictionaryForURL(app as CFURL) as? [String: Any],
              let identifier = info["CFBundleIdentifier"] as? String, identifier == Bundle(url: current)?.bundleIdentifier,
              let version = info["CFBundleShortVersionString"] as? String, isNewer(version, than: currentVersion),
              info["TabbyChannel"] as? String != "dev"
        else { throw .invalid("The download isn't a newer release of tabby.") }
        guard let team = teamIdentifier(of: current) else {
            throw .invalid("This copy of tabby isn't signed, so updates can't be checked.")
        }
        let text = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
        var requirement: SecRequirement?
        var code: SecStaticCode?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode
                                                          | kSecCSStrictValidate), requirement) == errSecSuccess
        else { throw .invalid("The download isn't signed by tabby's developer.") }
    }

    nonisolated private static func teamIdentifier(of app: URL) -> String? {
        var code: SecStaticCode?
        var info: CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess
        else { return nil }
        return (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    }

    private func finishDownload(_ result: Result<URL, UpdateError>, release: Release, appURL: URL) {
        progress = nil
        switch result {
        case .failure(let error):
            log.error("update: \(error.message, privacy: .public)")
            state = .failed(error.isNetwork ? "Couldn't download the update" : "Couldn't install the update")
        case .success(let newApp):
            state = .installing(release)
            // Let the menu draw "Installing" before the swap and relaunch.
            let pause = Timer(timeInterval: 0.4, repeats: false) { _ in
                MainActor.assumeIsolated { self.replace(appURL, with: newApp) }
            }
            RunLoop.main.add(pause, forMode: .common)
        }
    }

    /// Swaps the new app into place, then quits and reopens it once this process has exited.
    private func replace(_ appURL: URL, with newApp: URL) {
        do {
            // Again: since it was checked, other programs could have changed it where it lay.
            try Self.verify(newApp, against: appURL, newerThan: currentVersion)
            _ = try FileManager.default.replaceItemAt(appURL, withItemAt: newApp)
        } catch {
            let reason = (error as? UpdateError)?.message ?? error.localizedDescription
            log.error("update swap: \(reason, privacy: .public)")
            state = .failed("Couldn't install the update")
            return
        }
        try? FileManager.default.removeItem(at: newApp.deletingLastPathComponent())
        relaunch(appURL)
    }

    private static func relaunchApp(_ appURL: URL) {
        // Started by launchd: it restarts tabby from the new copy itself. (A helper process would
        // be stopped along with tabby, and a clean exit isn't restarted.) Hidden profile windows
        // stay hidden across the restart.
        if LoginItem.isAgent, LoginItem.kickstart(restarting: true) { return }
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                              "sh", String(ProcessInfo.processInfo.processIdentifier), appURL.path]
        do {
            try relaunch.run()
        } catch {
            log.error("relaunch: \(error.localizedDescription, privacy: .public)")
        }
        NSApp.terminate(nil)
    }
}

extension Updater {
    /// Runs `block` on the main thread even while a menu is open: menus track in a run loop mode
    /// that doesn't drain the main dispatch queue.
    nonisolated static func onMain(_ block: @escaping @MainActor @Sendable () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated(block) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}

nonisolated enum UpdateError: Error {
    case network(String)
    case invalid(String)

    var message: String {
        switch self {
        case .network(let m), .invalid(let m): m
        }
    }

    var isNetwork: Bool { if case .network = self { true } else { false } }
}
