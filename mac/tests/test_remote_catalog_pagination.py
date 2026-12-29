"""Verify RemoteHostClient catalog pagination against unit fixtures and live zshell-server."""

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
parser.add_argument("--server-binary", type=Path, default=None)
options = parser.parse_args()
build = options.derived_data / "Build"
products = build / "Products/Debug"
library = products / "zshell Debug.app/Contents/MacOS/zshell.debug.dylib"
server_binary = options.server_binary or (
    products / "zshell Debug.app/Contents/Resources/zshell-server"
)
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {options.derived_data} first")
if not server_binary.is_file():
    raise SystemExit(f"Built zshell-server not found at {server_binary}")

with tempfile.TemporaryDirectory(prefix="zshell-catalog-pagination-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / ("zshellCatalogPaginationProbe_" + uuid.uuid4().hex)
    source = temporary / "RemoteCatalogPaginationTests.swift"
    source.write_text(
        "@testable import zshell\n"
        + (ROOT / "mac/tests/RemoteCatalogPaginationTests.swift").read_text()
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
        env={
            **os.environ,
            "CFFIXED_USER_HOME": directory,
            "ZSHELL_TEST_SERVER_BINARY": str(server_binary.resolve()),
        },
    )
