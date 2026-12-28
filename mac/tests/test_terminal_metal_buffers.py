"""Compile the production renderer and pause real Metal reads between frames."""

from pathlib import Path
import os
import platform
import re
import subprocess
import tempfile

from swift_test_source import extract_enum


ROOT = Path(__file__).resolve().parents[2]
ALACRITTY = ROOT / "mac/zshell/Alacritty"


def check_cursor_blink_timer():
    """A blink must schedule a frame without forcing every row to rebuild."""
    view = (ALACRITTY / "AlacrittyTerminalView.swift").read_text()
    start = view.index("    private func updateCursorTimer()")
    timer = view[start:view.index("    private func resetCursorBlink()", start)]
    if re.search(r"scheduleRender\s*\(\s*force:\s*true", timer, re.S):
        raise SystemExit("updateCursorTimer still schedules a full redraw")
    if "cursorBlinkNeedsFrame = true" not in timer or "scheduleRender" not in timer:
        raise SystemExit("updateCursorTimer no longer schedules a cursor-only frame")
    render_start = view.index("        var damage = ZshellDamage()")
    decision = view[render_start:view.index("        let consumesUnconditionalRedraw", render_start)]
    for snippet in (
        "terminalFrameRowDecision(",
        "cursorBlinkNeedsFrame",
        "guard decision.presents",
        "decision.dirtyRows",
    ):
        if snippet not in decision:
            raise SystemExit(f"renderFrame lost the cursor-only row decision: {snippet}")
    hide = view.index("} else if cursorBlinking, !cursorVisible")
    if "blinkCursorRow" not in view[:hide] or "blinkCursorShape" not in view[:hide]:
        raise SystemExit("cursor row and shape must be remembered before the blink hides the cursor")
    rewritten = view.index("snapshot.cursor_shape = 3", hide)
    appended = view.index("terminalCursorBlinkDirtyRows(", rewritten)
    rendered = view.index("renderer.render(", appended)
    if "preeditChanged" not in view[appended:rendered]:
        raise SystemExit("IME cursor visibility must rebuild a cached block-cursor row")
    if "dirtyRows: dirtyRows" not in view[rendered:rendered + 900]:
        raise SystemExit("the block-cursor row is not the list passed to the renderer")
    print("PASS: updateCursorTimer schedules a cursor-only frame")


check_cursor_blink_timer()

with tempfile.TemporaryDirectory(prefix="zshell-metal-buffers-") as directory:
    temporary = Path(directory)
    bridge_target = temporary / "bridge-target"
    subprocess.run([
        "cargo", "build", "--locked",
        "--manifest-path", str(ROOT / "mac/Vendor/alacritty-bridge/Cargo.toml"),
    ], cwd=ROOT, env={**os.environ, "CARGO_TARGET_DIR": str(bridge_target)}, check=True)
    bridge_library = bridge_target / "debug/libzshell_alacritty.a"
    renderer = temporary / "TerminalMetalRenderer.swift"
    renderer.write_text((ALACRITTY / renderer.name).read_text() + """
extension TerminalMetalRenderer {
    func testUploadOrigins(
        _ origins: [Float],
        onAvailable: (@Sendable () -> Void)? = nil
    ) -> TerminalInstanceBufferPool.Lease? {
        instances = origins.map {
            Instance(origin: SIMD2($0, 0), size: SIMD2(1, 1), color: SIMD4(repeating: 1),
                     uvOrigin: .zero, uvSize: .zero, kind: 0)
        }
        return uploadInstances(waitUntilAvailable: false, onAvailable: onAvailable)
    }

    var testQueue: MTLCommandQueue { queue }
    var testPipeline: MTLRenderPipelineState { pipeline }
    var testSampler: MTLSamplerState { sampler }
    var testInstanceStride: Int { MemoryLayout<Instance>.stride }

    func testBuildSelectionGrid(
        snapshot: ZshellSnapshot,
        metrics: AlacrittyMetrics
    ) -> (instances: [(kind: UInt32, origin: SIMD2<Float>, size: SIMD2<Float>, color: SIMD4<Float>)], elapsedMs: Double) {
        if atlas == nil {
            atlas = TerminalGlyphAtlas(device: device, metrics: metrics, scale: 1)
        }
        let start = CFAbsoluteTimeGetCurrent()
        build(
            snapshot: snapshot, markedText: nil, metrics: metrics,
            padding: .zero, atlas: atlas!, paddingColor: .extend,
            dirtyRows: nil, viewportSize: CGSize(width: 1600, height: 960)
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        return (instances.map { ($0.kind, $0.origin, $0.size, $0.color) }, elapsedMs)
    }

    func testPreparedColors(
        snapshot: ZshellSnapshot,
        metrics: AlacrittyMetrics,
        dirtyRows: [Int]?
    ) -> (glyphs: Int, colors: [SIMD4<Float>]) {
        precondition(prepare(
            snapshot: snapshot, markedText: nil, metrics: metrics,
            padding: .zero, scale: 1, paddingColor: .extend,
            dirtyRows: dirtyRows, viewportSize: CGSize(width: 64, height: 64)
        ))
        return (instances.filter { $0.kind == 1 }.count, instances.map(\\.color))
    }

    func testFrameColors(
        snapshot: ZshellSnapshot,
        metrics: AlacrittyMetrics,
        dirtyRows: [Int]?
    ) -> (glyphs: [SIMD4<Float>], solids: [SIMD4<Float>]) {
        precondition(prepare(
            snapshot: snapshot, markedText: nil, metrics: metrics,
            padding: .zero, scale: 1, paddingColor: .extend,
            dirtyRows: dirtyRows, viewportSize: CGSize(width: 64, height: 64)
        ), "prepare failed")
        return (
            instances.filter { $0.kind == 1 }.map { $0.color },
            instances.filter { $0.kind == 0 }.map { $0.color }
        )
    }
}

func cursorBlinkPreservesCachedRows() {
    func rgba(_ packed: UInt32) -> SIMD4<Float> {
        SIMD4(
            Float((packed >> 16) & 0xff) / 255,
            Float((packed >> 8) & 0xff) / 255,
            Float(packed & 0xff) / 255,
            1
        )
    }

    let cursorOnly = terminalFrameRowDecision(
        needsUnconditionalRedraw: false,
        damageKind: ZSHELL_DAMAGE_NONE,
        partialRows: nil,
        presentWithoutDamage: true
    )
    precondition(cursorOnly.presents && cursorOnly.dirtyRows == .some([Int]()),
                 "cursor-only frame must present with no dirty rows")
    let forced = terminalFrameRowDecision(
        needsUnconditionalRedraw: true,
        damageKind: ZSHELL_DAMAGE_NONE,
        partialRows: nil,
        presentWithoutDamage: true
    )
    precondition(forced.presents && forced.dirtyRows == nil,
                 "an unconditional redraw must rebuild the grid")
    let partial = terminalFrameRowDecision(
        needsUnconditionalRedraw: false,
        damageKind: ZSHELL_DAMAGE_PARTIAL,
        partialRows: [3, 4],
        presentWithoutDamage: true
    )
    precondition(partial.presents && partial.dirtyRows == .some([3, 4]),
                 "emulator damage must win over a cursor blink")
    let full = terminalFrameRowDecision(
        needsUnconditionalRedraw: false,
        damageKind: ZSHELL_DAMAGE_FULL,
        partialRows: [0],
        presentWithoutDamage: true
    )
    precondition(full.presents && full.dirtyRows == nil,
                 "full damage must win over a cursor blink")
    let idle = terminalFrameRowDecision(
        needsUnconditionalRedraw: false,
        damageKind: ZSHELL_DAMAGE_NONE,
        partialRows: nil,
        presentWithoutDamage: false
    )
    precondition(!idle.presents, "a frame with no host or emulator damage must be skipped")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: cursorOnly.dirtyRows, cursorBlinkOnly: true, cursorShape: 0, cursorRow: 0
    ) == .some([0]), "a block-cursor blink must rebuild only the cursor row")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: [], cursorBlinkOnly: true, cursorShape: 1, cursorRow: 0
    ) == .some([Int]()), "a bar cursor blink must not rebuild glyph rows")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: [], cursorBlinkOnly: true, cursorShape: 2, cursorRow: 0
    ) == .some([Int]()), "an underline cursor blink must not rebuild glyph rows")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: partial.dirtyRows, cursorBlinkOnly: true, cursorShape: 0, cursorRow: 0
    ) == .some([3, 4, 0]), "partial damage must keep its rows and add the block cursor")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: forced.dirtyRows, cursorBlinkOnly: true, cursorShape: 0, cursorRow: 0
    ) == nil, "a forced frame must still rebuild the grid")
    precondition(terminalCursorBlinkDirtyRows(
        dirtyRows: [], cursorBlinkOnly: false, cursorShape: 0, cursorRow: 0
    ) == .some([Int]()), "a frame that is not a cursor blink must leave the empty row list")

    let device = MTLCreateSystemDefaultDevice()!
    let renderer = TerminalMetalRenderer(device: device)!
    renderer.setMinimumContrast(1)
    let metrics = AlacrittyMetrics(
        family: "", fallbackFamily: "", size: 13, fontThicken: false,
        fontThickenStrength: 0, lineHeight: 1, cellWidth: 8
    )
    let oldTop = rgba(0x112233)
    let oldBottom = rgba(0x445566)
    let newTop = rgba(0xaabbcc)
    let newBottom = rgba(0xddeeff)
    let background = rgba(0x010101)
    let cursor = rgba(0x00ff00)
    var cells = [ZshellCell(), ZshellCell()]
    cells[0].ch = UInt32(UInt8(ascii: "M"))
    cells[1].ch = UInt32(UInt8(ascii: "M"))
    cells[0].fg = 0x112233
    cells[1].fg = 0x445566
    cells[0].bg = 0x010101
    cells[1].bg = 0x010101
    var snapshot = ZshellSnapshot()
    snapshot.columns = 1
    snapshot.rows = 2
    snapshot.background = 0x010101
    snapshot.cursor_shape = 0
    snapshot.cursor_color = 0x00ff00
    snapshot.cursor_line = 0
    snapshot.cursor_column = 0
    cells.withUnsafeMutableBufferPointer { buffer in
        snapshot.cells = buffer.baseAddress.map { UnsafePointer($0) }
        let cached = renderer.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: nil
        )
        let cachedCursorGlyphs = cached.glyphs.filter { $0 == background }.count
        let cachedBottomGlyphs = cached.glyphs.filter { $0 == oldBottom }.count
        precondition(cachedCursorGlyphs > 0, "block cursor did not recolor its glyph")
        precondition(cachedBottomGlyphs > 0, "the other row was not cached")
        precondition(!cached.glyphs.contains(oldTop), "the cursor row kept its foreground color")
        precondition(cached.solids.contains(cursor), "the block cursor quad was not drawn")

        buffer[0].fg = 0xaabbcc
        buffer[1].fg = 0xddeeff
        snapshot.cursor_line = -1
        snapshot.cursor_column = -1
        let blockRows = terminalCursorBlinkDirtyRows(
            dirtyRows: cursorOnly.dirtyRows, cursorBlinkOnly: true, cursorShape: 0, cursorRow: 0
        )
        let hidden = renderer.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: blockRows
        )
        precondition(hidden.glyphs.filter { $0 == newTop }.count == cachedCursorGlyphs,
                     "block blink did not redraw the cursor glyph")
        precondition(hidden.glyphs.filter { $0 == oldBottom }.count == cachedBottomGlyphs,
                     "block blink rebuilt a row other than the cursor")
        precondition(!hidden.glyphs.contains(newBottom), "block blink rebuilt the other glyph row")
        precondition(!hidden.glyphs.contains(background),
                     "hidden block cursor left the background-colored glyph")
        precondition(!hidden.solids.contains(cursor), "hidden cursor quad was still drawn")

        snapshot.cursor_line = 0
        snapshot.cursor_column = 0
        let shown = renderer.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: blockRows
        )
        precondition(shown.glyphs.contains(background) && !shown.glyphs.contains(newTop),
                     "showing the block cursor kept its normal glyph foreground")
        snapshot.cursor_line = -1
        snapshot.cursor_column = -1
        let preeditHidden = renderer.testFrameColors(
            snapshot: snapshot, metrics: metrics,
            dirtyRows: terminalCursorBlinkDirtyRows(
                dirtyRows: [], cursorBlinkOnly: true, cursorShape: 0, cursorRow: 0
            )
        )
        precondition(preeditHidden.glyphs.contains(newTop)
                     && !preeditHidden.glyphs.contains(background),
                     "IME hiding the block cursor retained its background-colored glyph")

        let rebuilt = renderer.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: forced.dirtyRows
        )
        precondition(rebuilt.glyphs.contains(newTop) && rebuilt.glyphs.contains(newBottom),
                     "forced frame kept stale glyph rows: \\(rebuilt.glyphs)")
        precondition(!rebuilt.glyphs.contains(oldBottom),
                     "forced frame did not rebuild every cached glyph row")

        let bar = TerminalMetalRenderer(device: device)!
        bar.setMinimumContrast(1)
        buffer[0].fg = 0x112233
        buffer[1].fg = 0x445566
        snapshot.cursor_shape = 1
        snapshot.cursor_line = 0
        snapshot.cursor_column = 0
        let barCached = bar.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: nil
        )
        precondition(barCached.glyphs.contains(oldTop) && barCached.glyphs.contains(oldBottom),
                     "bar cursor warmup did not keep both glyph colors")
        precondition(!barCached.glyphs.contains(background), "bar cursor recolored a glyph")
        buffer[0].fg = 0xaabbcc
        buffer[1].fg = 0xddeeff
        snapshot.cursor_line = -1
        snapshot.cursor_column = -1
        let barRows = terminalCursorBlinkDirtyRows(
            dirtyRows: [], cursorBlinkOnly: true, cursorShape: 1, cursorRow: 0
        )
        let barBlink = bar.testFrameColors(
            snapshot: snapshot, metrics: metrics, dirtyRows: barRows
        )
        precondition(barBlink.glyphs == barCached.glyphs, "bar cursor blink rebuilt glyph rows")
    }
    print("PASS: block cursor blink and IME hide rebuild its row; other cursors and forced frames stay distinct")
}

func realBridgeCursorBlinkReusesRows() {
    let shell = "/bin/cat".withCString { strdup($0)! }
    defer { free(shell) }
    var config = ZshellConfig()
    config.shell = UnsafePointer(shell)
    config.columns = 8
    config.rows = 4
    config.cell_width = 8
    config.cell_height = 16
    config.scrollback_lines = 100
    config.cursor_shape = 0
    config.cursor_blinking = true
    var theme = ZshellTheme()
    theme.foreground = 0xffffff
    theme.cursor = 0x00ff00
    let handle = zshell_alacritty_new(&config, &theme, { _, _, _, _ in }, nil)!
    defer { zshell_alacritty_free(handle) }

    func takeDecision(blink: Bool, forced: Bool = false) -> TerminalFrameRowDecision {
        var damage = ZshellDamage()
        zshell_alacritty_take_damage(handle, &damage)
        let rows = damage.kind == ZSHELL_DAMAGE_PARTIAL
            ? Array(UnsafeBufferPointer(start: damage.rows, count: damage.rows_len))
            : nil
        return terminalFrameRowDecision(
            needsUnconditionalRedraw: forced, damageKind: damage.kind,
            partialRows: rows, presentWithoutDamage: blink
        )
    }

    precondition(takeDecision(blink: false).dirtyRows == nil)
    for shape: UInt8 in [0, 1, 2] {
        zshell_alacritty_set_cursor_style(handle, shape, true)
        _ = takeDecision(blink: false)
        let blink = takeDecision(blink: true)
        precondition(blink.presents && blink.dirtyRows == .some([Int]()),
                     "real bridge still damages an idle cursor frame")
        precondition(terminalCursorBlinkDirtyRows(
            dirtyRows: blink.dirtyRows, cursorBlinkOnly: true,
            cursorShape: Int(shape), cursorRow: 0
        ) == .some(shape == 0 ? [0] : []), "real blink rebuilt the wrong rows")
        precondition(!takeDecision(blink: false).presents,
                     "real bridge still presents empty wakeups")
    }
    precondition(takeDecision(blink: true, forced: true).dirtyRows == nil,
                 "host force redraw was lost with real empty damage")
    print("PASS: actual Alacritty damage supports retained rows for all cursor shapes")
}

func sharedDeviceResourcesAndSelectionPaletteCaching() {
    func rgba(_ packed: UInt32) -> SIMD4<Float> {
        SIMD4(
            Float((packed >> 16) & 0xff) / 255,
            Float((packed >> 8) & 0xff) / 255,
            Float(packed & 0xff) / 255,
            1
        )
    }

    let device = MTLCreateSystemDefaultDevice()!
    let beforeCount = TerminalMetalRenderer.shaderCompilationCount
    let first = TerminalMetalRenderer(device: device)!
    let second = TerminalMetalRenderer(device: device)!
    precondition(first.testQueue === second.testQueue, "Command queue must be cached per device")
    precondition(first.testPipeline === second.testPipeline, "Render pipeline must be cached per device")
    precondition(first.testSampler === second.testSampler, "Sampler must be cached per device")
    let afterCount = TerminalMetalRenderer.shaderCompilationCount
    precondition(afterCount == beforeCount || afterCount == beforeCount + 1,
                 "Shader library must compile at most once per device")
    let third = TerminalMetalRenderer(device: device)!
    precondition(third.testPipeline === first.testPipeline)
    precondition(TerminalMetalRenderer.shaderCompilationCount == afterCount,
                 "Re-creating a renderer on the same device must not recompile shaders")

    let metrics = AlacrittyMetrics(
        family: "", fallbackFamily: "", size: 13, fontThicken: false,
        fontThickenStrength: 0, lineHeight: 1, cellWidth: 1
    )
    let columns = 200
    let rows = 60
    var cells = [ZshellCell](repeating: ZshellCell(), count: columns * rows)
    for index in cells.indices {
        cells[index].ch = UInt32(UInt8(ascii: "A"))
        cells[index].fg = 0x112233
        cells[index].bg = 0x050607
    }
    var snapshot = ZshellSnapshot()
    snapshot.columns = columns
    snapshot.rows = rows
    snapshot.background = 0x050607
    snapshot.cursor_shape = 0
    snapshot.cursor_color = 0x00ff00
    snapshot.cursor_line = -1
    snapshot.cursor_column = -1

    SelectionProbe.allowed = true
    defer {
        SelectionProbe.allowed = false
        SelectionProbe.calls = 0
    }
    // Use a low-contrast selection pair so the minimum contrast adjustment path executes too.
    SelectionProbe.palette = (foreground: 0x2a4a6e, background: 0x224466)
    SelectionProbe.calls = 0
    first.setMinimumContrast(1)
    let expectedBackground = rgba(0x224466)
    let expectedForeground = rgba(
        AlacrittyRenderer.contrastedColor(
            0x2a4a6e, against: 0x224466, minimumRatio: TerminalContrast.defaultMinimumRatio
        )
    )

    cells.withUnsafeMutableBufferPointer { buffer in
        snapshot.cells = buffer.baseAddress.map { UnsafePointer($0) }
        _ = first.testBuildSelectionGrid(snapshot: snapshot, metrics: metrics)
        precondition(SelectionProbe.calls == 0,
                     "Unselected grid must never query selectionColors() (got \\(SelectionProbe.calls))")

        for index in buffer.indices {
            buffer[index].flags = UInt16(ZSHELL_CELL_SELECTED)
            if index % 40 == 0 {
                buffer[index].flags |= UInt16(ZSHELL_CELL_UNDERLINE | ZSHELL_CELL_STRIKEOUT)
            }
            if index % 17 == 0 {
                buffer[index].flags |= UInt16(ZSHELL_CELL_INVERSE | ZSHELL_CELL_DIM)
            }
        }
        snapshot.cursor_line = 0
        snapshot.cursor_column = 0

        SelectionProbe.calls = 0
        let selected = first.testBuildSelectionGrid(snapshot: snapshot, metrics: metrics)
        precondition(SelectionProbe.calls == 1,
                     "Full-selected 200x60 grid must query selectionColors() once, got \\(SelectionProbe.calls)")
        let backgrounds = selected.instances.filter { $0.kind == 0 && $0.size.y > 2 && $0.color != rgba(0x00ff00) }
        precondition(backgrounds.count == rows && backgrounds.allSatisfy { $0.color == expectedBackground },
                     "Selected row backgrounds must match selection background color")
        let decorations = selected.instances.filter { $0.kind == 0 && $0.size.y == 1 }
        let expectedDecorations = (0 ..< columns * rows).filter { $0 % 40 == 0 }.count * 2
        precondition(decorations.count == expectedDecorations,
                     "Expected \\(expectedDecorations) underline/strikeout quads, got \\(decorations.count)")
        let cursorDecorations = decorations.filter { $0.origin.x < Float(metrics.cellWidth) - 0.5 && $0.origin.y < Float(metrics.cellHeight) - 0.5 }
        let nonCursorDecorations = decorations.filter { $0.origin.x >= Float(metrics.cellWidth) - 0.5 || $0.origin.y >= Float(metrics.cellHeight) - 0.5 }
        precondition(cursorDecorations.count == 2 && cursorDecorations.allSatisfy { $0.color == expectedBackground },
                     "Selected block-cursor decorations must invert to selection background")
        precondition(nonCursorDecorations.allSatisfy { $0.color == expectedForeground },
                     "Selected decorations must use contrasted selection foreground")
        let glyphs = selected.instances.filter { $0.kind == 1 }
        precondition(!glyphs.isEmpty, "Expected selected glyphs")
        let gridWidth = Float(columns) * Float(metrics.cellWidth)
        let interiorGlyphs = glyphs.filter {
            $0.origin.x >= 0 && $0.origin.x + $0.size.x <= gridWidth
                && ($0.origin.x >= Float(metrics.cellWidth) || $0.origin.y >= Float(metrics.cellHeight))
        }
        precondition(!interiorGlyphs.isEmpty, "Expected interior selected glyphs")
        if let mismatch = interiorGlyphs.first(where: { $0.color != expectedForeground }) {
            preconditionFailure(
                "Selected glyph at \\(mismatch.origin) size=\\(mismatch.size) had color \\(mismatch.color), expected \\(expectedForeground)"
            )
        }
        let cursorGlyph = glyphs.first {
            $0.origin.x >= 0 && $0.origin.x < Float(metrics.cellWidth)
                && $0.origin.y < Float(metrics.cellHeight)
        }
        precondition(cursorGlyph?.color == expectedBackground,
                     "Block cursor on a selected cell must invert to selection background")
        let elapsed = String(format: "%.2f", selected.elapsedMs)
        print("PASS: shared Metal resources + 200x60 full-selected build cached selection palette (calls=1, \\(elapsed) ms)")
    }
}
""")

    # Keep production metrics and color resolution; theme selection is outside
    # this fixture, which only uses unselected cells and solid cursor instances.
    source = (ALACRITTY / "AlacrittyRenderer.swift").read_text()
    metrics = source[:source.index("/// Draws one snapshot of the grid with CoreText.")]
    colors = source[source.index("    // MARK: - Colors"):]
    selection_start = colors.index("    static func selectionColors()")
    selection_end = colors.index("    final class ContrastCache", selection_start)
    colors = (colors[:selection_start] + """
    static func selectionColors() -> (foreground: UInt32, background: UInt32) {
        guard SelectionProbe.allowed else {
            preconditionFailure("Selection colors are outside this buffer fixture")
        }
        SelectionProbe.calls += 1
        return SelectionProbe.palette
    }

""" + colors[selection_end:])
    models = temporary / "RendererModels.swift"
    settings = (ROOT / "mac/zshell/AppSettings.swift").read_text()
    models.write_text("""
@MainActor
enum SelectionProbe {
    static var allowed = false
    static var calls = 0
    static var palette: (foreground: UInt32, background: UInt32) = (0xffffff, 0x224466)
}
""" + metrics.replace("import GhosttyTheme\n", "")
                      + extract_enum(settings, "TerminalPaddingColor")
                      + "struct AlacrittyRenderer {\n" + colors)

    font_source = (ROOT / "mac/zshell/TerminalFont.swift").read_text()
    font_start = font_source.index("    /// The terminal font for the current settings")
    font_end = font_source.index("    /// Resolves a family name", font_start)
    font = temporary / "TerminalFont.swift"
    font.write_text(font_source[:font_start] + font_source[font_end:])

    harness = (ROOT / "mac/tests/TerminalMetalBufferTests.swift").read_text()
    marker = '        print("Metal buffer ownership tests passed (real GPU, upload/render/growth/reuse/lifecycle)")'
    if marker not in harness:
        raise SystemExit("metal buffer test entry point moved")
    tests = temporary / "TerminalMetalBufferTests.swift"
    tests.write_text(harness.replace(
        marker,
        "        cursorBlinkPreservesCachedRows()\n"
        "        realBridgeCursorBlinkReusesRows()\n"
        "        sharedDeviceResourcesAndSelectionPaletteCaching()\n" + marker,
        1
    ))

    binary = temporary / "metal-buffer-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-default-isolation", "MainActor", "-strict-concurrency=complete",
        "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "modules"),
        "-import-objc-header", str(ROOT / "mac/Vendor/alacritty-bridge/include/zshell_alacritty.h"),
        str(ALACRITTY / "TerminalInstanceBufferPool.swift"),
        str(ALACRITTY / "TerminalGlyphAtlas.swift"),
        str(ALACRITTY / "TerminalTextShaper.swift"),
        str(ROOT / "mac/zshell/TerminalFontFeatures.swift"),
        str(ALACRITTY / "AlacrittyKittyGraphics.swift"),
        str(ROOT / "mac/zshell/TerminalContrast.swift"),
        str(font), str(models), str(renderer),
        str(tests),
        str(bridge_library),
        "-framework", "IOKit", "-framework", "Security", "-framework", "SystemConfiguration",
        "-lutil",
        "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=45)
