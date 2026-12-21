import FilaLog
import UIKit

/// Read the live preferences on every opening, including after a change in
/// the retained General page or after the backend handshake.
@MainActor
enum GeneralSettingsMenu {
    static func menu(from presenter: UIViewController) -> UIMenu {
        UIMenu(title: String(localized: "General"), children: [
            UIDeferredMenuElement.uncached { [weak presenter] completion in
                guard let presenter else { return completion([]) }
                completion(elements(from: presenter))
            },
        ])
    }

    private static func elements(from presenter: UIViewController) -> [UIMenuElement] {
        let preferences = AppPreferences.shared
        let session = FileSession.shared
        let isSandboxed = session.hello?.backend == .local(reach: .container)
        let selected: LaunchLocation = isSandboxed && preferences.launchLocation == .root ? .home : preferences.launchLocation
        let choose: (LaunchLocation) -> Void = { preferences.launchLocation = $0 }
        let choices: [LaunchLocation] = isSandboxed ? [.home, .lastVisited] : [.root, .home, .lastVisited]
        let fixed: [UIMenuElement] = choices.map { location in
            UIAction(
                title: GeneralSettingsViewController.name(of: location),
                state: selected == location ? .on : .off,
            ) { _ in choose(location) }
        }
        let launch = UIMenu(title: String(localized: "Open at Launch"), children: FilaMenu.groups(
            fixed,
            FilaMenu.collections { path in choose(.folder(path)) },
        ))
        let places: [UIMenuElement] = GeneralSettingsViewController.offeredPresets().map { preset in
            toggle(
                GeneralSettingsViewController.name(of: preset),
                enabled: session.local.isPresetEnabled(preset),
            ) { enabled in
                do { try session.local.setPreset(preset, enabled: enabled) }
                catch { FilaLog.error("preset not saved: \(error)") }
            }
        }
        let trash: [UIMenuElement] = FileActions.backendHasTrash ? [
            toggle(String(localized: "Use Trash"), enabled: preferences.usesTrash) { preferences.usesTrash = $0 },
            UIAction(
                title: String(localized: "Empty Trash"),
                image: UIImage(systemName: "trash"),
                attributes: session.trashHasItems ? .destructive : [.destructive, .disabled],
            ) { [weak presenter] _ in
                guard let presenter, let trashPath = session.trashDirectory else { return }
                FileActions(presenter: presenter, directory: trashPath).emptyTrash()
            },
        ] : []
        let scripts: [UIMenuElement] = SystemCapabilities.runsPrograms ? [
            toggle(String(localized: "Find Script Interpreters"), enabled: preferences.redirectsScriptInterpreters) {
                preferences.redirectsScriptInterpreters = $0
            },
        ] : []
        return [
            launch,
            toggle(String(localized: "Compact Layout"), enabled: preferences.usesCompactLayout) {
                preferences.usesCompactLayout = $0
            },
            toggle(String(localized: "Keep Folders on Top"), enabled: session.foldersFirst) {
                session.setFoldersFirst($0)
            },
            toggle(String(localized: "Show Hidden Files"), enabled: session.showsHidden) {
                session.setShowsHidden($0)
            },
            toggle(String(localized: "Remember Recents"), enabled: preferences.recordsRecents) {
                preferences.recordsRecents = $0
            },
        ] + trash + scripts + [
            UIMenu(title: String(localized: "Places"), children: FilaMenu.groups(
                places,
                [SettingsMenu.action(String(localized: "Reorder Places…"), from: presenter) {
                    GeneralSettingsViewController()
                }],
            )),
        ]
    }

    private static func toggle(
        _ title: String,
        enabled: Bool,
        available: Bool = true,
        update: @escaping (Bool) -> Void,
    ) -> UIAction {
        UIAction(title: title, attributes: available ? [] : .disabled, state: enabled ? .on : .off) { _ in
            guard available else { return }
            update(!enabled)
            NotificationCenter.default.post(name: .filaPreferencesChanged, object: nil)
        }
    }
}
