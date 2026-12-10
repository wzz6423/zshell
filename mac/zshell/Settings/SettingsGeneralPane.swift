//
//  SettingsGeneralPane.swift
//  zshell
//

import AppKit
import Combine

/// App-wide preferences that belong to no single surface: the language Zshell
/// uses, whether projects show the toolbar, the Git proxy, and the reset escape hatch.
final class SettingsGeneralPane: SettingsPaneViewController, NSTextFieldDelegate {
    private let languagePopUp = SettingsPopUpButton<AppLanguage>(
        items: AppLanguage.allCases.map { .value($0.title, $0) },
        onChange: { AppSettings.shared.language = $0 }
    )

    private let toolbarPopUp = SettingsPopUpButton<ToolbarVisibility>(
        items: [
            .value(String(localized: "Auto", comment: "Toolbar visibility that follows the project."), .auto),
            .value(String(localized: "Always Show", comment: "Toolbar visibility."), .always),
            .value(String(localized: "Hide", comment: "Toolbar visibility."), .hide),
        ],
        onChange: { AppSettings.shared.toolbarVisibility = $0 }
    )

    private let presencePopUp = SettingsPopUpButton<ApplicationPresence>(
        items: ApplicationPresence.allCases.map { .value($0.title, $0) },
        onChange: { AppSettings.shared.applicationPresence = $0 }
    )

    private let keepAwakePopUp = SettingsPopUpButton<KeepAwakeMode>(
        items: KeepAwakeMode.allCases.map { .value($0.title, $0) },
        onChange: { AppSettings.shared.keepAwakeMode = $0 }
    )

    private lazy var keepAwakeRow = SettingsRow(
        title: String(localized: "Keep computer awake"),
        description: KeepAwakeController.shared.statusDescription,
        control: keepAwakePopUp,
        symbolName: "moon.zzz"
    )

    private lazy var toolbarRow = SettingsRow(
        title: String(localized: "Toolbar"),
        control: toolbarPopUp,
        symbolName: "macwindow"
    )

    private lazy var languageGroup = SettingsGroup(rows: [
        SettingsRow(title: String(localized: "Language"), control: languagePopUp, symbolName: "globe"),
        SettingsRow(
            title: String(localized: "Show Zshell in"),
            description: String(localized: "With a menu bar icon, closing the last workspace window keeps its terminals running."),
            control: presencePopUp,
            symbolName: "menubar.rectangle"
        ),
        toolbarRow,
        keepAwakeRow,
    ])

    private let sortProjectsSwitch = SettingsSwitch { AppSettings.shared.sortProjectsByUsage = $0 }
    private let sortTabsSwitch = SettingsSwitch { AppSettings.shared.sortTabsByUsage = $0 }
    private let animationsSwitch = SettingsSwitch { AppSettings.shared.interfaceAnimations = $0 }
    private lazy var workspaceGroup = SettingsGroup(
        header: String(localized: "Workspace"),
        rows: [
            SettingsRow(
                title: String(localized: "Interface animations"),
                description: String(
                    localized: "Fade between settings, projects, and sessions, animate selection, and animate settings icons."),
                control: animationsSwitch,
                symbolName: "sparkles"
            ),
            SettingsRow(title: String(localized: "Sort projects by usage"), control: sortProjectsSwitch),
            SettingsRow(title: String(localized: "Sort tabs by usage"), control: sortTabsSwitch),
        ])

    private let gitProxySwitch = SettingsSwitch { AppSettings.shared.gitProxyEnabled = $0 }
    private let pullRequestStatusSwitch = SettingsSwitch { AppSettings.shared.showPullRequestStatus = $0 }
    private let gitProxyField = NSTextField()

    private lazy var gitProxyAddressRow = SettingsRow(
        title: String(localized: "Proxy address"),
        description: Self.gitProxyAddressDescription(isValid: true),
        control: gitProxyField,
        symbolName: "link"
    )

    private lazy var gitGroup = SettingsGroup(
        header: String(localized: "Git"),
        rows: [
            SettingsRow(title: String(localized: "Show pull request status"), control: pullRequestStatusSwitch),
            SettingsRow(
                title: String(localized: "Use proxy for Git"),
                description: String(
                    localized: "Applies to Git panel actions, pull request status, and Git in terminals opened afterwards."),
                control: gitProxySwitch,
                symbolName: "network"
            ),
            gitProxyAddressRow,
        ])

    private lazy var resetRow = SettingsButtonRow(
        title: String(localized: "Reset to Defaults"),
        alignTrailing: true
    ) { [weak self] in
        self?.settings.resetToDefaults()
    }

    override func makeGroups() -> [NSView] {
        // The reset button stands on its own rather than inside a group: it is
        // an action, not a setting, and hairlines around a lone button read as
        // an empty group.
        gitProxyField.controlSize = .small
        gitProxyField.placeholderString = GitProxy.defaultAddress
        gitProxyField.delegate = self
        gitProxyField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        return [languageGroup, workspaceGroup, gitGroup, resetRow]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observe(
            KeepAwakeController.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.syncKeepAwake()
            })
    }

    override func syncFromSettings() {
        languagePopUp.select(settings.language)
        presencePopUp.select(settings.applicationPresence)
        syncKeepAwake()
        toolbarPopUp.select(settings.toolbarVisibility)
        animationsSwitch.isOn = settings.interfaceAnimations
        sortProjectsSwitch.isOn = settings.sortProjectsByUsage
        sortTabsSwitch.isOn = settings.sortTabsByUsage
        pullRequestStatusSwitch.isOn = settings.showPullRequestStatus
        gitProxySwitch.isOn = settings.gitProxyEnabled
        gitGroup.setRowHidden(!SettingsVisibility.current.gitProxyEnabled, at: 2)
        if !isEditing(gitProxyField) {
            gitProxyField.stringValue = settings.gitProxyAddress
            gitProxyAddressRow.setDescription(
                Self.gitProxyAddressDescription(
                    isValid: GitProxy.normalized(settings.gitProxyAddress) != nil))
        }
        resetRow.button.isEnabled = !settings.isAtDefaults
    }

    private func syncKeepAwake() {
        keepAwakePopUp.select(settings.keepAwakeMode)
        keepAwakeRow.setDescription(KeepAwakeController.shared.statusDescription)
    }

    func controlTextDidChange(_ notification: Notification) {
        // Keep the last valid address in effect while the user is mid-edit.
        let isValid = GitProxy.normalized(gitProxyField.stringValue) != nil
        gitProxyAddressRow.setDescription(Self.gitProxyAddressDescription(isValid: isValid))
        if isValid { settings.gitProxyAddress = gitProxyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private func isEditing(_ field: NSTextField) -> Bool {
        field.currentEditor() != nil && view.window?.firstResponder === field.currentEditor()
    }

    private static func gitProxyAddressDescription(isValid: Bool) -> String {
        isValid
            ? String(localized: "HTTP, HTTPS, or SOCKS proxy URL. Changes apply to terminals opened afterwards.")
            : String(localized: "Enter a proxy URL such as http://127.0.0.1:7897.")
    }

}
