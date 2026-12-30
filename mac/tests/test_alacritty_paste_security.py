"""Verify bracketed-paste delimiter stripping and unsafe-paste gating in Alacritty."""

import argparse
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument(
    "--derived-data",
    type=Path,
    default=Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", ROOT / "mac/build/debug")),
)
options = parser.parse_args()
build = options.derived_data / "Build"
products = build / "Products/Debug"
library = products / "zshell Debug.app/Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {options.derived_data} first")

with tempfile.TemporaryDirectory(prefix="zshell-alacritty-paste-security-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / ("zshellAlacrittyPasteSecurityProbe_" + uuid.uuid4().hex)
    source = temporary / "AlacrittyPasteSecurityTests.swift"
    source.write_text(
        "@testable import zshell\n"
        + (ROOT / "mac/tests/AlacrittyPasteSecurityTests.swift").read_text()
    )
    arguments = [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "ModuleCache"),
        "-I", str(products), "-I", str(products / "include"), "-F", str(products),
    ]
    for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
        arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
    for include in (
        "STTextView/Sources/STObjCLandShim/include",
        "swift-cmark/src/include",
        "swift-cmark/extensions/include",
        "swift-markdown/Sources/CAtomic/include",
    ):
        path = ROOT / "mac/Vendor" / include
        arguments += ["-I", str(path), "-Xcc", f"-fmodule-map-file={path / 'module.modulemap'}"]
    arguments += [
        "-I", str(ROOT / "mac/Vendor/alacritty-bridge/include"),
        "-I", str(ROOT / "mac/Vendor/tree-sitter/lib/include"),
        str(library),
        "-Xlinker", "-rpath", "-Xlinker", str(products),
        "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
        "-o", str(binary),
        str(source),
    ]
    subprocess.run(arguments, cwd=ROOT, check=True)
    subprocess.run(
        [str(binary)],
        cwd=ROOT,
        check=True,
        timeout=60,
        env={**os.environ, "CFFIXED_USER_HOME": directory},
    )
