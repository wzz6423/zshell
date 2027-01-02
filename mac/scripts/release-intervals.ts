#!/usr/bin/env bun
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";

export type ReleaseInterval = {
  from: string;
  to: string;
  commits: number;
  days: number;
  contributors: string[];
};

export type ReleaseIntervalsDocument = {
  intervals: ReleaseInterval[];
};

type GitHubCommitAuthor = {
  login: string | null;
  type: string | null;
  name: string;
  email: string;
};

const GITHUB_LOGIN_PATTERN = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/;
const NOREPLY_EMAIL_PATTERN = /^(?:\d+\+)?([^@]+)@users\.noreply\.github\.com$/i;
const VERSION_HEADING_PATTERN = /^##\s+\[([^\]]+)\](?:\s|$)/;
const REPOSITORY = "wzz6423/zshell";

export function normalizeVersion(version: string): string {
  return version.trim().replace(/^[vV]+/, "");
}

/** Extract published level-2 `## [version]` headings in changelog order, skipping Unreleased. */
export function extractChangelogVersions(changelog: string): string[] {
  const versions: string[] = [];
  for (const line of changelog.split(/\r?\n/)) {
    const match = line.match(VERSION_HEADING_PATTERN);
    if (!match) continue;
    const raw = match[1]?.trim() ?? "";
    if (!raw || raw.toLowerCase() === "unreleased") continue;
    const normalized = normalizeVersion(raw);
    if (normalized) versions.push(normalized);
  }
  return versions;
}

/** Round elapsed UTC seconds to whole days, clamping sub-day or negative spans to 1 day. */
export function computeIntervalDays(fromTimestampSec: number, toTimestampSec: number): number {
  const elapsed = Math.max(0, toTimestampSec - fromTimestampSec);
  return Math.max(1, Math.round(elapsed / 86400));
}

export function isValidGitHubLogin(login: string): boolean {
  return GITHUB_LOGIN_PATTERN.test(login);
}

export function isBotContributor(
  login: string | null,
  type: string | null,
  name: string,
  email: string,
): boolean {
  if (type?.trim().toLowerCase() === "bot") return true;
  if (login?.trim().toLowerCase().endsWith("[bot]")) return true;
  if (name.trim().toLowerCase().endsWith("[bot]")) return true;
  if (email.trim().toLowerCase().includes("[bot]@")) return true;
  return false;
}

export function extractGitHubLoginFromEmail(email: string): string | null {
  const trimmed = email.trim();
  if (trimmed.toLowerCase().includes("[bot]@")) return null;
  const match = trimmed.match(NOREPLY_EMAIL_PATTERN);
  const candidate = match?.[1]?.trim() ?? "";
  if (!candidate || candidate.toLowerCase().endsWith("[bot]")) return null;
  return isValidGitHubLogin(candidate) ? candidate : null;
}

/** Rank unique valid logins by commit count descending, then lowercase login ascending. */
export function rankContributors(entries: ReadonlyArray<{ login: string | null }>): string[] {
  const counts = new Map<string, { login: string; count: number }>();
  for (const entry of entries) {
    const raw = entry.login?.trim() ?? "";
    if (!raw || !isValidGitHubLogin(raw)) continue;
    const key = raw.toLowerCase();
    const existing = counts.get(key);
    if (existing) {
      existing.count += 1;
    } else {
      counts.set(key, { login: raw, count: 1 });
    }
  }
  return [...counts.values()]
    .sort((a, b) => b.count - a.count || a.login.toLowerCase().localeCompare(b.login.toLowerCase()))
    .map((entry) => entry.login);
}

export function intervalKey(from: string, to: string): string {
  return `${normalizeVersion(from)}->${normalizeVersion(to)}`;
}

export function validateIntervalsDocument(doc: unknown, expectedVersions: readonly string[]): void {
  if (typeof doc !== "object" || doc === null || !("intervals" in doc)) {
    throw new Error("ReleaseIntervals.json must be an object with an 'intervals' array");
  }
  const { intervals } = doc as { intervals: unknown };
  if (!Array.isArray(intervals)) {
    throw new Error("ReleaseIntervals.json 'intervals' must be an array");
  }

  const seen = new Set<string>();
  for (let index = 0; index < intervals.length; index++) {
    const item = intervals[index];
    if (typeof item !== "object" || item === null) {
      throw new Error(`Interval at index ${index} must be an object`);
    }
    const record = item as Record<string, unknown>;
    if (typeof record.from !== "string" || typeof record.to !== "string") {
      throw new Error(`Interval at index ${index} must have string 'from' and 'to' fields`);
    }
    const from = normalizeVersion(record.from);
    const to = normalizeVersion(record.to);
    if (!from || !to || record.from !== from || record.to !== to || from === to) {
      throw new Error(`Interval at index ${index} has invalid version bounds (${record.from} -> ${record.to})`);
    }
    const key = intervalKey(from, to);
    if (seen.has(key)) {
      throw new Error(`Duplicate interval entry: ${key}`);
    }
    seen.add(key);

    if (typeof record.commits !== "number" || !Number.isInteger(record.commits) || record.commits < 0) {
      throw new Error(`Interval ${key} has invalid commit count: ${String(record.commits)}`);
    }
    if (typeof record.days !== "number" || !Number.isInteger(record.days) || record.days < 1) {
      throw new Error(`Interval ${key} has invalid day count: ${String(record.days)}`);
    }
    if (!Array.isArray(record.contributors)) {
      throw new Error(`Interval ${key} 'contributors' must be an array`);
    }
    const logins = new Set<string>();
    for (const contributor of record.contributors) {
      if (typeof contributor !== "string" || !isValidGitHubLogin(contributor)) {
        throw new Error(`Interval ${key} has invalid GitHub login: ${String(contributor)}`);
      }
      const lower = contributor.toLowerCase();
      if (logins.has(lower)) {
        throw new Error(`Interval ${key} has duplicate contributor: ${contributor}`);
      }
      logins.add(lower);
    }
  }

  for (let i = 0; i + 1 < expectedVersions.length; i++) {
    const newer = expectedVersions[i]!;
    const older = expectedVersions[i + 1]!;
    const key = intervalKey(older, newer);
    if (!seen.has(key)) {
      throw new Error(`Missing release interval for ${older} -> ${newer}`);
    }
  }
}

function runGit(args: string[], cwd: string): string | null {
  const result = Bun.spawnSync(["git", ...args], { cwd, stdout: "pipe", stderr: "pipe" });
  if (result.exitCode !== 0) return null;
  return result.stdout.toString("utf8").trim();
}

function resolveVersionRef(version: string, cwd: string, headVersion: string | null): string {
  const normalized = normalizeVersion(version);
  if (headVersion !== null && normalizeVersion(headVersion) === normalized) {
    return "HEAD";
  }
  const tagCommit = runGit(["rev-parse", "--verify", "--quiet", `refs/tags/v${normalized}^{commit}`], cwd);
  if (tagCommit) return tagCommit;
  if (normalized === "0.1.0") {
    const initialRelease = runGit(["log", "--grep=prepare zshell 0.1.0", "--format=%H", "-n", "1"], cwd);
    if (initialRelease) return initialRelease;
  }
  throw new Error(`Unable to resolve git commit for version ${normalized}`);
}

function loadGitHubCommitAuthors(): Map<string, GitHubCommitAuthor> | null {
  const result = Bun.spawnSync(
    [
      "gh",
      "api",
      "--paginate",
      `repos/${REPOSITORY}/commits?per_page=100`,
      "--jq",
      ".[] | [.sha, (.author.login // \"\"), (.author.type // \"\"), (.commit.author.name // \"\"), (.commit.author.email // \"\")] | @tsv",
    ],
    { stdout: "pipe", stderr: "pipe" },
  );
  if (result.exitCode !== 0) return null;
  const map = new Map<string, GitHubCommitAuthor>();
  const text = result.stdout.toString("utf8");
  for (const line of text.split(/\r?\n/)) {
    if (!line) continue;
    const [sha = "", login = "", type = "", name = "", email = ""] = line.split("\t");
    if (!sha) continue;
    map.set(sha, {
      login: login || null,
      type: type || null,
      name,
      email,
    });
  }
  return map;
}

function loadExistingIntervals(outputPath: string): Map<string, ReleaseInterval> {
  const map = new Map<string, ReleaseInterval>();
  if (!existsSync(outputPath)) return map;
  try {
    const parsed = JSON.parse(readFileSync(outputPath, "utf8")) as Partial<ReleaseIntervalsDocument>;
    if (!Array.isArray(parsed.intervals)) return map;
    for (const item of parsed.intervals) {
      if (item && typeof item.from === "string" && typeof item.to === "string") {
        map.set(intervalKey(item.from, item.to), item);
      }
    }
  } catch {
    return map;
  }
  return map;
}

function parseArgs(argv: string[]): {
  check: boolean;
  useGitHub: boolean;
  headVersion: string | null;
  outputPath: string;
} {
  let check = false;
  let useGitHub = true;
  let headVersion: string | null = null;
  let outputPath = resolve(import.meta.dir, "../zshell/ReleaseIntervals.json");

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    if (arg === "--check") {
      check = true;
    } else if (arg === "--no-github") {
      useGitHub = false;
    } else if (arg === "--head-version") {
      const next = argv[i + 1];
      if (!next) throw new Error("--head-version requires a version argument");
      headVersion = normalizeVersion(next);
      i += 1;
    } else if (arg === "--output") {
      const next = argv[i + 1];
      if (!next) throw new Error("--output requires a path argument");
      outputPath = resolve(next);
      i += 1;
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }

  return { check, useGitHub, headVersion, outputPath };
}

function main(): void {
  const args = parseArgs(process.argv.slice(2));
  const repoRoot = resolve(import.meta.dir, "../..");
  const changelog = readFileSync(resolve(repoRoot, "CHANGELOG.md"), "utf8");
  const versions = extractChangelogVersions(changelog);
  if (versions.length < 2) {
    throw new Error("CHANGELOG.md must contain at least two published versions");
  }

  if (args.check) {
    const doc: unknown = JSON.parse(readFileSync(args.outputPath, "utf8"));
    validateIntervalsDocument(doc, versions);
    console.log(`Validated ${versions.length - 1} release intervals in ${args.outputPath}`);
    return;
  }

  const existing = loadExistingIntervals(args.outputPath);
  const githubAuthors = args.useGitHub ? loadGitHubCommitAuthors() : null;
  if (args.useGitHub && !githubAuthors) {
    console.warn("Warning: gh api unavailable; falling back to noreply emails and existing ReleaseIntervals.json entries.");
  }

  const intervals: ReleaseInterval[] = [];
  for (let i = 0; i + 1 < versions.length; i++) {
    const newer = versions[i]!;
    const older = versions[i + 1]!;
    const fromRef = resolveVersionRef(older, repoRoot, args.headVersion);
    const toRef = resolveVersionRef(newer, repoRoot, args.headVersion);

    const commitsOutput = runGit(["rev-list", "--count", `${fromRef}..${toRef}`], repoRoot);
    const fromTsOutput = runGit(["log", "-1", "--format=%ct", fromRef], repoRoot);
    const toTsOutput = runGit(["log", "-1", "--format=%ct", toRef], repoRoot);
    const logOutput = runGit(["log", "--format=%H%x09%an%x09%ae", `${fromRef}..${toRef}`], repoRoot);
    if (commitsOutput === null || fromTsOutput === null || toTsOutput === null || logOutput === null) {
      throw new Error(`Failed to read git history for ${older}..${newer}`);
    }

    const commits = Number(commitsOutput);
    const days = computeIntervalDays(Number(fromTsOutput), Number(toTsOutput));
    const contributorEntries: Array<{ login: string | null }> = [];
    for (const line of logOutput.split(/\r?\n/)) {
      if (!line) continue;
      const [sha = "", name = "", email = ""] = line.split("\t");
      const ghAuthor = githubAuthors?.get(sha);
      if (ghAuthor) {
        if (isBotContributor(ghAuthor.login, ghAuthor.type, ghAuthor.name || name, ghAuthor.email || email)) {
          continue;
        }
        contributorEntries.push({
          login: ghAuthor.login ?? extractGitHubLoginFromEmail(ghAuthor.email || email),
        });
      } else {
        if (isBotContributor(null, null, name, email)) continue;
        contributorEntries.push({ login: extractGitHubLoginFromEmail(email) });
      }
    }

    let contributors = rankContributors(contributorEntries);
    if (contributors.length === 0 && !githubAuthors) {
      const fallback = existing.get(intervalKey(older, newer));
      if (fallback && fallback.contributors.length > 0) {
        contributors = fallback.contributors;
      }
    }

    intervals.push({
      from: older,
      to: newer,
      commits,
      days,
      contributors,
    });
  }

  const document: ReleaseIntervalsDocument = { intervals };
  validateIntervalsDocument(document, versions);
  mkdirSync(dirname(args.outputPath), { recursive: true });
  writeFileSync(args.outputPath, `${JSON.stringify(document, null, 2)}\n`, "utf8");
  console.log(`Wrote ${intervals.length} release intervals to ${args.outputPath}`);
}

if (import.meta.main) {
  main();
}
