"""Check production CoreText row caching and optionally time cache hits.

Use --source-ref <commit> --benchmark to measure the same fixture before a change.
The fixture creates no windows and removes its binary and module cache.
"""

import argparse
from pathlib import Path
import platform
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source-ref")
parser.add_argument("--benchmark", action="store_true")
options = parser.parse_args()


def source(path):
    if options.source_ref:
        return subprocess.check_output(
            ["git", "show", f"{options.source_ref}:{path}"], cwd=ROOT, text=True
        )
    return (ROOT / path).read_text()


with tempfile.TemporaryDirectory(prefix="zshell-text-shaper-") as directory:
    temporary = Path(directory)
    renderer = source("mac/zshell/Alacritty/AlacrittyRenderer.swift")
    metrics = temporary / "AlacrittyMetrics.swift"
    metrics.write_text(
        renderer[:renderer.index("/// Draws one snapshot of the grid with CoreText.")]
        .replace("import GhosttyTheme\n", "")
    )
    font = source("mac/zshell/TerminalFont.swift")
    start = font.index("    /// The terminal font for the current settings")
    end = font.index("    /// Resolves a family name", start)
    font_file = temporary / "TerminalFont.swift"
    font_file.write_text(font[:start] + font[end:])
    sources = [metrics, font_file]
    for path in (
        "mac/zshell/TerminalFontFeatures.swift",
        "mac/zshell/Alacritty/TerminalTextShaper.swift",
    ):
        destination = temporary / Path(path).name
        destination.write_text(source(path))
        sources.append(destination)
    binary = temporary / "text-shaper-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-default-isolation", "MainActor", "-strict-concurrency=complete",
        "-warnings-as-errors", "-O", "-D", "DEBUG",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "modules"),
        "-import-objc-header", str(ROOT / "mac/Vendor/alacritty-bridge/include/zshell_alacritty.h"),
        *map(str, sources), str(ROOT / "mac/tests/TerminalTextShaperTests.swift"),
        "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run(
        [str(binary), *(["--benchmark"] if options.benchmark else [])],
        cwd=ROOT, check=True, timeout=60,
    )
