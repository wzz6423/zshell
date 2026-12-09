"""Exercise the production selection-paste controller without taking GUI focus."""

from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="zshell-paste-selection-model-", dir="/tmp") as directory:
    temporary = Path(directory)
    request = temporary / "TerminalClipboardRequest.swift"
    backend = (ROOT / "mac/zshell/TerminalBackend.swift").read_text()
    request.write_text("import AppKit\n@MainActor\n" + backend[backend.index("final class TerminalClipboardRequest {"):])
    binary = temporary / "selection-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-module-cache-path", str(temporary / "ModuleCache"),
        str(request), str(ROOT / "mac/zshell/TerminalPasteSelectionController.swift"),
        str(ROOT / "mac/tests/TerminalPasteSelectionTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)
