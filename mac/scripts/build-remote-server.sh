#!/bin/zsh
set -euo pipefail

ROOT_DIR="${SRCROOT}/.."
WORK_DIR="${TARGET_TEMP_DIR}/remote-server"
BUILD_DIR="${WORK_DIR}/source"
# Archives install the app outside BUILT_PRODUCTS_DIR; declare the real destination.
OUTPUT_DIR="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}"
OUTPUT="${OUTPUT_DIR}/zshell-server"
export CARGO_TARGET_DIR="${WORK_DIR}/target"

if ! command -v cargo >/dev/null 2>&1; then
  # Prepend from lowest to highest priority so ~/.cargo/bin wins over Homebrew and /usr/local/bin.
  for candidate in /usr/local/bin /opt/homebrew/bin "${HOME}/.cargo/bin"; do
    [[ -x "${candidate}/cargo" ]] && export PATH="${candidate}:${PATH}"
  done
fi
rustup_cargo=""
if command -v rustup >/dev/null 2>&1; then
  # Keep cargo and rustc on the same rustup toolchain; Homebrew can expose a
  # standalone compiler whose sysroot does not contain rustup's targets.
  rustup_cargo="$(rustup which cargo 2>/dev/null || true)"
  if [[ -x "${rustup_cargo}" ]]; then
    export PATH="$(dirname "${rustup_cargo}"):${PATH}"
  fi
fi
if ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo is required to bundle zshell-server." >&2
  exit 1
fi
if ! command -v rustc >/dev/null 2>&1; then
  echo "error: rustc is required to bundle zshell-server." >&2
  exit 1
fi

# rust-objcopy's rpath can miss the matching LLVM dylib in the sysroot.
rust_dylib_path="$(rustc --print sysroot)/lib:${DYLD_FALLBACK_LIBRARY_PATH-${HOME}/lib:/usr/local/lib:/usr/lib}"

rust_target_is_installed() {
  local target="$1"

  if [[ -x "${rustup_cargo}" ]]; then
    rustup target list --installed 2>/dev/null | grep -qx "${target}"
    return
  fi

  # Homebrew Rust does not ship rustup; its installed targets live under rustc's sysroot.
  local target_libdir
  target_libdir="$(rustc --print target-libdir --target "${target}" 2>/dev/null)" || return 1
  [[ -d "${target_libdir}" ]]
}

mkdir -p "${BUILD_DIR}/remote" "${BUILD_DIR}/mac/Vendor/alacritty-bridge" "${BUILD_DIR}/mac/zshell/ThirdPartyNotices" "${OUTPUT_DIR}"
# Compare contents so unchanged files keep their mtimes and Cargo stays incremental.
rsync -c "${ROOT_DIR}/remote/Cargo.toml" "${ROOT_DIR}/remote/Cargo.lock" "${ROOT_DIR}/remote/build.rs" "${BUILD_DIR}/remote/"
mkdir -p "${BUILD_DIR}/mac/zshell/ShellIntegration"
rsync -rlc --delete "${SRCROOT}/zshell/ShellIntegration/TerminalCompletions/" "${BUILD_DIR}/mac/zshell/ShellIntegration/TerminalCompletions/"
rsync -c "${SRCROOT}/Vendor/alacritty-bridge/Cargo.toml" "${SRCROOT}/Vendor/alacritty-bridge/Cargo.lock" "${BUILD_DIR}/mac/Vendor/alacritty-bridge/"
rsync -c "${SRCROOT}/zshell/ThirdPartyNotices/Kero.txt" "${BUILD_DIR}/mac/zshell/ThirdPartyNotices/"
mkdir -p "${BUILD_DIR}/mac/zshell/AgentIntegrations/opencode" "${BUILD_DIR}/mac/zshell/AgentIntegrations/pi"
rsync -c "${SRCROOT}/zshell/AgentIntegrations/opencode/zshell-agent-state.js" "${SRCROOT}/zshell/AgentIntegrations/opencode/zshell-conversation-tui.js" "${BUILD_DIR}/mac/zshell/AgentIntegrations/opencode/"
rsync -c "${SRCROOT}/zshell/AgentIntegrations/pi/zshell-agent-state.pi.txt" "${BUILD_DIR}/mac/zshell/AgentIntegrations/pi/"
rsync -rlc --delete "${ROOT_DIR}/remote/src/" "${BUILD_DIR}/remote/src/"
rsync -rlc --delete "${SRCROOT}/Vendor/alacritty-bridge/src/" "${BUILD_DIR}/mac/Vendor/alacritty-bridge/src/"

slices=()
for arch in ${=ARCHS}; do
  case "${arch}" in
    arm64) target="aarch64-apple-darwin" ;;
    x86_64) target="x86_64-apple-darwin" ;;
    *) echo "error: unsupported server architecture ${arch}" >&2; exit 1 ;;
  esac
  if ! rust_target_is_installed "${target}"; then
    if [[ -x "${rustup_cargo}" ]]; then
      hint="Run: rustup target add ${target}"
    else
      hint="Install a Rust toolchain that includes ${target}."
    fi
    echo "error: Rust target ${target} is not installed. ${hint}" >&2
    exit 1
  fi
  DYLD_FALLBACK_LIBRARY_PATH="${rust_dylib_path}" cargo build --release --locked --manifest-path "${BUILD_DIR}/remote/Cargo.toml" --target "${target}"
  slices+=("${CARGO_TARGET_DIR}/${target}/release/zshell-server")
done
if [[ ${#slices[@]} -eq 1 ]]; then cp "${slices[1]}" "${OUTPUT}"
else lipo -create "${slices[@]}" -output "${OUTPUT}"; fi
chmod 755 "${OUTPUT}"
if [[ "${CODE_SIGNING_ALLOWED:-NO}" = YES && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  /usr/bin/codesign --force --sign "${EXPANDED_CODE_SIGN_IDENTITY}" --options runtime "${OUTPUT}"
fi
