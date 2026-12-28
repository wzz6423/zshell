//
//  SettingsAppearancePane.swift
//  zshell
//

import AppKit
import Combine
import GhosttyTheme

/// Light/dark appearance, the color theme for each, and the fonts the terminal
/// and sidebars draw with.
final class SettingsAppearancePane: SettingsPaneViewController, NSTextFieldDelegate {
    /// Installed fixed-pitch families (bundled default first).
    private let families = TerminalFont.selectableFamilies()
    private let fallbackFamilies = TerminalFont.selectableCJKFallbackFamilies()

    private let themePicker = SettingsThemePicker { AppSettings.shared.theme = $0 }

    private let iconPicker = SettingsApplicationIconPicker {
        AppSettings.shared.applicationIcon = $0
    }

    private let darkThemePopUp = SettingsPopUpButton<String>(
        items: Theme.commonDarkThemes.map { .value($0.name, $0.name) },
        onChange: { AppSettings.shared.themeDark = $0 }
    )

    private let lightThemePopUp = SettingsPopUpButton<String>(
        items: Theme.commonLightThemes.map { .value($0.name, $0.name) },
        onChange: { AppSettings.shared.themeLight = $0 }
    )

    private let terminalThemeOnlySwitch = SettingsSwitch {
        AppSettings.shared.terminalThemeOnly = $0
    }

    private let minimumContrastRow = SettingsSliderRow(
        title: String(localized: "Minimum contrast"),
        range: TerminalContrast.minimumRatioRange,
        format: .ratio,
        step: 0.1,
        showsStepper: true,
        symbolName: "circle.lefthalf.filled",
        symbolColor: SettingsCategory.appearance.iconColor,
        description: String(localized: "Set to 1 to keep original terminal colors."),
        onChange: { AppSettings.shared.terminalMinimumContrast = $0 }
    )

    private let sidebarDoubleClickSwitch = SettingsSwitch { AppSettings.shared.sidebarDoubleClickNewSession = $0 }

    private lazy var familyPopUp = SettingsPopUpButton<String>(
        items: [
            // The empty tag is the bundled family: a config naming no family
            // must keep following the bundled default across app updates.
            .value(String(localized: "\(TerminalFont.bundledFamily) (Bundled)"), ""),
            .separator,
        ] + families.dropFirst().map { .value($0, $0) },
        onChange: { AppSettings.shared.fontFamily = $0 }
    )

    private lazy var fallbackFamilyPopUp = SettingsPopUpButton<String>(
        items: [
            .value(String(localized: "System Default"), ""),
            .separator,
        ] + fallbackFamilies.map { .value($0, $0) },
        onChange: { AppSettings.shared.fontFallbackFamily = $0 }
    )

    private let fontSizeRow = SettingsSliderRow(
        title: String(localized: "Size"),
        range: AppSettings.fontSizeRange,
        format: .points,
        step: 1,
        showsStepper: true,
        onChange: { AppSettings.shared.fontSize = $0 }
    )

    private let sidebarFontSizeRow = SettingsSliderRow(
        title: String(localized: "Font size"),
        range: AppSettings.sidebarFontSizeRange,
        format: .points,
        step: 1,
        showsStepper: true,
        accessibilityLabel: String(localized: "Sidebar font size"),
        onChange: { AppSettings.shared.sidebarFontSize = $0 }
    )

    private let interfaceScaleRow = SettingsSliderRow(
        title: String(localized: "Interface size"),
        range: AppSettings.interfaceScaleRange,
        format: .percent,
        step: 0.05,
        showsStepper: true,
        accessibilityLabel: String(localized: "Interface size"),
        onChange: { AppSettings.shared.interfaceScale = $0 }
    )

    private let thickenSwitch = SettingsSwitch { AppSettings.shared.fontThicken = $0 }
    private let ligaturesSwitch = SettingsSwitch { AppSettings.shared.fontLigatures = $0 }
    private let featuresField = NSTextField()
    private lazy var featuresRow = SettingsRow(
        title: String(localized: "OpenType features"),
        description: Self.featuresDescription(isValid: true),
        control: featuresField
    )

    private let thickenStrengthRow = SettingsSliderRow(
        title: String(localized: "Stroke strength"),
        range: AppSettings.fontThickenStrengthRange,
        format: .integer,
        step: 1,
        showsStepper: false,
        onChange: { AppSettings.shared.fontThickenStrength = Int($0) }
    )

    private let lineHeightRow = SettingsSliderRow(
        title: String(localized: "Line height"),
        range: AppSettings.terminalLineHeightRange,
        format: .percent,
        step: 0.05,
        showsStepper: true,
        onChange: { AppSettings.shared.terminalLineHeight = $0 }
    )

    private let cellWidthRow = SettingsSliderRow(
        title: String(localized: "Cell width"),
        range: AppSettings.terminalCellWidthRange,
        format: .percent,
        step: 0.05,
        showsStepper: true,
        symbolName: "arrow.left.and.right",
        symbolColor: SettingsCategory.appearance.iconColor,
        onChange: { AppSettings.shared.terminalCellWidth = $0 }
    )

    private let paneFocusRingSwitch = SettingsSwitch {
        AppSettings.shared.showPaneFocusRing = $0
    }

    private let paneFocusRingOpacityRow = SettingsSliderRow(
        title: String(localized: "Opacity"),
        range: AppSettings.paneFocusRingOpacityRange,
        format: .percent,
        step: 0.05,
        showsStepper: false,
        accessibilityLabel: String(localized: "Pane focus ring opacity"),
        onChange: { AppSettings.shared.paneFocusRingOpacity = $0 }
    )

    private let dimUnfocusedSplitsSwitch = SettingsSwitch {
        AppSettings.shared.dimUnfocusedSplits = $0
    }

    private let unfocusedSplitDimOpacityRow = SettingsSliderRow(
        title: String(localized: "Dimming intensity"),
        range: AppSettings.unfocusedSplitDimOpacityRange,
        format: .percent,
        step: 0.05,
        showsStepper: false,
        accessibilityLabel: String(localized: "Unfocused split dimming intensity"),
        onChange: { AppSettings.shared.unfocusedSplitDimOpacity = $0 }
    )

    private let preview = FontThickenPreviewView(frame: .zero)
    private let cursorShapeView = TerminalCursorShapeSettingsView(frame: .zero)
    private let cursorBlinkingView = TerminalCursorBlinkingSettingsView(frame: .zero)
    private let terminalBackgroundBlurSwitch = SettingsSwitch { AppSettings.shared.terminalBackgroundBlur = $0 }
    private let terminalPaddingColorPopUp = SettingsPopUpButton<TerminalPaddingColor>(
        items: TerminalPaddingColor.allCases.map { .value($0.title, $0) },
        onChange: { AppSettings.shared.terminalPaddingColor = $0 }
    )
    private let terminalBackgroundOpacityRow = SettingsSliderRow(
        title: String(localized: "Opacity"),
        range: AppSettings.terminalBackgroundOpacityRange,
        format: .percent,
        step: 0.05,
        showsStepper: false,
        accessibilityLabel: String(localized: "Terminal background opacity"),
        onChange: { AppSettings.shared.terminalBackgroundOpacity = $0 }
    )
    private lazy var backgroundGroup = SettingsGroup(
        header: String(localized: "Background"),
        rows: [
            terminalBackgroundOpacityRow,
            SettingsRow(title: String(localized: "Blur behind window"), control: terminalBackgroundBlurSwitch),
            SettingsRow(
                title: String(localized: "Padding color"),
                description: String(
                    localized: "Automatic keeps prompts and partially colored rows from extending vertically. Always extends every edge."),
                control: terminalPaddingColorPopUp,
                symbolName: "rectangle.inset.filled",
                symbolColor: SettingsCategory.appearance.iconColor
            ),
        ])
    private lazy var fontGroup = SettingsGroup(
        header: String(localized: "Font"),
        rows: [
            SettingsRow(title: String(localized: "Latin family"), control: familyPopUp),
            SettingsRow(title: String(localized: "CJK fallback"), control: fallbackFamilyPopUp),
            fontSizeRow,
            lineHeightRow,
            cellWidthRow,
            SettingsRow(title: String(localized: "Font ligatures"), control: ligaturesSwitch),
            featuresRow,
            SettingsRow(title: String(localized: "Thicken font strokes"), control: thickenSwitch),
            thickenStrengthRow,
            SettingsCustomRow(preview),
        ])
    private lazy var panesGroup = SettingsGroup(
        header: String(localized: "Panes"),
        rows: [
            SettingsRow(title: String(localized: "Show focus ring on active pane"), control: paneFocusRingSwitch),
            paneFocusRingOpacityRow,
            SettingsRow(
                title: String(localized: "Dim unfocused splits"),
                description: String(localized: "Dim inactive panes in split layouts while keeping the focused pane at full brightness."),
                control: dimUnfocusedSplitsSwitch
            ),
            unfocusedSplitDimOpacityRow,
        ])

    override func viewDidLoad() {
        super.viewDidLoad()
        featuresField.delegate = self
        featuresField.placeholderString = "-calt, ss01, zero=1"
        featuresField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        featuresField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        cursorShapeView.changeHandler = { AppSettings.shared.cursorShape = $0 }
        cursorBlinkingView.changeHandler = { AppSettings.shared.cursorBlinking = $0 }
        observe(
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncFromSettings() }
        )
    }

    override func makeGroups() -> [NSView] {
        [
            SettingsGroup(
                header: String(localized: "Theme"),
                rows: [
                    SettingsCustomRow(themePicker)
                ]),
            SettingsGroup(
                header: String(localized: "App Icon"),
                rows: [
                    SettingsRow(title: String(localized: "Dock icon"), control: iconPicker, symbolName: "app")
                ]),
            SettingsGroup(
                header: String(localized: "Colors"),
                rows: [
                    SettingsRow(title: String(localized: "Dark theme"), control: darkThemePopUp),
                    SettingsRow(title: String(localized: "Light theme"), control: lightThemePopUp),
                    SettingsRow(
                        title: String(localized: "Terminal theme only"),
                        description: String(localized: "Keep the window, sidebars, and editor on Zshell’s default colors"),
                        control: terminalThemeOnlySwitch,
                        symbolName: "terminal"
                    ),
                    minimumContrastRow,
                ]),
            fontGroup,
            SettingsGroup(
                header: String(localized: "Cursor"),
                rows: [
                    SettingsCustomRow(cursorShapeView),
                    SettingsCustomRow(cursorBlinkingView),
                ]),
            backgroundGroup,
            SettingsGroup(
                header: String(localized: "Interface"),
                rows: [
                    interfaceScaleRow,
                    sidebarFontSizeRow,
                ]),
            SettingsGroup(
                header: String(localized: "Project Sidebar"),
                rows: [
                    SettingsRow(
                        title: String(localized: "Double-click empty space to create a session"), control: sidebarDoubleClickSwitch,
                        symbolName: "plus.rectangle")
                ]),
            panesGroup,
        ]
    }

    override func syncFromSettings() {
        let visibility = SettingsVisibility.current
        themePicker.select(settings.theme)
        // The previews paint the resolved palettes, which follow the theme
        // names rather than the light/dark selection.
        themePicker.refreshPreviews()
        iconPicker.select(settings.applicationIcon)
        darkThemePopUp.select(settings.themeDark)
        lightThemePopUp.select(settings.themeLight)
        terminalThemeOnlySwitch.isOn = settings.terminalThemeOnly
        minimumContrastRow.setValue(settings.terminalMinimumContrast)
        familyPopUp.select(settings.fontFamily)
        fallbackFamilyPopUp.select(settings.fontFallbackFamily)
        fontSizeRow.setValue(settings.fontSize)
        sidebarFontSizeRow.setValue(settings.sidebarFontSize)
        sidebarDoubleClickSwitch.isOn = settings.sidebarDoubleClickNewSession
        interfaceScaleRow.setValue(settings.interfaceScale)
        ligaturesSwitch.isOn = settings.fontLigatures
        if featuresField.currentEditor() == nil {
            featuresField.stringValue = settings.fontFeatures
            featuresRow.setDescription(Self.featuresDescription(isValid: true))
        }
        thickenSwitch.isOn = settings.fontThicken
        thickenStrengthRow.setValue(Double(settings.fontThickenStrength))
        fontGroup.setRowHidden(!visibility.fontThicken, at: 8)
        lineHeightRow.setValue(settings.terminalLineHeight)
        cellWidthRow.setValue(settings.terminalCellWidth)
        cursorShapeView.apply(shape: settings.cursorShape)
        cursorBlinkingView.apply(isBlinking: settings.cursorBlinking)
        terminalBackgroundOpacityRow.setValue(settings.terminalBackgroundOpacity)
        terminalBackgroundBlurSwitch.isOn = settings.terminalBackgroundBlur
        terminalPaddingColorPopUp.select(settings.terminalPaddingColor)
        backgroundGroup.setRowHidden(!visibility.terminalBackgroundBlur, at: 1)
        paneFocusRingSwitch.isOn = settings.showPaneFocusRing
        paneFocusRingOpacityRow.setValue(settings.paneFocusRingOpacity)
        panesGroup.setRowHidden(!visibility.showPaneFocusRing, at: 1)
        dimUnfocusedSplitsSwitch.isOn = settings.dimUnfocusedSplits
        unfocusedSplitDimOpacityRow.setValue(settings.unfocusedSplitDimOpacity)
        panesGroup.setRowHidden(!visibility.dimUnfocusedSplits, at: 3)
        preview.configure(
            font: TerminalFontFeatures(settings.fontFeatures, ligatures: settings.fontLigatures).applying(
                to: TerminalFont.resolve(
                    family: settings.fontFamily,
                    fallbackFamily: settings.fontFallbackFamily,
                    size: CGFloat(settings.fontSize)
                )),
            thicken: settings.fontThicken,
            thickenStrength: settings.fontThickenStrength,
            lineHeight: CGFloat(settings.terminalLineHeight),
            cellWidth: CGFloat(settings.terminalCellWidth)
        )
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        featuresField.stringValue = settings.fontFeatures
        featuresRow.setDescription(Self.featuresDescription(isValid: true))
    }

    func controlTextDidChange(_ notification: Notification) {
        let text = featuresField.stringValue
        let isValid = TerminalFontFeatures.parse(text) != nil
        featuresRow.setDescription(Self.featuresDescription(isValid: isValid))
        if isValid { settings.fontFeatures = text }
    }

    private static func featuresDescription(isValid: Bool) -> String {
        isValid
            ? String(localized: "Comma-separated tags, such as -calt, ss01, or zero=1. Supported features apply immediately.")
            : String(localized: "Use four-character tags with an optional +, -, or =number. The last valid value remains active.")
    }
}
