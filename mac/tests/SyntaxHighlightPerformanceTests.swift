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

    private static func makeLargeHTMLSample(functions: Int = 160) -> String {
        var lines: [String] = [
            "<!doctype html>",
            "<html>",
            "<head><title>Perf</title></head>",
            "<body>",
            "<script>",
        ]
        for index in 0 ..< functions {
            lines.append("function computeValue\(index)(input) {")
            lines.append("    const label = \"item-\(index)\";")
            lines.append("    return input + \(index) + label.length;")
            lines.append("}")
        }
        lines.append("</script>")
        lines.append("</body>")
        lines.append("</html>")
        return lines.joined(separator: "\n")
    }

    private static func visibleRange(in textView: STTextView) -> NSRange? {
        guard let viewportRange = textView.textLayoutManager.textViewportLayoutController.viewportRange else {
            return nil
        }
        return NSRange(viewportRange, in: textView.textContentManager)
    }

    private static func allOccurrences(of needle: String, in text: String, within range: NSRange) -> [NSRange] {
        let source = text as NSString
        var results: [NSRange] = []
        var searchRange = range
        while searchRange.length > 0 {
            let found = source.range(of: needle, range: searchRange)
            guard found.location != NSNotFound else { break }
            results.append(found)
            let nextLocation = found.location + found.length
            searchRange = NSRange(location: nextLocation, length: range.location + range.length - nextLocation)
        }
        return results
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
        private(set) var attributeOnlyEditCount = 0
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
            if !textStorage.editedMask.contains(.editedCharacters) {
                attributeOnlyEditCount += 1
            }
            editedRanges.append(textStorage.editedRange)
        }

        func reset() {
            attributeEditCount = 0
            attributeOnlyEditCount = 0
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

        // 5. Prefix deletion shifts Highlighter's `validSet` before synchronous
        // post-edit invalidation, so newly visible declarations get highlighted
        // without text-storage attribute edits.
        do {
            let longSample = makeSwiftSample(blocks: 60)
            let longSampleNS = longSample as NSString
            let longLineCount = longSample.split(separator: "\n", omittingEmptySubsequences: false).count
            try check(
                longLineCount >= 300 && longSampleNS.length >= 8000,
                "prefix deletion fixture has >= 300 lines and >= 8000 UTF-16 chars (\(longLineCount) lines, \(longSampleNS.length) chars)"
            )

            let mounted = MountedEditor(text: longSample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            guard let plugin = SyntaxHighlighting.plugin(for: "Sample.swift") else {
                try check(false, "SyntaxHighlighting returns a plugin for prefix deletion check")
                return
            }
            mounted.textView.addPlugin(plugin)

            let initialHighlighted = spin(until: { foregroundColor(at: keywordRange.location, in: mounted.textView) != nil })
            settle()
            try check(initialHighlighted, "prefix deletion fixture highlights initial viewport")

            let deleteBoundary = longSampleNS.range(of: "\n\n", range: NSRange(location: 2900, length: 400))
            try check(deleteBoundary.location != NSNotFound, "prefix deletion fixture has a block boundary near offset 3000")
            let deleteLength = deleteBoundary.location + deleteBoundary.length

            let targetBefore = longSampleNS.range(
                of: "struct",
                range: NSRange(location: deleteLength + 800, length: longSampleNS.length - (deleteLength + 800))
            )
            try check(
                targetBefore.location != NSNotFound && targetBefore.location >= 3700,
                "offscreen target struct exists near offset 4000 (at \(targetBefore.location))"
            )
            try check(
                foregroundColor(at: targetBefore.location, in: mounted.textView) == nil,
                "offscreen struct at offset \(targetBefore.location) is initially unhighlighted"
            )

            observer.reset()
            mounted.textView.replaceCharacters(in: NSRange(location: 0, length: deleteLength), with: "")
            let targetAfter = targetBefore.location - deleteLength
            let postEditText = mounted.textView.text ?? ""
            try check(
                (postEditText as NSString).substring(with: NSRange(location: targetAfter, length: 6)) == "struct",
                "target struct shifted to offset \(targetAfter) after prefix deletion"
            )

            let shiftedHighlighted = spin(until: { foregroundColor(at: targetAfter, in: mounted.textView) != nil })
            settle()
            try check(
                shiftedHighlighted,
                "shifted struct at offset \(targetAfter) is highlighted after prefix deletion"
            )
            try check(
                observer.attributeOnlyEditCount == 0,
                "prefix deletion highlight pass performs 0 attribute-only .editedAttributes mutations (got \(observer.attributeOnlyEditCount), total incl. character edit: \(observer.attributeEditCount))"
            )
        }

        // 6. Overlapping rapid edits (including edits exceeding TreeSitterClient's
        // async threshold) keep transformed invalidations aligned so every
        // visible `struct` keyword ends up highlighted.
        do {
            let longSample = makeSwiftSample(blocks: 60)
            let longSampleNS = longSample as NSString
            let mounted = MountedEditor(text: longSample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            guard let plugin = SyntaxHighlighting.plugin(for: "Sample.swift") else {
                try check(false, "SyntaxHighlighting returns a plugin for rapid edits check")
                return
            }
            mounted.textView.addPlugin(plugin)

            let initialHighlighted = spin(until: { foregroundColor(at: keywordRange.location, in: mounted.textView) != nil })
            settle()
            try check(initialHighlighted, "rapid edits fixture highlights initial viewport")

            let firstBoundary = longSampleNS.range(of: "\n\n", range: NSRange(location: 1100, length: 400))
            let firstDeleteLength = firstBoundary.location + firstBoundary.length
            observer.reset()
            // Exceed the 1024-char async threshold so `outstandingEdits` is
            // non-empty when the following edit arrives, exercising
            // `TreeSitterClient.transformRangeSet`.
            mounted.textView.replaceCharacters(in: NSRange(location: 0, length: firstDeleteLength), with: "")
            let insertedHeader = "struct RapidFirst {}\nstruct RapidSecond {}\n\n"
            mounted.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: insertedHeader)
            mounted.textView.replaceCharacters(in: NSRange(location: 0, length: 0), with: "// rapid edit\n")

            let allVisibleHighlighted = spin(until: {
                guard let visible = visibleRange(in: mounted.textView),
                    let text = mounted.textView.text
                else { return false }
                let structs = allOccurrences(of: "struct", in: text, within: visible)
                guard !structs.isEmpty else { return false }
                return structs.allSatisfy { foregroundColor(at: $0.location, in: mounted.textView) != nil }
            })
            settle()
            let finalVisibleCount: Int = {
                guard let visible = visibleRange(in: mounted.textView), let text = mounted.textView.text else { return 0 }
                return allOccurrences(of: "struct", in: text, within: visible).count
            }()
            try check(
                allVisibleHighlighted && finalVisibleCount > 0,
                "all \(finalVisibleCount) visible struct keywords remain highlighted after overlapping rapid edits"
            )
            try check(
                observer.attributeOnlyEditCount == 0,
                "overlapping rapid edits perform 0 attribute-only .editedAttributes mutations (got \(observer.attributeOnlyEditCount), total incl. character edits: \(observer.attributeEditCount))"
            )
        }

        // 7. Large embedded `<script>` injection clamps tokens to requested
        // chunks, leaves far-offscreen code unhighlighted, avoids attribute
        // edits, and reuses cached parse trees within a single revision.
        do {
            let htmlSample = makeLargeHTMLSample()
            let htmlNS = htmlSample as NSString
            let htmlLines = htmlSample.split(separator: "\n", omittingEmptySubsequences: false).count
            try check(
                htmlLines >= 500 && htmlNS.length >= 15000,
                "HTML injection fixture has >= 500 lines and >= 15000 UTF-16 chars (\(htmlLines) lines, \(htmlNS.length) chars)"
            )

            let mounted = MountedEditor(text: htmlSample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            guard let plugin = SyntaxHighlighting.plugin(for: "index.html") else {
                try check(false, "SyntaxHighlighting returns a plugin for index.html")
                return
            }
            mounted.textView.addPlugin(plugin)

            let firstJSKeyword = htmlNS.range(of: "function")
            let highlighted = spin(until: { foregroundColor(at: firstJSKeyword.location, in: mounted.textView) != nil })
            settle(seconds: 0.35)
            try check(highlighted, "embedded JavaScript keyword inside viewport receives foregroundColor")

            guard let visible = visibleRange(in: mounted.textView) else {
                try check(false, "HTML editor exposes a viewport range")
                return
            }
            let visibleJS = allOccurrences(of: "function", in: htmlSample, within: visible)
            try check(
                !visibleJS.isEmpty && visibleJS.allSatisfy { foregroundColor(at: $0.location, in: mounted.textView) != nil },
                "all \(visibleJS.count) visible embedded JS function keywords are highlighted"
            )

            let farThreshold = visible.location + visible.length + 2048
            let farKeyword = htmlNS.range(
                of: "function",
                range: NSRange(location: farThreshold, length: htmlNS.length - farThreshold)
            )
            try check(
                farKeyword.location != NSNotFound && farKeyword.location >= farThreshold,
                "far embedded JS keyword exists past viewport + 2048 (at \(farKeyword.location), threshold \(farThreshold))"
            )
            try check(
                foregroundColor(at: farKeyword.location, in: mounted.textView) == nil,
                "far embedded JS keyword at offset \(farKeyword.location) remains unhighlighted"
            )
            try check(
                observer.attributeEditCount == 0,
                "large HTML injection highlight pass performs 0 .editedAttributes mutations (got \(observer.attributeEditCount))"
            )
        }

        // 8. Injection parse cache parses the large `<script>` region once
        // across multiple viewport chunks, and invalidates on `didChangeContent`
        // even when the replacement preserves the `<script>` range.
        do {
            let htmlSample = makeLargeHTMLSample()
            let htmlNS = htmlSample as NSString
            let firstJSKeyword = htmlNS.range(of: "function")
            let mounted = MountedEditor(text: htmlSample, font: baseFont)
            defer { mounted.close() }
            let observer = StorageEditObserver(textStorage: mounted.textStorage)
            let coordinator = SyntaxHighlightCoordinator(
                textView: mounted.textView,
                theme: SyntaxHighlighting.theme,
                language: .bundled(.html),
                highlightsData: SyntaxHighlighting.highlightsData(for: .bundled(.html)),
                injectionsData: SyntaxHighlighting.injectionsData(for: .bundled(.html))
            )
            let highlighted = spin(until: { foregroundColor(at: firstJSKeyword.location, in: mounted.textView) != nil })
            settle(seconds: 0.35)
            try check(
                highlighted && coordinator.injectionParseCount == 1,
                "embedded <script> parses once across initial viewport chunks (got \(coordinator.injectionParseCount))"
            )

            // Same-length edit keeps the `<script>` NSRange unchanged so only
            // clearing `injectionTreeCache` in `didChangeContent` forces a re-parse.
            let targetStringRange = htmlNS.range(of: "item-0")
            try check(targetStringRange.location != NSNotFound, "HTML fixture contains item-0 literal")
            let updatedHTML = htmlNS.replacingCharacters(in: targetStringRange, with: "edit-0")
            // MountedEditor has no SourceTextEditor delegate to mirror edits onto
            // `textSnapshot`, and delta == 0 keeps lengths equal, so seed the
            // post-edit snapshot before invoking the same-length edit.
            mounted.textView.setTextSnapshot(updatedHTML, utf16Length: (updatedHTML as NSString).length)
            coordinator.willChangeContent(in: targetStringRange)
            mounted.textView.textContentManager.performEditingTransaction {
                if let textRange = NSTextRange(targetStringRange, in: mounted.textView.textContentManager) {
                    mounted.textView.textContentManager.replaceContents(
                        in: textRange,
                        with: [NSTextParagraph(attributedString: NSAttributedString(string: "edit-0"))]
                    )
                }
            }
            coordinator.didChangeContent(
                replacementString: "edit-0",
                snapshot: updatedHTML,
                limit: mounted.textView.textContentManager.length
            )
            let reparsed = spin(until: { coordinator.injectionParseCount >= 2 })
            settle(seconds: 0.25)
            try check(
                reparsed && coordinator.injectionParseCount == 2,
                "same-range edit clears injection parse cache and re-parses once (got \(coordinator.injectionParseCount))"
            )
            try check(
                observer.attributeOnlyEditCount == 0,
                "coordinator injection cache check performs 0 attribute-only .editedAttributes mutations (got \(observer.attributeOnlyEditCount), total incl. character edit: \(observer.attributeEditCount))"
            )
        }
    }
}
