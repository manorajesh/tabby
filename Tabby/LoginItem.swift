import AppKit
import ServiceManagement

/// Launch at Login, as a launch agent rather than a plain login item: launchd starts tabby at
/// login and starts it again if it ever crashes, so Control-Tab, hidden profile windows and Mission
/// Control's shortcuts never stay broken. Quitting from the menu exits normally and stays quit.
enum LoginItem {
    static let label = "dev.mano.tabby.agent"
    private static let service = SMAppService.agent(plistName: label + ".plist")

    static var isEnabled: Bool { service.status == .enabled }

    /// Returns whether tabby now opens at login.
    @discardableResult
    static func setEnabled(_ on: Bool) -> Bool {
        do {
            if on { try service.register() } else { try service.unregister() }
        } catch {
            log.error("login item: \(error.localizedDescription, privacy: .public)")
        }
        return isEnabled
    }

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
