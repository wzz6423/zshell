export type ReleaseInterval = {
  from: string
  to: string
  commits: number
  days: number
  contributors: string[]
}

const GITHUB_LOGIN_PATTERN = /^[A-Za-z0-9](?:[A-Za-z0-9-]{0,37}[A-Za-z0-9])?$/

export function normalizeVersion(version: string): string {
  return version.trim().replace(/^[vV]+/, '')
}

export function isValidGitHubLogin(login: string): boolean {
  return GITHUB_LOGIN_PATTERN.test(login)
}

export function intervalKey(from: string, to: string): string {
  return `${normalizeVersion(from)}->${normalizeVersion(to)}`
}

export function parseReleaseIntervals(raw: string): Map<string, ReleaseInterval> {
  const map = new Map<string, ReleaseInterval>()
  let parsed: unknown
  try {
    parsed = JSON.parse(raw)
  } catch {
    return map
  }
  if (
    typeof parsed !== 'object' ||
    parsed === null ||
    !('intervals' in parsed) ||
    !Array.isArray(parsed.intervals)
  ) {
    return map
  }

  for (const item of parsed.intervals) {
    if (typeof item !== 'object' || item === null) continue
    const record = item as Record<string, unknown>
    if (typeof record.from !== 'string' || typeof record.to !== 'string') continue
    const from = normalizeVersion(record.from)
    const to = normalizeVersion(record.to)
    if (!from || !to || from === to) continue
    if (
      typeof record.commits !== 'number' ||
      !Number.isInteger(record.commits) ||
      record.commits < 0
    ) {
      continue
    }
    if (
      typeof record.days !== 'number' ||
      !Number.isInteger(record.days) ||
      record.days < 0
    ) {
      continue
    }
    if (!Array.isArray(record.contributors)) continue

    const seenContributors = new Set<string>()
    const contributors: string[] = []
    for (const entry of record.contributors) {
      if (typeof entry !== 'string') continue
      const login = entry.trim().replace(/^@+/, '')
      if (!isValidGitHubLogin(login)) continue
      const lower = login.toLowerCase()
      if (seenContributors.has(lower)) continue
      seenContributors.add(lower)
      contributors.push(login)
    }

    const key = intervalKey(from, to)
    if (!map.has(key)) {
      map.set(key, {
        from,
        to,
        commits: record.commits,
        days: record.days,
        contributors,
      })
    }
  }

  return map
}

export function formatReleaseIntervalParts(interval: ReleaseInterval): {
  commits: string
  days: string
  contributorsLabel: string | null
  contributors: string[]
} {
  const commits = `${interval.commits} ${interval.commits === 1 ? 'commit' : 'commits'}`
  const days = `${interval.days} ${interval.days === 1 ? 'day' : 'days'}`
  const count = interval.contributors.length
  const contributorsLabel =
    count > 0 ? `${count} ${count === 1 ? 'contributor' : 'contributors'}` : null
  return {
    commits,
    days,
    contributorsLabel,
    contributors: interval.contributors,
  }
}

export function formatReleaseIntervalText(interval: ReleaseInterval): string {
  const { commits, days, contributorsLabel, contributors } =
    formatReleaseIntervalParts(interval)
  if (!contributorsLabel) return `${commits}, ${days}`
  const handles = contributors.map((login) => `@${login}`).join(', ')
  return `${commits}, ${days}, ${contributorsLabel} (${handles})`
}
