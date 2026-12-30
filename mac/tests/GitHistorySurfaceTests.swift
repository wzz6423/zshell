import AppKit
import Foundation
import ObjectiveC.runtime
@testable import zshell

extension NSWorkspace {
    @objc fileprivate func historyProbeReduceMotion() -> Bool {
        ProcessInfo.processInfo.arguments.contains("--reduce-motion")
    }
}

private struct ExpectedHistoryFile: Decodable {
    let status: String
    let path: String
    let original: String?
}

private struct ExpectedHistoryCommit: Decodable {
    let hash: String
    let shortHash: String
    let subject: String
    let author: String
    let parent: String?
    let files: [ExpectedHistoryFile]
}

private final class FlippedProbeDocument: NSView {
    override var isFlipped: Bool { true }
}

private final class ScrollMotionResetProbe: NSView, ScrollEdgeMotion.Container {
    override var isFlipped: Bool { true }
    var applyCount = 0
    var resetCount = 0

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        applyCount += 1
    }

    func didResetScrollMotion() {
        resetCount += 1
    }
}

@main @MainActor
struct GitHistorySurfaceTests {
    private static var checks = 0

    private static func check(_ condition: Bool, _ label: String) {
        checks += 1
        if !condition { print("FAIL \(label)"); fflush(stdout) }
        precondition(condition, label)
    }

    private static func wait(_ label: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while !condition(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(condition(), label)
    }

    private static func verify(
        _ commits: [GitStatusModel.RecentCommit], _ expected: [ExpectedHistoryCommit]
    ) {
        check(commits.count == expected.count, "Commit count")
        for (actual, expected) in zip(commits, expected) {
            check(actual.hash == expected.hash, "Hash")
            check(actual.shortHash == expected.shortHash, "Short hash")
            check(actual.subject == expected.subject, "Control-character subject")
            check(actual.author == expected.author, "Control-character author")
            check(actual.parentHash == expected.parent, "Parent")
            check(actual.files.count == expected.files.count, "File count")
            for file in expected.files {
                let actualFile = actual.files.first { $0.path == file.path }
                check(
                    actualFile?.path == file.path && actualFile?.originalPath == file.original
                        && actualFile.map { String($0.status) } == file.status,
                    "Literal path and status"
                )
            }
        }
    }

    static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.historyProbeReduceMotion))!
        )
        let expected = try JSONDecoder().decode(
            [ExpectedHistoryCommit].self,
            from: Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
        )
        let model = GitStatusModel()
        model.sync(root: CommandLine.arguments[1])
        wait("Initial status") {
            model.hasResolvedStatus && !model.isRefreshing && model.isRepo
        }
        verify(model.recentCommits, Array(expected.prefix(30)))
        check(model.hasMoreRecentCommits, "Pagination available")
        check(model.detailError == nil && model.statusError == nil, "Initial status has no errors")
        check(model.loadMoreCommits(), "Next page requested")
        wait("Next page") {
            !model.isRefreshing && !model.isLoadingMoreCommits
                && model.recentCommits.count == expected.count
        }
        verify(model.recentCommits, expected)
        check(!model.hasMoreRecentCommits && !model.loadMoreCommits(), "Pagination complete")
        model.refresh()
        wait("Refresh keeps expanded history") { !model.isRefreshing }
        verify(model.recentCommits, expected)

        let graph = RecentCommitsNSView()
        graph.configure(
            commits: model.recentCommits,
            expandedCommitIDs: Set(model.recentCommits.map(\.id)), fontScale: 1,
            hasMoreCommits: model.hasMoreRecentCommits, isLoadingMore: false
        )
        check(
            graph.subviews.count == expected.count
                + expected.reduce(0) { $0 + max(1, $1.files.count) },
            "Expanded native graph has every commit and file row"
        )
        check(graph.requiredHeight > 0, "Native graph measured height")
        let rename = model.recentCommits.first { $0.subject == "rename\u{1e}\u{1f}" }!
        graph.configure(
            commits: [rename], expandedCommitIDs: [rename.id], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false
        )
        var opened: (String, String, String?)?
        graph.onOpenDiff = { commit, file in opened = (commit.hash, file.path, file.originalPath) }
        check(graph.subviews.count == 2, "Renamed file is a native graph row")
        check(graph.subviews.last!.accessibilityPerformPress(), "Native file action")
        check(
            opened?.0 == rename.hash && opened?.1 == "R100\u{1f}renamed\n.txt"
                && opened?.2 == "before\u{1e}after.txt",
            "Diff action receives full rename paths"
        )
        let bounded = GitStatusModel.RecentCommit(
            hash: "bounded", shortHash: "bounded", subject: "large commit", author: "Fixture",
            date: Date(), parentHash: nil, references: [],
            files: (0 ..< 200).map { .init(status: "A", path: "file-\($0)", originalPath: nil) },
            omittedFileCount: 321
        )
        graph.configure(
            commits: [bounded], expandedCommitIDs: [bounded.id], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false
        )
        check(graph.subviews.count == 202, "Large commit builds 200 file rows and one summary")
        let summary = graph.subviews.last!
        check(summary.accessibilityRole() == .staticText, "Omitted file summary is static text")
        check(!summary.accessibilityPerformPress(), "Omitted file summary cannot open a diff")
        check(summary.accessibilityLabel()?.contains("321") == true, "Summary exposes the omitted count")
        verifyScrollMotion(graph, commits: model.recentCommits)
        try verifySidebarMotion(root: CommandLine.arguments[1])
        check(model.detailError == nil && model.statusError == nil, "Refreshed status has no errors")

        let root = CommandLine.arguments[1]
        let directory = URL(fileURLWithPath: root, isDirectory: true).resolvingSymlinksInPath()
        let trackedPath = "\u{0301}tracked.txt"
        let originalPath = "\u{0301}original.txt"
        let renamedPath = "\u{0301}renamed.txt"
        let untrackedPath = "\u{0301}untracked.txt"
        let ignoredPath = "\u{0301}ignored.txt"
        func git(_ arguments: [String]) {
            let result = GitStatusModel.runGit(arguments, in: root)
            check(result.status == 0, "Fixture Git command: \(arguments): \(result.stderr)")
        }
        for path in [trackedPath, originalPath] {
            try Data("base\n".utf8).write(to: directory.appendingPathComponent(path))
        }
        try Data((ignoredPath + "\n").utf8).write(to: directory.appendingPathComponent(".gitignore"))
        git(["add", "."])
        git(["commit", "-qm", "status fixture"])
        git(["switch", "-c", "\u{0301}branch"])
        git(["mv", "--", originalPath, renamedPath])
        for path in [trackedPath, untrackedPath, ignoredPath] {
            try Data("changed\n".utf8).write(to: directory.appendingPathComponent(path))
        }
        model.refresh()
        wait("Combining status refresh") { !model.isRefreshing }
        check(model.branch == "\u{0301}branch", "Combining branch name")
        check(Set(model.changedEntries.map(\.path)) == [trackedPath, untrackedPath], "Combining changed paths")
        check(
            model.stagedEntries.count == 1 && model.stagedEntries[0].path == renamedPath
                && model.stagedEntries[0].origPath == originalPath,
            "Combining rename paths"
        )
        check(model.changedEntries.allSatisfy { $0.worktreeReviewFingerprint != nil }, "Combining review fingerprints")
        check(
            model.fileDecoration(for: directory.appendingPathComponent(ignoredPath).path, isDirectory: false) == .ignored,
            "Combining ignored path"
        )
        let untracked = model.changedEntries.first { $0.path == untrackedPath }!
        model.stage(untracked)
        wait("Stage combining path") { !model.isBusy && !model.isRefreshing }
        check(model.operation?.isSuccess == true, "Combining stage operation")
        let staged = model.stagedEntries.first { $0.path == untrackedPath }
        check(staged != nil, "Combining staged path")
        check(
            GitStatusModel.runGit(["ls-files", "--error-unmatch", "--", untrackedPath], in: root).status == 0,
            "Combining staged path exists in the index"
        )
        model.unstage(staged!)
        wait("Unstage combining path") { !model.isBusy && !model.isRefreshing }
        check(model.operation?.isSuccess == true, "Combining unstage operation")
        check(model.changedEntries.contains { $0.path == untrackedPath && $0.isUntracked }, "Combining path returns untracked")
        check(
            GitStatusModel.runGit(["ls-files", "--error-unmatch", "--", untrackedPath], in: root).status == 1,
            "Combining unstaged path leaves the index"
        )
        check(try Data(contentsOf: directory.appendingPathComponent(untrackedPath)) == Data("changed\n".utf8), "Stage preserves content")
        print(
            "Git history/status surfaces: \(checks) passed, 0 failed; pagination, native graph, combining paths, stage and unstage")
    }

    private static func verifyScrollMotion(_ graph: RecentCommitsNSView, commits: [GitStatusModel.RecentCommit]) {
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 320, height: 240),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let scroll = SidebarListScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        scroll.drawsBackground = false
        scroll.documentView = graph
        scroll.applyMotion = { graph.applyScrollMotion($0) }
        window.contentView = scroll
        defer { window.contentView = nil; window.close() }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        check(
            !SidebarListScrollView.isCompatibleWithResponsiveScrolling
                && !RecentCommitsNSView.isCompatibleWithResponsiveScrolling,
            "Sidebar scroll view and commit graph disable responsive scrolling")
        for scale: CGFloat in [0.8, 1, 1.5] {
            for expanded in [false, true] {
                graph.configure(
                    commits: commits, expandedCommitIDs: expanded ? Set(commits.map(\.id)) : [], fontScale: scale,
                    hasMoreCommits: false, isLoadingMore: false)
                graph.frame = NSRect(x: 0, y: 0, width: 320, height: graph.requiredHeight)
                graph.layoutSubtreeIfNeeded()
                let target = graph.subviews[expanded ? 5 : 4]
                let offset = target.frame.minY + target.frame.height / 4
                scroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
                scroll.reflectScrolledClipView(scroll.contentView)
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                let visible = graph.convert(scroll.contentView.bounds, from: scroll.contentView)
                let rows = graph.subviews.filter { $0.frame.intersects(visible) }
                check(!rows.isEmpty, "History has visible rows during scroll")
                check(
                    CATransform3DIsIdentity(graph.layer?.transform ?? CATransform3DIdentity)
                        && (graph.layer?.opacity ?? 1) == 1,
                    "History document stays fixed while individual graph rows scale")
                for row in rows {
                    check(
                        row.hitTest(NSPoint(x: row.frame.minX + 80, y: row.frame.midY)) === row, "Animated content retains row hit testing")
                }
                for pair in zip(rows, rows.dropFirst()) {
                    check(abs(pair.0.frame.maxY - pair.1.frame.minY) < 0.01, "Adjacent graph rails share an endpoint")
                }
                check(
                    ((target.layer?.transform.m11 ?? 1) < 1) == !reduceMotion,
                    "History content shrinks at the top unless motion is reduced")
                check(
                    ((target.layer?.opacity ?? 1) < 1) == !reduceMotion,
                    "History content fades without fading graph rails")
                let bottom = rows.last!
                check(((bottom.layer?.transform.m11 ?? 1) > 1) == !reduceMotion, "History content grows at the lower edge")
                let pixelScale = 4
                let bitmap = NSBitmapImageRep(
                    bitmapDataPlanes: nil, pixelsWide: 320 * pixelScale, pixelsHigh: 240 * pixelScale, bitsPerSample: 8,
                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                    bytesPerRow: 0, bitsPerPixel: 0)!
                let context = NSGraphicsContext(bitmapImageRep: bitmap)!
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = context
                context.cgContext.clear(NSRect(x: 0, y: 0, width: 320 * pixelScale, height: 240 * pixelScale))
                context.cgContext.translateBy(x: 0, y: CGFloat(240 * pixelScale))
                context.cgContext.scaleBy(x: CGFloat(pixelScale), y: -CGFloat(pixelScale))
                let translation = NSAffineTransform()
                translation.translateX(by: 0, yBy: -visible.minY)
                translation.concat()
                graph.draw(visible)
                context.flushGraphics()
                NSGraphicsContext.restoreGraphicsState()
                let railX = 14 * SidebarLayoutMetrics(fontScale: scale).growthScale
                let railLimit = Int(ceil(railX + 20)) * pixelScale
                var previousPixels = Set<Int>()
                var continuous = true
                for pixelY in 1 ..< 239 * pixelScale {
                    let pixels = Set((0 ..< railLimit).filter { bitmap.colorAt(x: $0, y: pixelY)!.alphaComponent > 0.3 })
                    if pixels.isEmpty || (!previousPixels.isEmpty && pixels.isDisjoint(with: previousPixels)) { continuous = false }
                    previousPixels = pixels
                }
                check(
                    continuous, "Rendered graph rail follows scaled rows without gaps across the viewport")
                func railCenter(at y: CGFloat) -> CGFloat {
                    let pixelY = Int(y * CGFloat(pixelScale))
                    let samples = (0 ..< railLimit).filter { bitmap.colorAt(x: $0, y: pixelY)!.alphaComponent > 0.3 }
                    check(!samples.isEmpty, "Clipped graph rail remains visible")
                    return CGFloat(samples.first! + samples.last! + 1) / CGFloat(2 * pixelScale)
                }
                check(
                    railCenter(at: 0.5) + 0.5 >= railCenter(at: target.frame.midY - visible.minY),
                    "Graph rail continues toward the clipped row without bending back at the top")
                if !expanded {
                    for node in [rows[1], rows.last { $0.frame.maxY <= visible.maxY }!] {
                        let nodeScale = node.layer?.transform.m11 ?? 1
                        let pixelY = Int((node.frame.midY - visible.minY) * CGFloat(pixelScale))
                        let samples = (0 ..< railLimit).filter { bitmap.colorAt(x: $0, y: pixelY)!.alphaComponent > 0.9 }
                        check(!samples.isEmpty, "Rendered commit node remains visible")
                        let centerX = CGFloat(samples.first! + samples.last! + 1) / CGFloat(2 * pixelScale)
                        let expectedX = node.frame.midX + (railX - node.bounds.midX) * nodeScale
                        check(abs(centerX - expectedX) < 0.4, "Rendered node follows the row's horizontal scale")
                        let radius = CGFloat(samples.count) / CGFloat(2 * pixelScale)
                        check(abs(radius - 4 * nodeScale) < 0.3, "Rendered node radius scales with the row")
                    }
                }
                scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, target.frame.midY - visible.height / 2)))
                scroll.reflectScrolledClipView(scroll.contentView)
                RunLoop.main.run(until: Date().addingTimeInterval(0.03))
                check(
                    CATransform3DIsIdentity(target.layer?.transform ?? CATransform3DIdentity)
                        && (target.layer?.opacity ?? 1) == 1,
                    "Returning to the viewport center restores row content")
            }
        }
        // Fast jumps must update row transforms, opacity, and rail geometry
        // synchronously in reflectScrolledClipView without draining RunLoop.
        window.setContentSize(NSSize(width: 320, height: 480))
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 480)
        scroll.layoutSubtreeIfNeeded()
        graph.configure(
            commits: commits, expandedCommitIDs: [], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false)
        graph.frame = NSRect(x: 0, y: 0, width: 320, height: graph.requiredHeight)
        graph.layoutSubtreeIfNeeded()
        check(graph.requiredHeight > 480 && graph.subviews.count > 25, "Fast-scroll fixture overflows 480pt viewport")
        let railX = 14 * SidebarLayoutMetrics(fontScale: 1).growthScale
        func renderRailCenters(visible: NSRect, rows indices: ClosedRange<Int>) -> [CGFloat] {
            let pixelScale = 4
            let width = Int(visible.width)
            let height = Int(visible.height)
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: width * pixelScale, pixelsHigh: height * pixelScale,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            context.cgContext.clear(NSRect(x: 0, y: 0, width: width * pixelScale, height: height * pixelScale))
            context.cgContext.translateBy(x: 0, y: CGFloat(height * pixelScale))
            context.cgContext.scaleBy(x: CGFloat(pixelScale), y: -CGFloat(pixelScale))
            let translation = NSAffineTransform()
            translation.translateX(by: 0, yBy: -visible.minY)
            translation.concat()
            graph.draw(visible)
            context.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            let railLimit = Int(ceil(railX + 20)) * pixelScale
            return indices.map { index in
                let pixelY = Int((graph.subviews[index].frame.midY - visible.minY) * CGFloat(pixelScale))
                let samples = (0 ..< railLimit).filter { bitmap.colorAt(x: $0, y: pixelY)!.alphaComponent > 0.3 }
                check(!samples.isEmpty, "Fast-scroll rail pixel remains visible for row \(index)")
                return CGFloat(samples.first! + samples.last! + 1) / CGFloat(2 * pixelScale)
            }
        }
        let offset1 = graph.subviews[10].frame.minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset1))
        scroll.reflectScrolledClipView(scroll.contentView)
        let row10 = graph.subviews[10]
        check(
            ((row10.layer?.transform.m11 ?? 1) < 1) == !reduceMotion
                && ((row10.layer?.opacity ?? 1) < 1) == !reduceMotion,
            "Top-edge row scales and fades synchronously on scroll")
        check(
            ((graph.subviews[27].layer?.transform.m11 ?? 1) > 1) == !reduceMotion,
            "Bottom-edge row grows synchronously on scroll")
        // Jump UP by 5 rows without draining RunLoop: previously scaled rows 9...12 enter the middle.
        let offset2 = graph.subviews[5].frame.minY
        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset2))
        scroll.reflectScrolledClipView(scroll.contentView)
        let visibleUp = graph.convert(scroll.contentView.bounds, from: scroll.contentView)
        let middleUp = graph.subviews.filter {
            $0.frame.minY >= visibleUp.minY + 64 && $0.frame.maxY <= visibleUp.maxY - 68
        }
        check(
            (9 ... 12).allSatisfy { index in middleUp.contains { $0 === graph.subviews[index] } },
            "Fast jump up moves previously scaled top rows into the unscaled middle band")
        check(
            middleUp.allSatisfy {
                CATransform3DIsIdentity($0.layer?.transform ?? CATransform3DIdentity)
                    && ($0.layer?.opacity ?? 1) == 1
            },
            "Fast jump up immediately resets middle rows to full scale and opacity")
        check(
            ((graph.subviews[5].layer?.transform.m11 ?? 1) < 1) == !reduceMotion
                && ((graph.subviews[5].layer?.opacity ?? 1) < 1) == !reduceMotion,
            "Fast jump up immediately scales and fades the new top-edge row")
        check(
            renderRailCenters(visible: visibleUp, rows: 9 ... 12).allSatisfy { abs($0 - railX) < 0.4 },
            "Fast jump up immediately straightens rails across previously scaled rows")
        // Mirror jump DOWN by 5 rows without draining RunLoop: previously scaled bottom rows 20...23 enter the middle.
        scroll.contentView.scroll(to: NSPoint(x: 0, y: offset1))
        scroll.reflectScrolledClipView(scroll.contentView)
        let visibleDown = graph.convert(scroll.contentView.bounds, from: scroll.contentView)
        let middleDown = graph.subviews.filter {
            $0.frame.minY >= visibleDown.minY + 64 && $0.frame.maxY <= visibleDown.maxY - 68
        }
        check(
            (20 ... 23).allSatisfy { index in middleDown.contains { $0 === graph.subviews[index] } },
            "Fast jump down moves previously scaled bottom rows into the unscaled middle band")
        check(
            middleDown.allSatisfy {
                CATransform3DIsIdentity($0.layer?.transform ?? CATransform3DIdentity)
                    && ($0.layer?.opacity ?? 1) == 1
            },
            "Fast jump down immediately resets middle rows to full scale and opacity")
        check(
            renderRailCenters(visible: visibleDown, rows: 20 ... 23).allSatisfy { abs($0 - railX) < 0.4 },
            "Fast jump down immediately straightens rails across previously scaled rows")
        // Hiding the scroll view must immediately reset scaled edge rows.
        scroll.isHidden = true
        scroll.updateMotion()
        for index in [10, 27] {
            let row = graph.subviews[index]
            check(
                CATransform3DIsIdentity(row.layer?.transform ?? CATransform3DIdentity)
                    && (row.layer?.opacity ?? 1) == 1,
                "Disabling scroll motion immediately resets row \(index)")
        }
        scroll.isHidden = false
        window.setContentSize(NSSize(width: 320, height: 240))
        scroll.frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        // Verify didResetScrollMotion fires when a registered container leaves edge zones or motion is disabled.
        let probeDoc = FlippedProbeDocument(frame: NSRect(x: 0, y: 0, width: 320, height: 900))
        let probe = ScrollMotionResetProbe(frame: NSRect(x: 0, y: 200, width: 320, height: 40))
        probeDoc.addSubview(probe)
        let probeScroll = SidebarListScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 480))
        probeScroll.documentView = probeDoc
        probeScroll.layoutSubtreeIfNeeded()
        let probeMotion = ScrollEdgeMotion(fadesRows: true)
        probeScroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
        probeMotion.update(in: probeScroll) { $0.apply(probe) }
        check(
            probe.applyCount == (reduceMotion ? 0 : 1) && probe.resetCount == 0,
            "Container receives applyScrollMotion when entering edge zone")
        probeScroll.contentView.scroll(to: .zero)
        probeMotion.update(in: probeScroll) { $0.apply(probe) }
        check(
            probe.resetCount == (reduceMotion ? 0 : 1),
            "Container receives didResetScrollMotion when leaving edge zone")
        probeScroll.contentView.scroll(to: NSPoint(x: 0, y: 180))
        probeMotion.update(in: probeScroll) { $0.apply(probe) }
        probeMotion.update(in: probeScroll, enabled: false) { $0.apply(probe) }
        check(
            probe.resetCount == (reduceMotion ? 0 : 2),
            "Container receives didResetScrollMotion when motion is disabled")
        print("History scroll motion: connected scaled nodes and rails, expanded files, three font scales; reduceMotion=\(reduceMotion)")
    }

    private static func verifySidebarMotion(root: String) throws {
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 320, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.contentView = nil; window.close() }
        func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
        func verify(_ panel: NSView, name: String) {
            window.contentView = panel
            panel.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            let scroll = descendants(panel).compactMap { $0 as? SidebarListScrollView }.first!
            scroll.layoutSubtreeIfNeeded()
            let document = scroll.documentView!
            document.layoutSubtreeIfNeeded()
            check(document.frame.height > scroll.contentSize.height, "\(name) fixture scrolls")
            let frame = document.frame
            let tables = descendants(document).compactMap { $0 as? NSTableView }
            let rowFrames = tables.map { table in (0 ..< table.numberOfRows).map { table.rect(ofRow: $0) } }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 55))
            scroll.reflectScrolledClipView(scroll.contentView)
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            wait("\(name) rows share scroll motion and Reduce Motion") {
                document.layoutSubtreeIfNeeded()
                return descendants(document).contains {
                    !CATransform3DIsIdentity($0.layer?.transform ?? CATransform3DIdentity)
                        || !CATransform3DIsIdentity($0.layer?.sublayerTransform ?? CATransform3DIdentity)
                } == !reduced
            }
            check(
                document.frame == frame && tables.map { table in (0 ..< table.numberOfRows).map { table.rect(ofRow: $0) } } == rowFrames,
                "\(name) motion preserves document and row geometry")
            check(descendants(document).contains { ($0.layer?.opacity ?? 1) < 1 } == !reduced, "\(name) rows fade at the edges")
        }
        let info = SessionInfoModel()
        info.sync(root: root + "/nested", projectRoot: root, projectRootSource: .shell, shellName: "zsh", shellPid: nil)
        let panel = SessionInfoPanelView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        panel.configure(model: info, session: nil, remoteProject: nil, editor: .systemDefault, showsVimHints: false, fontScale: 1)
        verify(panel, name: "Info")
        let manager = TerminalManager()
        defer {
            manager.projects.forEach { $0.terminateAll() }
            manager.windowClosed()
        }
        let remote = Project(
            fallbackName: "Remote", manager: manager,
            location: .ssh(endpoint: try SSHEndpoint(host: "example.invalid"), remoteDirectory: "/fixture"),
            createInitialSession: false)
        panel.configure(model: info, session: nil, remoteProject: remote, editor: .systemDefault, showsVimHints: false, fontScale: 1)
        verify(panel, name: "Remote Info")
        let searchRoot = URL(fileURLWithPath: root).deletingLastPathComponent().appendingPathComponent("motion-search")
        try FileManager.default.createDirectory(at: searchRoot, withIntermediateDirectories: true)
        try String(repeating: "needle\n", count: 40).write(
            to: searchRoot.appendingPathComponent("results.txt"), atomically: true, encoding: .utf8)
        let search = FileContentSearchModel()
        search.sync(root: searchRoot.path)
        search.query = "needle"
        search.run()
        wait("Motion search completes") { !search.isRunning }
        let searchPanel = FileContentSearchPanel(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        searchPanel.configure(model: search, fontScale: 1, openResult: { _ in })
        verify(searchPanel, name: "File search")
        manager.projects.forEach { $0.terminateAll() }
        manager.projects = (0 ..< 25).map { Project(fallbackName: "Project \($0)", manager: manager, createInitialSession: false) }
        let projects = ProjectSidebarNSView(manager: manager, tabDrag: TabSplitDragCoordinator(), bottomBarHeight: 30)
        projects.frame = NSRect(x: 0, y: 0, width: 320, height: 400)
        window.setContentSize(projects.frame.size)
        window.contentView = projects
        projects.layoutSubtreeIfNeeded()
        let scroll = descendants(projects).compactMap { $0 as? NSScrollView }.first!
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 130))
        scroll.reflectScrolledClipView(scroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        check(
            descendants(scroll.documentView!).contains { ($0.layer?.opacity ?? 1) < 1 } == !reduced,
            "Project sidebar shares edge fading")
        check(
            descendants(scroll.documentView!).contains {
                abs(($0.layer?.transform.m11 ?? 1) - 1) > 0.001
            } == !reduced,
            "Project sidebar rows scale on the first pass unless motion is reduced")
        projects.detach()

        let stashesView = GitStashesNSView(frame: .zero)
        check(stashesView.wantsLayer, "GitStashesNSView enables layer backing at init")
        let stashEntries = (0 ..< 25).map { index in
            GitStatusModel.StashEntry(
                index: index,
                reference: "stash@{\(index)}",
                oid: String(format: "%040d", index),
                parentOID: nil,
                untrackedParentOID: nil,
                branch: "main",
                message: "Fixture stash \(index)",
                date: Date(),
                repositoryRoot: root
            )
        }
        let stashScroll = SidebarListScrollView(frame: NSRect(x: 0, y: 0, width: 320, height: 180))
        stashScroll.drawsBackground = false
        stashScroll.documentView = stashesView
        stashScroll.applyMotion = { stashesView.applyScrollMotion($0) }
        stashesView.configure(
            stashes: stashEntries, totalCount: stashEntries.count, expandedStashIDs: [],
            fontScale: 1, isBusy: false)
        stashesView.frame = NSRect(x: 0, y: 0, width: 320, height: stashesView.requiredHeight)
        window.setContentSize(NSSize(width: 320, height: 180))
        window.contentView = stashScroll
        stashesView.layoutSubtreeIfNeeded()
        check(stashesView.frame.height > stashScroll.contentSize.height, "Git stashes fixture scrolls")
        stashScroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        stashScroll.reflectScrolledClipView(stashScroll.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        check(
            descendants(stashesView).contains { ($0.layer?.opacity ?? 1) < 1 } == !reduced,
            "Git stashes rows fade on the first pass unless motion is reduced")
        check(
            descendants(stashesView).contains {
                abs(($0.layer?.transform.m11 ?? 1) - 1) > 0.001
            } == !reduced,
            "Git stashes rows scale on the first pass unless motion is reduced")

        panel.stopPolling()
        print("Sidebar scroll motion: local Info, remote Info, file search, project rows and stashes")
    }
}
