"""Exercise production AppKit animation state and cleanup without desktop input."""

from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="zshell-interface-motion-") as directory:
    temporary = Path(directory)
    binary = temporary / "motion-tests"
    category = (ROOT / "mac/zshell/Settings/SettingsWindowController.swift").read_text()
    category = category[category.index("enum SettingsCategory:"):category.index("    func makePane()")]
    dependencies = temporary / "Category.swift"
    dependencies.write_text("import AppKit\n" + category + "}\n")
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-default-isolation", "MainActor", "-module-cache-path", str(temporary / "modules"),
        str(ROOT / "mac/zshell/InterfaceMotion.swift"),
        str(ROOT / "mac/zshell/AppLocalization.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsPaneKit.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsSidebar.swift"), str(dependencies),
        str(ROOT / "mac/tests/InterfaceMotionTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=15)
