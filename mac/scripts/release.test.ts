import { describe, expect, test } from "bun:test";
import { createPrivateKey, createPublicKey, randomBytes } from "node:crypto";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { findGenerateAppcast } from "./generate-appcast";
import { architectures, feedName, isMachO, packageName, resolveDeveloperDir, resolveSignUpdate, validateRelease, verifyCodeSignatures, verifyKeyPair } from "./release";

describe("stable release preflight", () => {
  test("refuses ad-hoc and invalid release metadata", () => {
    expect(() => validateRelease("0.1.0", "3", "zshell Release Signing")).not.toThrow();
    for (const args of [["0.1.0", "3", "-"], ["0.1.0", "0", "cert"], ["0.1.0-preview.1", "3", "cert"], ["../0.1.0", "3", "cert"]]) {
      expect(() => validateRelease(args[0]!, args[1]!, args[2]!)).toThrow();
    }
  });
  test("one distinct package and feed per architecture", () => {
    expect(new Set(architectures.map(arch => packageName("0.1.0", arch))).size).toBe(3);
    expect(architectures.map(feedName)).toEqual(["appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"]);
  });
  test("rejects wrong keys and unsafe private-key permissions before building", () => {
    const dir = mkdtempSync(join(tmpdir(), "zshell-key-test-"));
    try {
      const seed = randomBytes(32);
      const privateKey = createPrivateKey({ key: Buffer.concat([Buffer.from("302e020100300506032b657004220420", "hex"), seed]), format: "der", type: "pkcs8" });
      const publicKey = createPublicKey(privateKey.export({ format: "pem", type: "pkcs8" })).export({ format: "der", type: "spki" }).subarray(-32).toString("base64");
      const path = join(dir, "private-key");
      writeFileSync(path, seed.toString("base64"), { mode: 0o600 });
      expect(() => verifyKeyPair(path, publicKey)).not.toThrow();
      expect(() => verifyKeyPair(path, randomBytes(32).toString("base64"))).toThrow("does not match");
      const link = join(dir, "linked-key");
      symlinkSync(path, link);
      expect(() => verifyKeyPair(link, publicKey)).toThrow();
      chmodSync(path, 0o644);
      expect(() => verifyKeyPair(path, publicKey)).toThrow("permissions");
    } finally { rmSync(dir, { recursive: true }); }
  });
  test("does not override DEVELOPER_DIR with a nonexistent Xcode-beta", () => {
    const beta = "/Applications/Xcode-beta.app/Contents/Developer";
    const stable = "/Applications/Xcode.app/Contents/Developer";
    expect(resolveDeveloperDir({}, () => false)).toBeUndefined();
    expect(resolveDeveloperDir({}, path => path === beta)).toBe(beta);
    expect(resolveDeveloperDir({ DEVELOPER_DIR: stable }, () => true)).toBe(stable);
  });
  test("validates sibling sign_update eagerly", () => {
    const dir = mkdtempSync(join(tmpdir(), "zshell-sign-update-test-"));
    try {
      const generator = join(dir, "generate_appcast");
      writeFileSync(generator, "");
      expect(() => resolveSignUpdate(generator)).toThrow("sign_update is missing");
      const signUpdate = join(dir, "sign_update");
      writeFileSync(signUpdate, "");
      expect(resolveSignUpdate(generator)).toBe(signUpdate);
    } finally { rmSync(dir, { recursive: true }); }
  });
  test("isMachO inspects headers and distinguishes fat Mach-O from Java class files", () => {
    const dir = mkdtempSync(join(tmpdir(), "zshell-macho-test-"));
    try {
      const write = (name: string, bytes: number[]) => {
        const path = join(dir, name);
        writeFileSync(path, Buffer.from(bytes));
        return path;
      };
      expect(isMachO(write("empty", []))).toBe(false);
      expect(isMachO(write("short", [0xfe, 0xed, 0xfa]))).toBe(false);
      expect(isMachO(write("text", [0x23, 0x21, 0x2f, 0x62]))).toBe(false);
      expect(isMachO(write("mh64", [0xfe, 0xed, 0xfa, 0xcf]))).toBe(true);
      expect(isMachO(write("mh64-le", [0xcf, 0xfa, 0xed, 0xfe]))).toBe(true);
      expect(isMachO(write("mh32", [0xfe, 0xed, 0xfa, 0xce]))).toBe(true);
      expect(isMachO(write("mh32-le", [0xce, 0xfa, 0xed, 0xfe]))).toBe(true);
      expect(isMachO(write("fat-truncated", [0xca, 0xfe, 0xba, 0xbe]))).toBe(false);
      expect(isMachO(write("fat-zero", [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x00]))).toBe(false);
      expect(isMachO(write("fat-2", [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x02]))).toBe(true);
      expect(isMachO(write("fat64-2", [0xca, 0xfe, 0xba, 0xbf, 0x00, 0x00, 0x00, 0x02]))).toBe(true);
      expect(isMachO(write("fat-swapped-2", [0xbe, 0xba, 0xfe, 0xca, 0x02, 0x00, 0x00, 0x00]))).toBe(true);
      expect(isMachO(write("fat64-swapped-2", [0xbf, 0xba, 0xfe, 0xca, 0x02, 0x00, 0x00, 0x00]))).toBe(true);
      expect(isMachO(write("fat-too-many", [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x21]))).toBe(false);
      expect(isMachO(write("java-1.1", [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x2d]))).toBe(false);
      expect(isMachO(write("java-17", [0xca, 0xfe, 0xba, 0xbe, 0x00, 0x00, 0x00, 0x3d]))).toBe(false);
      expect(isMachO(write("java-preview", [0xca, 0xfe, 0xba, 0xbe, 0xff, 0xff, 0x00, 0x41]))).toBe(false);
      if (process.platform === "darwin") expect(isMachO("/usr/bin/true")).toBe(true);
    } finally { rmSync(dir, { recursive: true }); }
  });
  test("findGenerateAppcast falls back to vendored Sparkle CLI tools", async () => {
    const previousSparkle = process.env.SPARKLE_BIN;
    const previousPath = process.env.PATH;
    const dir = mkdtempSync(join(tmpdir(), "zshell-appcast-test-"));
    try {
      delete process.env.SPARKLE_BIN;
      process.env.PATH = "";
      const vendored = resolve(import.meta.dir, "../Vendor/Sparkle/bin/generate_appcast");
      expect(await findGenerateAppcast()).toBe(vendored);
      expect(existsSync(join(dirname(vendored), "sign_update"))).toBe(true);

      const override = join(dir, "generate_appcast");
      writeFileSync(override, "");
      process.env.SPARKLE_BIN = dir;
      expect(await findGenerateAppcast()).toBe(override);
    } finally {
      if (previousSparkle === undefined) delete process.env.SPARKLE_BIN;
      else process.env.SPARKLE_BIN = previousSparkle;
      if (previousPath === undefined) delete process.env.PATH;
      else process.env.PATH = previousPath;
      rmSync(dir, { recursive: true });
    }
  });
  test("test-sparkle-install.py falls back to vendored generate_appcast", () => {
    const script = resolve(import.meta.dir, "test-sparkle-install.py");
    const vendored = resolve(import.meta.dir, "../Vendor/Sparkle/bin/generate_appcast");
    const result = Bun.spawnSync(["python3", "-B", "-c", `
import importlib.util, os, sys
os.environ.pop("SPARKLE_BIN", None)
os.environ["PATH"] = ""
spec = importlib.util.spec_from_file_location("sparkle_install", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
print(module.appcast_tool())
`, script], { stdout: "pipe", stderr: "pipe" });
    expect(result.exitCode).toBe(0);
    expect(result.stdout.toString().trim()).toBe(vendored);
  });
  test("setup-release-signing.py detects -legacy and defers keychain write with cleanup", () => {
    const script = resolve(import.meta.dir, "setup-release-signing.py");
    const result = Bun.spawnSync(["python3", "-B", "-c", `
import contextlib, importlib.util, io, subprocess, sys, tempfile
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location("setup_signing", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

def run_case(legacy_supported, fail_at):
    with tempfile.TemporaryDirectory() as home_str, tempfile.TemporaryDirectory() as backup_str:
        home = Path(home_str)
        backup = Path(backup_str)
        (home / "Library/Keychains").mkdir(parents=True)
        calls = []
        def fake_run(args, **kwargs):
            calls.append(list(args))
            if args[:3] == ["openssl", "pkcs12", "-help"]:
                stderr = " -legacy Use legacy encryption\\n" if legacy_supported else "usage: pkcs12\\n"
                return subprocess.CompletedProcess(args, 0 if legacy_supported else 1, "", stderr)
            if args[:2] == ["security", "find-generic-password"]:
                return subprocess.CompletedProcess(args, 44, b"", b"")
            if args[:2] == ["security", "delete-keychain"]:
                Path(args[2]).unlink(missing_ok=True)
                return subprocess.CompletedProcess(args, 0, b"", b"")
            if args[:2] == ["openssl", "req"]:
                for flag in ("-keyout", "-out"):
                    Path(args[args.index(flag) + 1]).write_text("pem")
            elif args[:3] == ["openssl", "pkcs12", "-export"]:
                if fail_at == "pkcs12":
                    return subprocess.CompletedProcess(args, 1, b"", b"boom")
                Path(args[args.index("-out") + 1]).write_text("p12")
            elif args[:2] == ["security", "create-keychain"]:
                Path(args[-1]).write_text("keychain")
            elif args[:2] == ["security", "import"] and fail_at == "import":
                return subprocess.CompletedProcess(args, 1, b"", b"boom")
            return subprocess.CompletedProcess(args, 0, b"", b"")

        keychain = home / "Library/Keychains/zshell-release-signing.keychain-db"
        error = None
        with mock.patch.object(Path, "home", return_value=home), \\
             mock.patch.object(subprocess, "run", side_effect=fake_run), \\
             mock.patch.object(sys, "argv", ["setup-release-signing.py", "--backup-directory", backup_str]), \\
             contextlib.redirect_stdout(io.StringIO()):
            try:
                module.main()
            except RuntimeError as exc:
                error = str(exc)
        return {
            "error": error,
            "calls": calls,
            "backup_files": sorted(p.name for p in backup.iterdir()),
            "backup_modes": sorted(oct(p.stat().st_mode & 0o777) for p in backup.iterdir()),
            "keychain_exists": keychain.exists(),
        }

success_legacy = run_case(True, None)
assert success_legacy["error"] is None, success_legacy
pkcs12_call = next(c for c in success_legacy["calls"] if c[:3] == ["openssl", "pkcs12", "-export"])
assert "-legacy" in pkcs12_call
assert success_legacy["calls"][-1][:2] == ["security", "add-generic-password"]
partition_idx = next(i for i, c in enumerate(success_legacy["calls"]) if c[:2] == ["security", "set-key-partition-list"])
assert partition_idx < len(success_legacy["calls"]) - 1
assert len(success_legacy["backup_files"]) == 3
assert success_legacy["backup_modes"] == ["0o600", "0o600", "0o600"]

success_libressl = run_case(False, None)
assert success_libressl["error"] is None, success_libressl
pkcs12_call_no_legacy = next(c for c in success_libressl["calls"] if c[:3] == ["openssl", "pkcs12", "-export"])
assert "-legacy" not in pkcs12_call_no_legacy

failed_pkcs12 = run_case(False, "pkcs12")
assert failed_pkcs12["error"] == "openssl pkcs12 failed (exit 1)", failed_pkcs12
assert not any(c[:2] == ["security", "add-generic-password"] for c in failed_pkcs12["calls"])
assert failed_pkcs12["backup_files"] == []
assert not failed_pkcs12["keychain_exists"]

failed_import = run_case(True, "import")
assert failed_import["error"] == "security import failed (exit 1)", failed_import
assert not any(c[:2] == ["security", "add-generic-password"] for c in failed_import["calls"])
assert any(c[:2] == ["security", "delete-keychain"] for c in failed_import["calls"])
assert failed_import["backup_files"] == []
assert not failed_import["keychain_exists"]
print("ok")
`, script], { stdout: "pipe", stderr: "pipe" });
    if (result.exitCode !== 0) throw new Error(result.stderr.toString() || result.stdout.toString());
    expect(result.stdout.toString().trim()).toBe("ok");
  });
  test("build-remote-server.sh guards rustup, checks rustc/target, and fixes PATH order", () => {
    const script = resolve(import.meta.dir, "build-remote-server.sh");
    const bridge = resolve(import.meta.dir, "build-alacritty-bridge.sh");
    const expectedLoop = 'for candidate in /usr/local/bin /opt/homebrew/bin "${HOME}/.cargo/bin"; do';
    expect(readFileSync(script, "utf8")).toContain(expectedLoop);
    expect(readFileSync(bridge, "utf8")).toContain(expectedLoop);

    const dir = mkdtempSync(join(tmpdir(), "zshell-remote-build-test-"));
    try {
      const bin = join(dir, "bin");
      const home = join(dir, "home");
      const srcRoot = join(dir, "mac");
      const tempDir = join(dir, "tmp");
      const buildDir = join(dir, "products");
      mkdirSync(bin, { recursive: true });
      mkdirSync(home, { recursive: true });
      mkdirSync(srcRoot, { recursive: true });
      mkdirSync(tempDir, { recursive: true });
      mkdirSync(buildDir, { recursive: true });

      const writeStub = (name: string, body: string) => {
        const path = join(bin, name);
        writeFileSync(path, `#!/bin/sh\n${body}\n`, { mode: 0o755 });
      };
      // rustup has no default toolchain (exits 1), while cargo exists without rustc.
      writeStub("rustup", "exit 1");
      writeStub("cargo", "exit 0");
      const baseEnv = {
        HOME: home,
        PATH: `${bin}:/usr/bin:/bin`,
        SRCROOT: srcRoot,
        TARGET_TEMP_DIR: tempDir,
        TARGET_BUILD_DIR: buildDir,
        UNLOCALIZED_RESOURCES_FOLDER_PATH: "Resources",
        ARCHS: "arm64",
      };
      const noRustc = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(noRustc.exitCode).not.toBe(0);
      expect(noRustc.stderr.toString()).toContain("rustc is required");

      // With rustc present but the target libdir missing, target pre-check fails cleanly.
      writeStub("rustc", 'if [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo /nonexistent; exit 0; fi; exit 1');
      mkdirSync(join(dir, "remote/src"), { recursive: true });
      mkdirSync(join(srcRoot, "Vendor/alacritty-bridge/src"), { recursive: true });
      mkdirSync(join(srcRoot, "zshell/ShellIntegration/TerminalCompletions"), { recursive: true });
      mkdirSync(join(srcRoot, "zshell/ThirdPartyNotices"), { recursive: true });
      mkdirSync(join(srcRoot, "zshell/AgentIntegrations/opencode"), { recursive: true });
      mkdirSync(join(srcRoot, "zshell/AgentIntegrations/pi"), { recursive: true });
      for (const rel of [
        "remote/Cargo.toml",
        "remote/Cargo.lock",
        "remote/build.rs",
        "mac/Vendor/alacritty-bridge/Cargo.toml",
        "mac/Vendor/alacritty-bridge/Cargo.lock",
        "mac/zshell/ThirdPartyNotices/Kero.txt",
        "mac/zshell/AgentIntegrations/opencode/zshell-agent-state.js",
        "mac/zshell/AgentIntegrations/opencode/zshell-conversation-tui.js",
        "mac/zshell/AgentIntegrations/pi/zshell-agent-state.pi.txt",
      ]) writeFileSync(join(dir, rel), "");
      const noTarget = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(noTarget.exitCode).not.toBe(0);
      expect(noTarget.stderr.toString()).toContain("Rust target aarch64-apple-darwin is not installed");

      // With an active rustup toolchain missing the requested target, suggest rustup target add.
      writeStub("rustup", `if [ "$1" = "which" ] && [ "$2" = "cargo" ]; then echo "${join(bin, "cargo")}"; exit 0; fi; exit 1`);
      const noRustupTarget = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(noRustupTarget.exitCode).not.toBe(0);
      expect(noRustupTarget.stderr.toString()).toContain("Run: rustup target add aarch64-apple-darwin");

      // When cargo is absent from PATH, ~/.cargo/bin wins over Homebrew and /usr/local/bin.
      const homeCargoBin = join(home, ".cargo/bin");
      mkdirSync(homeCargoBin, { recursive: true });
      // Shadow any host Homebrew rustup so the test verifies candidate PATH precedence hermetically.
      writeFileSync(join(homeCargoBin, "rustup"), "#!/bin/sh\nexit 1\n", { mode: 0o755 });
      writeFileSync(join(homeCargoBin, "cargo"), '#!/bin/sh\necho "home-cargo-selected" >&2\nexit 42\n', { mode: 0o755 });
      writeFileSync(join(homeCargoBin, "rustc"), '#!/bin/sh\nif [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo /nonexistent; exit 0; fi\nif [ "$1" = "--print" ] && [ "$2" = "target-libdir" ]; then echo "' + homeCargoBin + '"; exit 0; fi\nexit 1\n', { mode: 0o755 });
      const homeWins = Bun.spawnSync(["zsh", script], { env: { ...baseEnv, PATH: "/usr/bin:/bin" }, stdout: "pipe", stderr: "pipe" });
      expect(homeWins.exitCode).toBe(42);
      expect(homeWins.stderr.toString()).toContain("home-cargo-selected");
    } finally { rmSync(dir, { recursive: true }); }
  }, { timeout: 30_000 });
  test("build-alacritty-bridge.sh guards rustup fallback and prepends rustup toolchain before rustc check", () => {
    const script = resolve(import.meta.dir, "build-alacritty-bridge.sh");
    const dir = mkdtempSync(join(tmpdir(), "zshell-alacritty-bridge-build-test-"));
    try {
      const bin = join(dir, "bin");
      const toolchainBin = join(dir, "toolchain/bin");
      const home = join(dir, "home");
      const srcRoot = join(dir, "mac");
      const tempDir = join(dir, "tmp");
      const productsDir = join(dir, "products");
      const targetLibDir = join(dir, "target-libdir");
      for (const path of [bin, toolchainBin, home, join(srcRoot, "Vendor/alacritty-bridge/src"), tempDir, productsDir, targetLibDir]) {
        mkdirSync(path, { recursive: true });
      }
      writeFileSync(join(srcRoot, "Vendor/alacritty-bridge/Cargo.toml"), "");
      writeFileSync(join(srcRoot, "Vendor/alacritty-bridge/Cargo.lock"), "");

      const writeStub = (directory: string, name: string, body: string) => {
        writeFileSync(join(directory, name), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
      };
      const baseEnv = {
        HOME: home,
        PATH: `${bin}:/usr/bin:/bin`,
        SRCROOT: srcRoot,
        BUILT_PRODUCTS_DIR: productsDir,
        TARGET_TEMP_DIR: tempDir,
        ARCHS: "arm64",
      };

      // Unconfigured rustup falls back to rustc target-libdir and reaches cargo.
      writeStub(bin, "rustup", "exit 1");
      writeStub(bin, "cargo", 'echo "bridge-cargo-selected" >&2\nexit 42');
      writeStub(bin, "rustc", `if [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo /nonexistent; exit 0; fi\nif [ "$1" = "--print" ] && [ "$2" = "target-libdir" ]; then echo "${targetLibDir}"; exit 0; fi\nexit 1`);
      const unconfiguredFallback = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(unconfiguredFallback.exitCode).toBe(42);
      expect(unconfiguredFallback.stderr.toString()).toContain("bridge-cargo-selected");

      // Unconfigured rustup with a missing target suggests installing a toolchain.
      writeStub(bin, "rustc", 'if [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo /nonexistent; exit 0; fi\nexit 1');
      const unconfiguredMissing = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(unconfiguredMissing.exitCode).not.toBe(0);
      expect(unconfiguredMissing.stderr.toString()).toContain("Rust target aarch64-apple-darwin is not installed. Install a Rust toolchain that includes aarch64-apple-darwin.");

      // Active rustup toolchain missing target suggests rustup target add, even if rustc has a target libdir.
      rmSync(join(bin, "rustc"));
      writeStub(toolchainBin, "cargo", 'echo "rustup-cargo-selected" >&2\nexit 42');
      writeStub(toolchainBin, "rustc", `if [ "$1" = "--print" ] && [ "$2" = "sysroot" ]; then echo /nonexistent; exit 0; fi\nif [ "$1" = "--print" ] && [ "$2" = "target-libdir" ]; then echo "${targetLibDir}"; exit 0; fi\nexit 1`);
      writeStub(bin, "rustup", `if [ "$1" = "which" ] && [ "$2" = "cargo" ]; then echo "${join(toolchainBin, "cargo")}"; exit 0; fi\nexit 1`);
      const rustupMissing = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(rustupMissing.exitCode).not.toBe(0);
      expect(rustupMissing.stderr.toString()).toContain("Rust target aarch64-apple-darwin is not installed. Run: rustup target add aarch64-apple-darwin");

      // rustc exists only beside `rustup which cargo`, proving PATH is prepended before checking rustc.
      writeStub(bin, "rustup", `if [ "$1" = "which" ] && [ "$2" = "cargo" ]; then echo "${join(toolchainBin, "cargo")}"; exit 0; fi\nif [ "$1" = "target" ] && [ "$2" = "list" ]; then echo "aarch64-apple-darwin"; exit 0; fi\nexit 1`);
      const toolchainOnlyRustc = Bun.spawnSync(["zsh", script], { env: baseEnv, stdout: "pipe", stderr: "pipe" });
      expect(toolchainOnlyRustc.exitCode).toBe(42);
      expect(toolchainOnlyRustc.stderr.toString()).toContain("rustup-cargo-selected");
    } finally { rmSync(dir, { recursive: true }); }
  }, { timeout: 30_000 });
});

// The real lipo and codesign calls can exceed Bun's default timeout on macOS runners.
test.skipIf(process.platform !== "darwin")("rejects an unsigned executable hidden from deep bundle verification", async () => {
  const dir = mkdtempSync(join(tmpdir(), "zshell-signature-test-"));
  try {
    const app = join(dir, "Fixture.app");
    mkdirSync(join(app, "Contents/MacOS"), { recursive: true });
    mkdirSync(join(app, "Contents/Resources"), { recursive: true });
    copyFileSync("/usr/bin/true", join(app, "Contents/MacOS/Fixture"));
    writeFileSync(join(app, "Contents/Info.plist"), `<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>sh.zshell.signature-test</string>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>`);
    const server = join(app, "Contents/Resources/zshell-server");
    const run = (args: string[]) => {
      const result = Bun.spawnSync(args, { stdout: "pipe", stderr: "pipe" });
      if (result.exitCode !== 0) throw new Error(result.stderr.toString());
    };
    run(["lipo", "/usr/bin/true", "-thin", "x86_64", "-output", server]);
    run(["codesign", "--remove-signature", server]);
    run(["codesign", "--force", "--deep", "--sign", "-", app]);
    run(["codesign", "--verify", "--deep", "--strict", "--all-architectures", app]);
    await expect(verifyCodeSignatures(app)).rejects.toThrow();
    run(["codesign", "--force", "--sign", "-", server]);
    run(["codesign", "--force", "--deep", "--sign", "-", app]);
    await verifyCodeSignatures(app);
  } finally { rmSync(dir, { recursive: true }); }
}, { timeout: 30_000 });

test.skipIf(process.platform !== "darwin")("unlockKeychain reads stdin without hanging or prompting on a controlling PTY", () => {
  const dir = mkdtempSync(join(tmpdir(), "zshell-keychain-pty-test-"));
  const keychain = join(dir, "test.keychain-db");
  const secret = randomBytes(16).toString("hex");
  const releaseModule = resolve(import.meta.dir, "release.ts");
  const runSecurity = (args: string[]) => Bun.spawnSync(["security", ...args], { stdout: "pipe", stderr: "pipe" });
  const runInPty = (password: string): { exitCode: number; timedOut: boolean; output: string } => {
    const result = Bun.spawnSync(["python3", "-B", "-c", `
import fcntl, json, os, pty, select, signal, subprocess, sys, termios, time

release_module, keychain, password, bun_bin = sys.argv[1:5]
master, slave = pty.openpty()
env = dict(os.environ)
env["TEST_RELEASE_MODULE"] = release_module
env["TEST_KEYCHAIN"] = keychain
env["TEST_PASSWORD"] = password

def attach_ctty():
    os.setsid()
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)

proc = subprocess.Popen(
    [
        bun_bin,
        "-e",
        (
            'const fs = await import("node:fs"); '
            'const tty = fs.openSync("/dev/tty", "r+"); fs.closeSync(tty); '
            'const { unlockKeychain } = await import(process.env.TEST_RELEASE_MODULE); '
            'const code = await unlockKeychain(process.env.TEST_KEYCHAIN, process.env.TEST_PASSWORD); '
            'process.exit(code);'
        ),
    ],
    stdin=slave,
    stdout=slave,
    stderr=slave,
    env=env,
    preexec_fn=attach_ctty,
    close_fds=True,
)
os.close(slave)

output = bytearray()
deadline = time.monotonic() + 10.0
timed_out = False
try:
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            timed_out = True
            try:
                os.killpg(proc.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            break
        rlist, _, _ = select.select([master], [], [], min(remaining, 0.2))
        if rlist:
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            output.extend(chunk)
        elif proc.poll() is not None:
            break
    exit_code = proc.wait(timeout=2)
finally:
    os.close(master)

print(json.dumps({
    "exitCode": exit_code,
    "timedOut": timed_out,
    "output": output.decode("utf-8", errors="replace"),
}))
`, releaseModule, keychain, password, process.execPath], { stdout: "pipe", stderr: "pipe" });
    if (result.exitCode !== 0) {
      throw new Error(result.stderr.toString() || result.stdout.toString());
    }
    return JSON.parse(result.stdout.toString()) as { exitCode: number; timedOut: boolean; output: string };
  };

  try {
    const created = runSecurity(["create-keychain", "-p", secret, keychain]);
    if (created.exitCode !== 0) throw new Error(created.stderr.toString() || "create-keychain failed");
    const locked = runSecurity(["lock-keychain", keychain]);
    if (locked.exitCode !== 0) throw new Error(locked.stderr.toString() || "lock-keychain failed");

    // Avoid calling `show-keychain-info` while locked because macOS launches a
    // SecurityAgent GUI prompt for `SecKeychainCopySettings`.
    const wrong = runInPty(`wrong-${secret}`);
    expect(wrong.timedOut).toBe(false);
    expect(wrong.exitCode).not.toBe(0);
    expect(wrong.output.toLowerCase()).not.toContain("password to unlock");

    const okWithoutNewline = runInPty(secret);
    expect(okWithoutNewline.timedOut).toBe(false);
    expect(okWithoutNewline.exitCode).toBe(0);
    expect(okWithoutNewline.output.toLowerCase()).not.toContain("password to unlock");
    expect(runSecurity(["show-keychain-info", keychain]).exitCode).toBe(0);

    expect(runSecurity(["lock-keychain", keychain]).exitCode).toBe(0);

    const okWithNewline = runInPty(`${secret}\n`);
    expect(okWithNewline.timedOut).toBe(false);
    expect(okWithNewline.exitCode).toBe(0);
    expect(okWithNewline.output.toLowerCase()).not.toContain("password to unlock");
    expect(runSecurity(["show-keychain-info", keychain]).exitCode).toBe(0);
  } finally {
    if (existsSync(keychain)) runSecurity(["delete-keychain", keychain]);
    rmSync(dir, { recursive: true, force: true });
  }
}, { timeout: 30_000 });
