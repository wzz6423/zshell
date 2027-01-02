//
//  BrowserViewport.swift
//  zshell
//

import CoreGraphics
import Foundation

/// Responsive viewport preset for simulating device dimensions inside a browser pane.
enum BrowserViewportPreset: Equatable, Hashable, Sendable {
    case responsive
    case mobile
    case tablet
    case laptop
    case desktop
    case custom(width: Int, height: Int)

    static let minWidth = 240
    static let maxWidth = 3_840
    static let minHeight = 240
    static let maxHeight = 2_160

    static let standardPresets: [BrowserViewportPreset] = [
        .responsive,
        .mobile,
        .tablet,
        .laptop,
        .desktop,
    ]

    static func isValidCustomSize(width: Int, height: Int) -> Bool {
        (minWidth ... maxWidth).contains(width) && (minHeight ... maxHeight).contains(height)
    }

    static func validatedCustom(width: Int, height: Int) -> BrowserViewportPreset? {
        guard isValidCustomSize(width: width, height: height) else { return nil }
        return .custom(width: width, height: height)
    }

    static func clampedCustom(width: Int, height: Int) -> BrowserViewportPreset {
        let clampedWidth = min(maxWidth, max(minWidth, width))
        let clampedHeight = min(maxHeight, max(minHeight, height))
        return .custom(width: clampedWidth, height: clampedHeight)
    }

    /// Strictly parses base-10 integer strings from UI text fields, rejecting decimals,
    /// signs, non-ASCII digits, or out-of-range dimensions.
    static func parseCustom(widthText: String, heightText: String) -> BrowserViewportPreset? {
        guard let width = parseDimension(widthText), let height = parseDimension(heightText) else {
            return nil
        }
        return validatedCustom(width: width, height: height)
    }

    /// Parses named CLI presets (`responsive`, `mobile`, `tablet`, `laptop`, `desktop`).
    static func parse(presetName: String) -> BrowserViewportPreset? {
        switch presetName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "responsive": .responsive
        case "mobile": .mobile
        case "tablet": .tablet
        case "laptop": .laptop
        case "desktop": .desktop
        default: nil
        }
    }

    /// Canonical identifier used in CLI JSON and persistence strings.
    var name: String {
        switch self {
        case .responsive: "responsive"
        case .mobile: "mobile"
        case .tablet: "tablet"
        case .laptop: "laptop"
        case .desktop: "desktop"
        case .custom: "custom"
        }
    }

    var title: String {
        switch self {
        case .responsive: String(localized: "Responsive")
        case .mobile: String(localized: "Mobile")
        case .tablet: String(localized: "Tablet")
        case .laptop: String(localized: "Laptop")
        case .desktop: String(localized: "Desktop")
        case .custom: String(localized: "Custom")
        }
    }

    var symbolName: String {
        switch self {
        case .responsive: "aspectratio"
        case .mobile: "iphone"
        case .tablet: "ipad"
        case .laptop: "laptopcomputer"
        case .desktop: "desktopcomputer"
        case .custom: "ruler"
        }
    }

    var baseDimensions: (width: Int, height: Int)? {
        switch self {
        case .responsive: nil
        case .mobile: (390, 844)
        case .tablet: (768, 1_024)
        case .laptop: (1_280, 800)
        case .desktop: (1_440, 900)
        case .custom(let width, let height): (width, height)
        }
    }

    var isFixed: Bool { baseDimensions != nil }

    var serialized: String {
        switch self {
        case .responsive, .mobile, .tablet, .laptop, .desktop:
            name
        case .custom(let width, let height):
            "custom:\(width)x\(height)"
        }
    }

    static func deserialize(_ raw: String) -> BrowserViewportPreset? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let named = parse(presetName: trimmed) {
            return named
        }
        guard trimmed.hasPrefix("custom:") else { return nil }
        let payload = trimmed.dropFirst("custom:".count)
        let parts = payload.split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2,
            let width = parseDimension(String(parts[0])),
            let height = parseDimension(String(parts[1]))
        else { return nil }
        return validatedCustom(width: width, height: height)
    }

    private static func parseDimension(_ raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (48 ... 57).contains($0) }) else {
            return nil
        }
        return Int(trimmed)
    }
}

/// Active viewport configuration for a single browser pane.
struct BrowserViewportState: Equatable, Sendable {
    static let responsive = BrowserViewportState(preset: .responsive, isLandscape: false)

    let preset: BrowserViewportPreset
    let isLandscape: Bool

    init(preset: BrowserViewportPreset = .responsive, isLandscape: Bool = false) {
        if case .custom(let width, let height) = preset {
            // Defensively clamp direct constructions so WKWebView always receives valid bounds.
            self.preset = BrowserViewportPreset.clampedCustom(width: width, height: height)
        } else {
            self.preset = preset
        }
        // Orientation only applies to fixed viewports.
        self.isLandscape = self.preset.isFixed ? isLandscape : false
    }

    var isFixed: Bool { preset.isFixed }

    var effectiveDimensions: (width: Int, height: Int)? {
        guard let base = preset.baseDimensions else { return nil }
        return isLandscape ? (base.height, base.width) : base
    }

    var effectiveSize: CGSize? {
        guard let dimensions = effectiveDimensions else { return nil }
        return CGSize(width: dimensions.width, height: dimensions.height)
    }

    var dimensionLabel: String? {
        guard let dimensions = effectiveDimensions else { return nil }
        return "\(dimensions.width)×\(dimensions.height)"
    }

    func rotated() -> BrowserViewportState {
        guard isFixed else { return self }
        return BrowserViewportState(preset: preset, isLandscape: !isLandscape)
    }

    var serialized: String {
        guard isFixed, isLandscape else { return preset.serialized }
        return "\(preset.serialized):landscape"
    }

    static func deserialize(_ raw: String) -> BrowserViewportState? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        let isLandscape: Bool
        let presetPart: String
        if trimmed.hasSuffix(":landscape") {
            isLandscape = true
            presetPart = String(trimmed.dropLast(":landscape".count))
        } else {
            isLandscape = false
            presetPart = trimmed
        }
        guard let preset = BrowserViewportPreset.deserialize(presetPart) else { return nil }
        if isLandscape && !preset.isFixed { return nil }
        return BrowserViewportState(preset: preset, isLandscape: isLandscape)
    }

    func jsonValue() -> ZshellJSONValue {
        let dimensions = effectiveDimensions
        return .object([
            "preset": .string(preset.name),
            "mode": .string(isFixed ? "fixed" : "responsive"),
            "is_landscape": .bool(isLandscape),
            "width": dimensions.map { .number(Double($0.width)) } ?? .null,
            "height": dimensions.map { .number(Double($0.height)) } ?? .null,
            "label": .string(dimensionLabel ?? "responsive"),
            "serialized": .string(serialized),
        ])
    }
}
