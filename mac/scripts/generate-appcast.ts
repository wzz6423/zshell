#!/usr/bin/env bun
//
// Generate/refresh the Sparkle appcast for a directory of update archives.
//
// Usage:
//   bun scripts/generate-appcast.ts <updates-dir>
//
// <updates-dir> holds the packaged archives (e.g. zshell-1.1.zip) plus any older
// archives so Sparkle can build deltas. appcast.xml is written into that dir.
//
// The private signing key is read from your login keychain (see RELEASING.md).
// Env overrides:
//   SPARKLE_BIN          dir containing the Sparkle tools (generate_appcast)
//   SPARKLE_KEY_ACCOUNT  keychain account for the private EdDSA key
//   SPARKLE_ED_KEY_FILE  private EdDSA key file for non-interactive/ad-hoc releases
//   DOWNLOAD_URL_PREFIX  base URL for <enclosure> links (default: the updates release)
import { $ } from "bun";
import { existsSync } from "node:fs";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { die, UPDATE_URL_PREFIX } from "./lib";

const SPARKLE_KEY_ACCOUNT = process.env.SPARKLE_KEY_ACCOUNT ?? "zshell-update-ed25519";
const SPARKLE_ED_KEY_FILE = process.env.SPARKLE_ED_KEY_FILE;

const VENDORED_GENERATE_APPCAST = resolve(
  import.meta.dir,
  "../Vendor/Sparkle/bin/generate_appcast",
);

/** Locate Sparkle's `generate_appcast`: SPARKLE_BIN, then PATH, then the
 *  vendored Sparkle tools, then the copy Swift Package Manager caches under
 *  DerivedData. */
export async function findGenerateAppcast(): Promise<string | null> {
  const fromEnv = process.env.SPARKLE_BIN;
  if (fromEnv && existsSync(join(fromEnv, "generate_appcast"))) {
    return join(fromEnv, "generate_appcast");
  }

  const onPath = Bun.which("generate_appcast");
  if (onPath) return onPath;

  if (existsSync(VENDORED_GENERATE_APPCAST)) return VENDORED_GENERATE_APPCAST;

  const derived = join(homedir(), "Library/Developer/Xcode/DerivedData");
  if (existsSync(derived)) {
    const pattern = "*/artifacts/*/Sparkle/bin/generate_appcast";
    try {
      const out = await $`find ${derived} -path ${pattern} -type f`.text();
      const hit = out.split("\n").filter(Boolean)[0];
      if (hit) return hit;
    } catch {
      // no match / not searchable — fall through
    }
  }
  return null;
}

/** Sign the archives in `updatesDir` and (re)write appcast.xml. */
export async function generateAppcast(
  updatesDir: string,
  downloadUrlPrefix: string,
): Promise<void> {
  const gen = await findGenerateAppcast();
  if (!gen) {
    die(
      "generate_appcast not found. Set SPARKLE_BIN to the Sparkle tools 'bin' " +
        "dir, or download it from https://github.com/sparkle-project/Sparkle/releases",
    );
  }
  console.log(`Using: ${gen}`);
  // Same prefix for both: archives and the zshell-<version>.md release notes are
  // served from the same origin. The notes prefix makes generate_appcast emit
  // <sparkle:releaseNotesLink> for any notes file matching an archive name.
  const keyArguments = SPARKLE_ED_KEY_FILE
    ? ["--ed-key-file", SPARKLE_ED_KEY_FILE]
    : ["--account", SPARKLE_KEY_ACCOUNT];
  await $`${gen} ${keyArguments} --download-url-prefix ${downloadUrlPrefix} --release-notes-url-prefix ${downloadUrlPrefix} ${updatesDir}`;
  console.log(`Wrote ${join(updatesDir, "appcast.xml")}`);
}

if (import.meta.main) {
  const updatesDir = process.argv[2];
  if (!updatesDir) die("usage: bun scripts/generate-appcast.ts <updates-dir>");
  await generateAppcast(updatesDir, UPDATE_URL_PREFIX);
}
