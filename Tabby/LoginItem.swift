import AppKit
import Darwin.bsm
import ServiceManagement

/// Launch at Login, as a launch agent rather than a plain login item: launchd starts tabby at
/// login and starts it again if it ever crashes, so Control-Tab, hidden profile windows and Mission
/// Control's shortcuts never stay broken. Quitting from the menu exits normally and stays quit.
enum LoginItem {
    static let label = "dev.mano.tabby.agent"
    private static let service = SMAppService.agent(plistName: label + ".plist")

    static var isEnabled: Bool { service.status == .enabled && pendingOff == nil }

    /// Returns whether tabby now opens at login.
    @discardableResult
    static func setEnabled(_ on: Bool) -> Bool {
        if on {
            pendingOff = nil
            if service.status != .enabled {
                do { try service.register() } catch {
                    log.error("login item: \(error.localizedDescription, privacy: .public)")
                }
            }
        } else if isAgent {
            pendingOff = session
        } else {
            unregister()
        }
        return isEnabled
    }

    // MARK: Turning off while launchd runs this copy

    /// macOS stops an agent's running copy as it unregisters it. So turned off in the agent's own
    /// copy, Launch at Login stays registered until tabby quits; until then this holds the login
    /// session it was turned off in.
    private static var pendingOff: String? {
        get { UserDefaults.standard.string(forKey: "loginItemOffPending") }
        set { UserDefaults.standard.set(newValue, forKey: "loginItemOffPending") }
    }

    /// This login: the Mac's boot and the audit session, which every login gets anew.
    private static var session: String {
        var size = 0
        sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0)
        var boot = [UInt8](repeating: 0, count: size)
        sysctlbyname("kern.bootsessionuuid", &boot, &size, nil, 0)
        var audit = auditinfo_addr()
        getaudit_addr(&audit, Int32(MemoryLayout<auditinfo_addr>.size))
        return String(decoding: boot.prefix { $0 != 0 }, as: UTF8.self) + "/\(audit.ai_asid)"
    }

    enum LaunchStep { case carryOn, unregister, unregisterAndExit }

    /// What a copy does as it starts, with Launch at Login turned off in the session `pendingOff`.
    /// The agent's copy started again in that session came back after a crash or an update, and
    /// stays. In a later one it was opened by the login it was told not to open at. A copy opened
    /// by hand isn't the one macOS stops, and turns it off for good.
    nonisolated static func launchStep(pendingOff: String?, session: String, isAgent: Bool) -> LaunchStep {
        guard let pendingOff else { return .carryOn }
        guard isAgent else { return .unregister }
        return pendingOff == session ? .carryOn : .unregisterAndExit
    }

    /// Finishes turning Launch at Login off if tabby couldn't when it last quit. True if this copy
    /// shouldn't have been opened, and should exit.
    static func finishTurningOffAtLaunch() -> Bool {
        let step = launchStep(pendingOff: pendingOff, session: session, isAgent: isAgent)
        if step != .carryOn { unregister() }
        return step == .unregisterAndExit
    }

    /// The last thing tabby does as it quits: macOS may stop it here.
    static func finishTurningOff() {
        if pendingOff != nil { unregister() }
    }

    private static func unregister() {
        // Settings saved just now are written out before macOS can stop tabby.
        UserDefaults.standard.synchronize()
        if service.status == .enabled {
            do { try service.unregister() } catch {
                log.error("login item: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        pendingOff = nil
    }

    // MARK: Which copy runs

    /// Earlier versions registered the app itself as a login item: move that over to the agent.
    static func migrate() {
        guard SMAppService.mainApp.status == .enabled else { return }
        try? SMAppService.mainApp.unregister()
        setEnabled(true)
    }

    /// Whether launchd started this copy.
    static var isAgent: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == label }

    /// Opened some other way (Finder, Spotlight, after an update) while the agent is on: asks launchd
    /// to start tabby instead, so the running copy is the one it watches. False if that failed, and
    /// this copy should carry on.
    static func handOffToAgent() -> Bool {
        guard isEnabled, !isAgent else { return false }
        return kickstart()
    }

    /// This is the agent's copy, but another copy is running: one that's handing over and about to
    /// exit, or one opened while Launch at Login was off, which then turned it on. Waits a moment
    /// for a hand-over; true if the other copy stays, and this one should step aside.
    static func anotherCopyStays() -> Bool {
        guard isAgent else { return false }
        var others = NSRunningApplication.runningApplications(withBundleIdentifier: Shared.appBundleID)
            .map(\.processIdentifier).filter { $0 != getpid() }
        let deadline = Date().addingTimeInterval(2)
        while !others.isEmpty, Date() < deadline {
            usleep(50_000)
            others = others.filter { kill($0, 0) == 0 }
        }
        return !others.isEmpty
    }

    @discardableResult
    static func kickstart(restarting: Bool = false) -> Bool {
        let launchctl = Process()
        launchctl.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        // -k stops the running copy (this one) first.
        launchctl.arguments = ["kickstart"] + (restarting ? ["-k"] : []) + ["gui/\(getuid())/\(label)"]
        do {
            try launchctl.run()
            launchctl.waitUntilExit()
            return launchctl.terminationStatus == 0
        } catch {
            log.error("kickstart: \(error.localizedDescription, privacy: .public)")
            return false
        }
    }
}
