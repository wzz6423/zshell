import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  computeIntervalDays,
  extractChangelogVersions,
  extractGitHubLoginFromEmail,
  isBotContributor,
  isValidGitHubLogin,
  rankContributors,
  validateIntervalsDocument,
} from "./release-intervals";

describe("release intervals generator helpers", () => {
  test("extracts published versions in order and skips Unreleased", () => {
    const markdown = [
      "# Changelog",
      "",
      "## [Unreleased]",
      "- Upcoming item",
      "",
      "## [v0.1.24] - 2026-12-30",
      "### Added",
      "- Feature",
      "",
      "## [0.1.23]",
      "- Fix",
      "",
      "## [0.1.0]",
      "- Initial",
    ].join("\n");
    expect(extractChangelogVersions(markdown)).toEqual(["0.1.24", "0.1.23", "0.1.0"]);
  });

  test("rounds elapsed seconds to days and clamps sub-day or negative spans to 1", () => {
    const day = 86400;
    expect(computeIntervalDays(1000, 1000)).toBe(1);
    expect(computeIntervalDays(1000, 500)).toBe(1);
    expect(computeIntervalDays(0, Math.round(0.2 * day))).toBe(1);
    expect(computeIntervalDays(0, Math.round(1.24 * day))).toBe(1);
    expect(computeIntervalDays(0, Math.round(1.5 * day))).toBe(2);
    expect(computeIntervalDays(0, Math.round(13.74 * day))).toBe(14);
  });

  test("filters bots and extracts valid GitHub noreply logins", () => {
    expect(isBotContributor("dependabot[bot]", "Bot", "dependabot[bot]", "49699333+dependabot[bot]@users.noreply.github.com")).toBe(true);
    expect(isBotContributor("my-app", "Bot", "My App", "app@example.com")).toBe(true);
    expect(isBotContributor(null, null, "renovate[bot]", "renovate@example.com")).toBe(true);
    expect(isBotContributor(null, null, "Bot", "123+custom[bot]@users.noreply.github.com")).toBe(true);
    expect(isBotContributor("wzz6423", "User", "Ze_", "2705704576@qq.com")).toBe(false);

    expect(extractGitHubLoginFromEmail("123456+octo-cat@users.noreply.github.com")).toBe("octo-cat");
    expect(extractGitHubLoginFromEmail("alice@users.noreply.github.com")).toBe("alice");
    expect(extractGitHubLoginFromEmail("49699333+dependabot[bot]@users.noreply.github.com")).toBeNull();
    expect(extractGitHubLoginFromEmail("2705704576@qq.com")).toBeNull();
    expect(extractGitHubLoginFromEmail("-bad@users.noreply.github.com")).toBeNull();

    expect(isValidGitHubLogin("a")).toBe(true);
    expect(isValidGitHubLogin("wzz6423")).toBe(true);
    expect(isValidGitHubLogin("octo-cat-1")).toBe(true);
    expect(isValidGitHubLogin("-leading")).toBe(false);
    expect(isValidGitHubLogin("trailing-")).toBe(false);
    expect(isValidGitHubLogin("dependabot[bot]")).toBe(false);
    expect(isValidGitHubLogin("a".repeat(40))).toBe(false);
  });

  test("ranks contributors by commit count descending then lowercase login ascending", () => {
    const ranked = rankContributors([
      { login: "charlie" },
      { login: "Alice" },
      { login: "bob" },
      { login: "charlie" },
      { login: "dependabot[bot]" },
      { login: null },
      { login: "alice" },
      { login: "bob" },
      { login: "charlie" },
    ]);
    expect(ranked).toEqual(["charlie", "Alice", "bob"]);
  });

  test("validates schema, coverage, uniqueness, and bounds", () => {
    const valid = {
      intervals: [
        { from: "0.1.23", to: "0.1.24", commits: 79, days: 14, contributors: ["wzz6423"] },
        { from: "0.1.22", to: "0.1.23", commits: 12, days: 2, contributors: ["wzz6423"] },
      ],
    };
    expect(() => validateIntervalsDocument(valid, ["0.1.24", "0.1.23", "0.1.22"])).not.toThrow();

    expect(() => validateIntervalsDocument(valid, ["0.1.24", "0.1.23", "0.1.22", "0.1.21"])).toThrow("Missing release interval");
    expect(() => validateIntervalsDocument({ intervals: [{ from: "v0.1.23", to: "0.1.24", commits: 1, days: 1, contributors: [] }] }, ["0.1.24", "0.1.23"])).toThrow("invalid version bounds");
    expect(() => validateIntervalsDocument({ intervals: [{ from: "0.1.23", to: "0.1.24", commits: -1, days: 1, contributors: [] }] }, ["0.1.24", "0.1.23"])).toThrow("invalid commit count");
    expect(() => validateIntervalsDocument({ intervals: [{ from: "0.1.23", to: "0.1.24", commits: 1, days: 0, contributors: [] }] }, ["0.1.24", "0.1.23"])).toThrow("invalid day count");
    expect(() => validateIntervalsDocument({ intervals: [{ from: "0.1.23", to: "0.1.24", commits: 1, days: 1, contributors: ["@wzz6423"] }] }, ["0.1.24", "0.1.23"])).toThrow("invalid GitHub login");
    expect(() => validateIntervalsDocument({ intervals: [{ from: "0.1.23", to: "0.1.24", commits: 1, days: 1, contributors: ["Alice", "alice"] }] }, ["0.1.24", "0.1.23"])).toThrow("duplicate contributor");
    expect(() => validateIntervalsDocument({ intervals: [valid.intervals[0], valid.intervals[0]] }, ["0.1.24", "0.1.23"])).toThrow("Duplicate interval");
  });

  test("bundled ReleaseIntervals.json covers every consecutive release in CHANGELOG.md", () => {
    const repoRoot = resolve(import.meta.dir, "../..");
    const versions = extractChangelogVersions(readFileSync(resolve(repoRoot, "CHANGELOG.md"), "utf8"));
    const doc: unknown = JSON.parse(readFileSync(resolve(repoRoot, "mac/zshell/ReleaseIntervals.json"), "utf8"));
    expect(() => validateIntervalsDocument(doc, versions)).not.toThrow();
  });
});
