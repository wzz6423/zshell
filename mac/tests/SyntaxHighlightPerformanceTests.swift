import AppKit
import Foundation
import Neon
import STPluginNeon
import STTextView
@testable import zshell

@main
@MainActor
struct SyntaxHighlightPerformanceTests {
    private static var checks = 0

    static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failure: Error?
        do {
            try run()
        } catch {
            failure = error
        }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        if let failure {
            fputs("FAIL: \(failure)\n", stderr)
            exit(1)
        }
        print("PASS: \(checks) syntax highlight performance checks")
    }

    private static func check(_ passed: Bool, _ name: String) throws {
        checks += 1
        print("\(passed ? "PASS" : "FAIL") \(name)")
        if !passed {
            throw NSError(domain: "SyntaxHighlightPerformanceTests", code: 1, userInfo: [NSLocalizedDescriptionKey: name])
        }
    }

    private static func spin(until condition: () -> Bool, timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return condition()
    }

    private static func settle(seconds: TimeInterval = 0.25) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    private static func makeSwiftSample(blocks: Int = 55) -> String {
        var lines: [String] = ["import Foundation", ""]
        for index in 0 ..< blocks {
            lines.append("/// Sample declaration \(index)")
            lines.append("struct Sample\(index) {")
            lines.append("    let name: String = \"value-\(index)\"")
            lines.append("    func compute(_ count: Int) -> Int { return count + \(index) }")
            lines.append("}")
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    @MainActor
    private final class MountedEditor {
        let window: NSWindow
        let scrollView: NSScrollView
        let textView: FocusReportingTextView
        let textStorage: NSTextStorage

        init(text: String, font: NSFont) {
            scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
            textView = FocusReportingTextView()
            textView.font = font
            textView.setTextSnapshot(text)
            textView.text = text
            scrollView.documentView = textView

            window = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 800, height: 600),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = scrollView
            scrollView.layoutSubtreeIfNeeded()
            textView.textLayoutManager.ensureLayout(for: textView.textLayoutManager.documentRange)
            textView.needsLayout = true
            scrollView.layoutSubtreeIfNeeded()

            guard let contentStorage = textView.textContentManager as? NSTextContentStorage,
                let storage = contentStorage.textStorage
            else {
                fatalError("STTextView must be backed by NSTextContentStorage")
            }
            textStorage = storage
        }

        func close() {
            window.contentView = nil
            window.close()
        }
    }

    @MainActor
    private final class StorageEditObserver: NSObject {
        private(set) var attributeEditCount = 0
        private(set) var editedRanges: [NSRange] = []

        init(textStorage: NSTextStorage) {
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleDidProcessEditing(_:)),
                name: NSTextStorage.didProcessEditingNotification,
                object: textStorage
            )
        }

        @objc private func handleDidProcessEditing(_ notification: Notification) {
            guard let textStorage = notification.object as? NSTextStorage,
                textStorage.editedMask.contains(.editedAttributes)
            else { return }
            attributeEditCount += 1
            editedRanges.append(textStorage.editedRange)
        }

        func reset() {
            attributeEditCount = 0
            editedRanges.removeAll()
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }
    }

    private static func foregroundColorCount(in textView: STTextView) -> Int {
        let layoutManager = textView.textLayoutManager
        var count = 0
        layoutManager.enumerateRenderingAttributes(from: layoutManager.documentRange.location, reverse: false) { _, attributes, _ in
            if attributes[.foregroundColor] != nil {
                count += 1
            }
            return true
        }
        return count
    }

    private static func foregroundColor(at offset: Int, in textView: STTextView) -> NSColor? {
        let layoutManager = textView.textLayoutManager
        guard let target = NSTextRange(NSRange(location: offset, length: 1), in: textView.textContentManager) else {
            return nil
        }
        var found: NSColor?
        layoutManager.enumerateRenderingAttributes(from: target.location, reverse: false) { _, attributes, range in
            if range.intersects(target), let color = attributes[.foregroundColor] as? NSColor {
                found = color
                return false
            }
            return range.location.compare(target.endLocation) == .orderedAscending
        }
        return found
    }

    private static func run() throws {
        let sample = makeSwiftSample()
        let lineCount = sample.split(separator: "\n", omittingEmptySubsequences: false).count
        try check(lineCount >= 250, "Swift fixture has at least 250 lines (\(lineCount))")

        let baseFont = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        let distinctFont = NSFont.monospacedSystemFont(ofSize: 15, weight: .bold)
        let plainOverrideFont = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let keywordRange = (sample as NSString).range(of: "struct")
        try check(keywordRange.location != NSNotFound && keywordRange.length > 0, "fixture contains a struct keyword token")

        // 1. Default theme via SyntaxHighlighting.plugin(for: "Sample.swift"):
        // zero `.editedAttributes` mutations while foreground rendering colors appear.
        do {
            let mounted = MountedEditor(text: sample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            guard let plugin = SyntaxHighlighting.plugin(for: "Sample.swift") else {
                try check(false, "SyntaxHighlighting returns a plugin for Sample.swift")
                return
            }
            mounted.textView.addPlugin(plugin)

            let highlighted = spin(until: { foregroundColorCount(in: mounted.textView) > 0 })
            settle()
            try check(highlighted, "default theme plugin applies foregroundColor rendering attributes")
            try check(
                foregroundColor(at: keywordRange.location, in: mounted.textView) != nil,
                "keyword token receives a foregroundColor rendering attribute"
            )
            try check(
                observer.attributeEditCount == 0,
                "default theme plugin init and highlight pass perform 0 .editedAttributes mutations (got \(observer.attributeEditCount))"
            )
        }

        // 2. Coordinator init & SyntaxHighlightTextInterface clearStyle/applyStyle
        // with no per-token font overrides.
        do {
            let mounted = MountedEditor(text: sample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)

            let coordinator = SyntaxHighlightCoordinator(
                textView: mounted.textView,
                theme: SyntaxHighlighting.theme,
                language: .bundled(.swift),
                highlightsData: SyntaxHighlighting.highlightsData(for: .bundled(.swift)),
                injectionsData: nil
            )
            settle(seconds: 0.1)
            withExtendedLifetime(coordinator) {}
            try check(
                observer.attributeEditCount == 0,
                "coordinator init with empty font table performs 0 .editedAttributes mutations (got \(observer.attributeEditCount))"
            )

            observer.reset()
            let textInterface = SyntaxHighlightTextInterface(
                textView: mounted.textView,
                hasCustomTokenFonts: false
            ) { _ in
                [.foregroundColor: NSColor.systemBlue, .font: baseFont]
            }
            let clearRange = NSRange(location: 0, length: min(1024, mounted.textView.textContentManager.length))
            textInterface.clearStyle(in: clearRange)
            try check(
                observer.attributeEditCount == 0,
                "clearStyle without custom token fonts performs 0 .editedAttributes mutations (got \(observer.attributeEditCount))"
            )
            textInterface.applyStyle(to: Neon.Token(name: "keyword", range: keywordRange))
            try check(
                observer.attributeEditCount == 0,
                "applyStyle skips .font equal to textView.font (got \(observer.attributeEditCount))"
            )
            try check(
                foregroundColor(at: keywordRange.location, in: mounted.textView) == NSColor.systemBlue,
                "applyStyle applies .foregroundColor rendering attribute on textLayoutManager"
            )
        }

        // 3. Coordinator init guards `plain` font assignment on inequality.
        // Because `theme.fonts.fonts` is non-empty here, Neon's `clearStyle`
        // may still edit 1024-char viewport chunks; check specifically for the
        // full-document restyle triggered by assigning `textView.font`.
        do {
            let mounted = MountedEditor(text: sample, font: baseFont)
            defer { mounted.close() }
            let fullDocRange = NSRange(location: 0, length: mounted.textView.textContentManager.length)
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            let samePlainTheme = STPluginNeonAppKit.Theme(
                colors: STPluginNeonAppKit.Theme.default.colors,
                fonts: STPluginNeonAppKit.Theme.Fonts(fonts: ["plain": baseFont])
            )
            let coordinator = SyntaxHighlightCoordinator(
                textView: mounted.textView,
                theme: samePlainTheme,
                language: .bundled(.swift),
                highlightsData: SyntaxHighlighting.highlightsData(for: .bundled(.swift)),
                injectionsData: nil
            )
            settle(seconds: 0.1)
            withExtendedLifetime(coordinator) {}
            try check(
                !observer.editedRanges.contains(fullDocRange) && mounted.textView.font == baseFont,
                "coordinator init skips full-document restyle when plain font matches textView.font"
            )

            observer.reset()
            let distinctPlainTheme = STPluginNeonAppKit.Theme(
                colors: STPluginNeonAppKit.Theme.default.colors,
                fonts: STPluginNeonAppKit.Theme.Fonts(fonts: ["plain": plainOverrideFont])
            )
            let coordinator2 = SyntaxHighlightCoordinator(
                textView: mounted.textView,
                theme: distinctPlainTheme,
                language: .bundled(.swift),
                highlightsData: SyntaxHighlighting.highlightsData(for: .bundled(.swift)),
                injectionsData: nil
            )
            settle(seconds: 0.1)
            withExtendedLifetime(coordinator2) {}
            try check(
                mounted.textView.font == plainOverrideFont && observer.editedRanges.contains(fullDocRange),
                "coordinator init updates textView.font when plain font differs from textView.font"
            )
        }

        // 4. Custom per-token font override: applied end-to-end by plugin,
        // batched in a single storage transaction per token, and cleared by clearStyle.
        do {
            let mounted = MountedEditor(text: sample, font: baseFont)
            defer { mounted.close() }
            // TreeSitterSwift captures `struct` as `@keyword.type`, and
            // `Theme.Fonts.font(forToken:)` performs an exact key lookup.
            let customTheme = STPluginNeonAppKit.Theme(
                colors: STPluginNeonAppKit.Theme.default.colors,
                fonts: STPluginNeonAppKit.Theme.Fonts(fonts: ["keyword.type": distinctFont])
            )
            let plugin = SyntaxHighlightPlugin(
                theme: customTheme,
                language: .bundled(.swift),
                highlightsData: SyntaxHighlighting.highlightsData(for: .bundled(.swift)),
                injectionsData: nil
            )
            mounted.textView.addPlugin(plugin)

            let applied = spin(until: {
                mounted.textStorage.attribute(.font, at: keywordRange.location, effectiveRange: nil) as? NSFont == distinctFont
            })
            try check(applied, "custom token font theme applies distinct per-token font to keyword token")

            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            let customInterface = SyntaxHighlightTextInterface(
                textView: mounted.textView,
                hasCustomTokenFonts: true
            ) { token in
                if token.name == "batched" {
                    return [
                        .foregroundColor: NSColor.systemGreen,
                        .font: distinctFont,
                        .underlineStyle: NSUnderlineStyle.single.rawValue,
                    ]
                }
                return [.foregroundColor: NSColor.systemRed, .font: baseFont]
            }

            customInterface.clearStyle(in: keywordRange)
            let clearedFont = mounted.textStorage.attribute(.font, at: keywordRange.location, effectiveRange: nil) as? NSFont
            try check(
                clearedFont == baseFont && foregroundColor(at: keywordRange.location, in: mounted.textView) == nil,
                "clearStyle with custom token fonts restores base font and removes foregroundColor"
            )

            observer.reset()
            customInterface.applyStyle(to: Neon.Token(name: "same-font", range: keywordRange))
            try check(
                observer.attributeEditCount == 0 && foregroundColor(at: keywordRange.location, in: mounted.textView) == NSColor.systemRed,
                "applyStyle with custom fonts still skips .font matching textView.font"
            )

            observer.reset()
            customInterface.applyStyle(to: Neon.Token(name: "batched", range: keywordRange))
            let batchedFont = mounted.textStorage.attribute(.font, at: keywordRange.location, effectiveRange: nil) as? NSFont
            let underline = mounted.textStorage.attribute(.underlineStyle, at: keywordRange.location, effectiveRange: nil) as? Int
            try check(
                observer.attributeEditCount == 1
                    && batchedFont == distinctFont
                    && underline == NSUnderlineStyle.single.rawValue
                    && foregroundColor(at: keywordRange.location, in: mounted.textView) == NSColor.systemGreen,
                "applyStyle batches multiple non-color storage attributes into 1 edit (got \(observer.attributeEditCount))"
            )

            customInterface.clearStyle(in: keywordRange)
            let restoredFont = mounted.textStorage.attribute(.font, at: keywordRange.location, effectiveRange: nil) as? NSFont
            try check(
                restoredFont == baseFont && foregroundColor(at: keywordRange.location, in: mounted.textView) == nil,
                "clearStyle restores base font after batched custom font apply"
            )
        }
    }
}
