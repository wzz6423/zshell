import { describe, expect, test } from 'bun:test'
import { readFileSync } from 'node:fs'
import {
  formatReleaseIntervalParts,
  formatReleaseIntervalText,
  intervalKey,
  parseReleaseIntervals,
} from '../src/lib/release-intervals'

describe('release intervals parsing and formatting', () => {
  test('parses valid entries, normalizes versions, strips leading @, filters invalid logins, and deduplicates', () => {
    const raw = JSON.stringify({
      intervals: [
        {
          from: 'v0.1.23',
          to: 'V0.1.24',
          commits: 79,
          days: 14,
          contributors: [' @wzz6423 ', 'WZZ6423', 'dependabot[bot]', '-bad', 'octo-cat'],
        },
        { from: '0.1.23', to: '0.1.24', commits: 1, days: 1, contributors: ['ignored'] },
        { from: '0.1.22', to: '0.1.23', commits: -1, days: 2, contributors: ['wzz6423'] },
        { from: '0.1.21', to: '0.1.22', commits: 52, days: 1, contributors: [] },
      ],
    })
    const parsed = parseReleaseIntervals(raw)
    expect(parsed.size).toBe(2)
    expect(parsed.get(intervalKey('0.1.23', '0.1.24'))).toEqual({
      from: '0.1.23',
      to: '0.1.24',
      commits: 79,
      days: 14,
      contributors: ['wzz6423', 'octo-cat'],
    })
    expect(parsed.get(intervalKey('0.1.21', '0.1.22'))).toEqual({
      from: '0.1.21',
      to: '0.1.22',
      commits: 52,
      days: 1,
      contributors: [],
    })
    expect(parseReleaseIntervals('invalid').size).toBe(0)
    expect(parseReleaseIntervals('{}').size).toBe(0)
  })

  test('formats singular, plural, and empty contributor summaries', () => {
    expect(
      formatReleaseIntervalText({
        from: '0.1.2',
        to: '0.1.3',
        commits: 1,
        days: 1,
        contributors: ['alice'],
      }),
    ).toBe('1 commit, 1 day, 1 contributor (@alice)')
    expect(
      formatReleaseIntervalText({
        from: '0.1.23',
        to: '0.1.24',
        commits: 79,
        days: 14,
        contributors: ['wzz6423', 'octo-cat'],
      }),
    ).toBe('79 commits, 14 days, 2 contributors (@wzz6423, @octo-cat)')
    expect(
      formatReleaseIntervalParts({
        from: '0.1.21',
        to: '0.1.22',
        commits: 52,
        days: 1,
        contributors: [],
      }),
    ).toEqual({
      commits: '52 commits',
      days: '1 day',
      contributorsLabel: null,
      contributors: [],
    })
    expect(
      formatReleaseIntervalText({
        from: '0.1.21',
        to: '0.1.22',
        commits: 52,
        days: 1,
        contributors: [],
      }),
    ).toBe('52 commits, 1 day')
  })

  test('shared ReleaseIntervals.json covers every consecutive release in CHANGELOG.md', () => {
    const changelog = readFileSync(new URL('../../CHANGELOG.md', import.meta.url), 'utf8')
    const versions = Array.from(changelog.matchAll(/^## \[([^\]]+)\](?:\s|$)/gm))
      .map((match) => match[1]?.trim().replace(/^[vV]+/, '') ?? '')
      .filter((version) => version && version.toLowerCase() !== 'unreleased')
    const intervalsRaw = readFileSync(
      new URL('../../mac/zshell/ReleaseIntervals.json', import.meta.url),
      'utf8',
    )
    const intervals = parseReleaseIntervals(intervalsRaw)
    expect(versions.length).toBeGreaterThanOrEqual(2)
    for (let i = 0; i + 1 < versions.length; i++) {
      expect(intervals.has(intervalKey(versions[i + 1]!, versions[i]!))).toBe(true)
    }
  })
})
