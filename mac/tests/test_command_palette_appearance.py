"""Render the production command palette without launching Zshell or using xcodebuild."""

import argparse
from pathlib import Path
import platform
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "mac/zshell"
VENDOR = ROOT / "mac/Vendor"

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source-ref", help="Render the command palette source at this Git ref")
parser.add_argument("--snapshot-dir", type=Path, help="Save the offscreen renders for visual inspection")
args = parser.parse_args()

with tempfile.TemporaryDirectory(prefix="zshell-command-palette-") as directory:
    temporary = Path(directory)
    compiler = ["xcrun", "swiftc", "-parse-as-library", "-target", f"{platform.machine()}-apple-macos15.6",
                "-module-cache-path", str(temporary / "modules"), "-I", str(temporary)]

    def compile_module(name, sources):
        output = temporary / f"{name}.o"
        subprocess.run([
            *compiler, "-whole-module-optimization", "-emit-module", "-emit-object",
            "-module-name", name, "-emit-module-path", str(temporary / f"{name}.swiftmodule"),
            *sources, "-o", output,
        ], check=True, timeout=120)
        return output

    ghostty = VENDOR / "libghostty-spm/Sources"
    configuration = ghostty / "GhosttyTerminal/Configuration"
    terminal_configuration = temporary / "TerminalConfiguration.swift"
    terminal_configuration.write_text("import Foundation\n" + (configuration / terminal_configuration.name).read_text())
    color_scheme = temporary / "TerminalColorScheme.swift"
    color_scheme.write_text("public enum TerminalColorScheme { case light, dark }\n")
    terminal = compile_module("GhosttyTerminal", [
        terminal_configuration, configuration / "TerminalTheme.swift", color_scheme,
    ])
    theme = compile_module("GhosttyTheme", sorted((ghostty / "GhosttyTheme").rglob("*.swift")))
    fuzzy = compile_module("FuzzyMatch", sorted((VENDOR / "FuzzyMatch/Sources/FuzzyMatch").rglob("*.swift")))

    palette = APP / "CommandPaletteView.swift"
    if args.source_ref:
        source = subprocess.check_output(["git", "show", f"{args.source_ref}:mac/zshell/{palette.name}"], cwd=ROOT)
        palette = temporary / palette.name
        palette.write_bytes(source)

    binary = temporary / "command-palette-tests"
    subprocess.run([
        *compiler, "-swift-version", "5", "-default-isolation", "MainActor", terminal, theme, fuzzy, palette,
        *(APP / name for name in ("Theme.swift", "ProjectFileSearch.swift", "GitProxy.swift", "GitCommandRunner.swift", "ScrollEdgeMotion.swift")),
        ROOT / "mac/tests/CommandPaletteAppearanceTests.swift", "-o", binary,
    ], check=True, timeout=120)
    arguments = [binary]
    if args.snapshot_dir:
        args.snapshot_dir.mkdir(parents=True, exist_ok=True)
        arguments.append(args.snapshot_dir.resolve())
    result = subprocess.run(arguments, cwd=temporary, timeout=30)
    raise SystemExit(result.returncode)
