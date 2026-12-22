import AppIntents
import AppKit

/// Actions for the Shortcuts app and Spotlight: tabby's shortcuts, for other keys, automations and
/// launchers. They run in tabby itself, and do nothing its own shortcuts don't.
struct SwitchProfileIntent: AppIntent {
    static let title: LocalizedStringResource = "Switch to Safari Profile"
    static let description = IntentDescription(
        "Brings the profile’s last window forward in Safari, in place of the window in front, as Control-1 to Control-9 do.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Profile") var profile: ProfileEntity

    static var parameterSummary: some ParameterSummary { Summary("Switch Safari to \(\.$profile)") }

    @MainActor func perform() async throws -> some IntentResult {
        guard Settings.profileShortcuts else { throw ActionError.profileShortcutsOff }
        let app = try await AppDelegate.controllingSafari()
        guard let target = app.profiles.profile(id: profile.id) else { throw ActionError.noProfile }
        // A hidden Safari's windows all count as hidden: it has to be back before they're looked at.
        if NSRunningApplication.runningApplications(withBundleIdentifier: SafariBridge.bundleID).first?.isHidden == true {
            await app.bridge.events.activate()
        }
        if let failure = await app.profiles.switchTo(target) { throw ActionError.failed(failure) }
        await app.bridge.events.activate()
        return .result()
    }
}

struct CopyLinkIntent: AppIntent {
    static let title: LocalizedStringResource = "Copy Current Safari Link"
    static let description = IntentDescription("Copies the link of the page in Safari’s front window, and returns it.")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "As Markdown", description: "Copies [page title](link) instead.", default: false) var asMarkdown: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("Copy the current Safari link") { \.$asMarkdown }
    }

    @MainActor func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let app = try await AppDelegate.controllingSafari()
        guard let page = await app.bridge.currentPage(title: asMarkdown) else { throw ActionError.noAnswer }
        guard let link = app.copy(page, asMarkdown: asMarkdown, over: app.bridge.focusedWindow()?.frame) else {
            throw ActionError.noAddress
        }
        return .result(value: link)
    }
}

/// What the Shortcuts app and Spotlight offer without a shortcut being made first.
struct TabbyShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: SwitchProfileIntent(),
                    phrases: ["Switch to \(\.$profile) with \(.applicationName)", "Switch Safari profile with \(.applicationName)"],
                    shortTitle: "Switch Safari Profile", systemImageName: "person.2")
        AppShortcut(intent: CopyLinkIntent(),
                    phrases: ["Copy the Safari link with \(.applicationName)"],
                    shortTitle: "Copy Safari Link", systemImageName: "link")
    }
}

/// A Safari profile, by the name tabby has learned.
struct ProfileEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Safari Profile"
    static let defaultQuery = ProfileQuery()

    let id: String
    let name: String
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }

    init(_ profile: ProfileSwitcher.Profile) {
        id = profile.id
        name = profile.name ?? (profile.id == "default" ? "Default" : "Unnamed")
    }
}

/// The profiles in the order of their shortcuts.
struct ProfileQuery: EntityStringQuery {
    @MainActor func entities(for identifiers: [String]) async throws -> [ProfileEntity] {
        identifiers.compactMap { AppDelegate.running?.profiles.profile(id: $0) }.map(ProfileEntity.init)
    }

    @MainActor func entities(matching string: String) async throws -> [ProfileEntity] {
        try await suggestedEntities().filter { $0.name.localizedCaseInsensitiveContains(string) }
    }

    @MainActor func suggestedEntities() async throws -> [ProfileEntity] {
        AppDelegate.running?.profiles.profiles.map(ProfileEntity.init) ?? []
    }
}

/// Why an action couldn't be done, as the Shortcuts app shows it.
enum ActionError: Error, CustomLocalizedStringResourceConvertible {
    case safariNotOpen, controlOff, profileShortcutsOff, noProfile, noAddress, noAnswer
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .safariNotOpen: "Safari isn’t open."
        case .controlOff: "Safari control is off. Turn on tabby → Safari in System Settings → Privacy & Security → Automation."
        case .profileShortcutsOff: "Profile Shortcuts is off in tabby’s Settings."
        case .noProfile: "tabby doesn’t know this profile any more."
        case .noAddress: "This page has no address to copy."
        case .noAnswer: "Safari didn’t answer."
        case .failed(let reason): "\(reason)"
        }
    }
}

private extension AppDelegate {
    static var running: AppDelegate? { NSApp.delegate as? AppDelegate }

    /// tabby, once it's sure that Safari is open and does what it's asked.
    static func controllingSafari() async throws -> AppDelegate {
        guard let running, let control = await running.bridge.controlForAction() else { throw ActionError.safariNotOpen }
        guard control == .allowed else { throw ActionError.controlOff }
        return running
    }
}
