import { Fragment } from 'react'
import { createFileRoute } from '@tanstack/react-router'
import changelogSource from '../../../CHANGELOG.md?raw'
import releaseIntervalsSource from '../../../mac/zshell/ReleaseIntervals.json?raw'
import { SiteLayout } from '@/components/site-layout'
import { loadContributorCount } from '@/lib/contributors'
import {
  formatReleaseIntervalParts,
  intervalKey,
  parseReleaseIntervals,
  type ReleaseInterval,
} from '@/lib/release-intervals'

export const Route = createFileRoute('/changelog')({
  loader: () => loadContributorCount(),
  staleTime: Infinity,
  head: () => ({
    meta: [
      { title: 'Changelog — Zshell' },
      {
        name: 'description',
        content: 'The latest improvements, fixes, and new features in Zshell.',
      },
    ],
  }),
  component: Changelog,
})

type Release = {
  version: string
  notes: string[]
}

const RELEASE_LIMIT = 15

/**
 * CHANGELOG.md also powers Sparkle's in-app release notes. Reading that file at
 * build time keeps the website honest without introducing a second release log.
 */
function parseReleases(markdown: string): Release[] {
  const headings = Array.from(markdown.matchAll(/^## \[([^\]]+)\]\s*$/gm))

  return headings.map((heading, index) => {
    const bodyStart = (heading.index ?? 0) + heading[0].length
    const bodyEnd = headings[index + 1]?.index ?? markdown.length
    const notes: string[] = []

    for (const line of markdown.slice(bodyStart, bodyEnd).split('\n')) {
      if (line.startsWith('- ')) {
        notes.push(line.slice(2).trim())
      } else if (line.trim() && !line.startsWith('#') && notes.length > 0) {
        notes[notes.length - 1] += ` ${line.trim()}`
      }
    }

    return { version: heading[1], notes }
  })
}

const CHANGELOG = parseReleases(changelogSource)
const RELEASE_INTERVALS = parseReleaseIntervals(releaseIntervalsSource)
const UNRELEASED = CHANGELOG.find((entry) => entry.version.toLowerCase() === 'unreleased')
const ALL_RELEASES = CHANGELOG.filter((entry) => entry !== UNRELEASED)
const RELEASES = ALL_RELEASES.slice(0, RELEASE_LIMIT)
const HIDDEN_RELEASE_COUNT = ALL_RELEASES.length - RELEASES.length

function Changelog() {
  const latest = RELEASES[0]
  const contributorCount = Route.useLoaderData()

  return (
    <SiteLayout lang="en">
      <section className="flex flex-col gap-5">
        <div className="flex items-center gap-3 text-[12px] tracking-[0.08em] text-black uppercase dark:text-white">
          <span className="size-1.5 rounded-full bg-black shadow-[0_0_12px_rgba(0,0,0,0.5)] dark:bg-white dark:shadow-[0_0_12px_rgba(255,255,255,0.5)]" />
          Product updates
        </div>
        <div className="flex flex-col gap-3">
          <h2 className="font-sans text-[clamp(2.5rem,8vw,4.5rem)] leading-[0.95] font-semibold tracking-[-0.055em] text-foreground">
            Changelog
          </h2>
          <p className="max-w-[540px] text-muted-foreground">
            Upcoming changes and release notes for Zshell.
          </p>
        </div>
        <dl className="mt-3 grid grid-cols-3 divide-x divide-border rounded-xl border border-border bg-card/70">
          <Stat
            value={String(ALL_RELEASES.length).padStart(2, '0')}
            label="releases"
          />
          <Stat value={String(contributorCount)} label="contributors" />
          <Stat value={`v${latest?.version ?? '—'}`} label="latest" />
        </dl>
      </section>

      {UNRELEASED && UNRELEASED.notes.length > 0 && (
        <section id="unreleased" aria-labelledby="unreleased-title" className="scroll-mt-8 rounded-xl border border-border bg-card/60 px-5 py-5 sm:px-6">
          <header className="mb-4 border-b border-border pb-4">
            <h3 id="unreleased-title" className="text-[19px] font-semibold tracking-[-0.02em] text-foreground">
              Unreleased
            </h3>
            <p className="mt-1 text-sm text-muted-foreground">These changes are not in the current download.</p>
          </header>
          <ReleaseNotes notes={UNRELEASED.notes} />
        </section>
      )}

      {RELEASES.length === 0 ? (
        <p className="rounded-xl border border-border bg-card/60 px-5 py-6 text-center text-foreground/80">
          Zshell has not had a release yet. The first one shows up here.
        </p>
      ) : (
        <section
          aria-label={`The last ${RELEASES.length} Zshell releases`}
          className="relative ml-2 pl-7 before:absolute before:inset-y-0 before:left-0 before:w-px before:bg-[linear-gradient(to_bottom,var(--border)_0%,var(--border)_92%,transparent_100%)] sm:ml-3 sm:pl-10"
        >
          {RELEASES.map((release, index) => {
            const isLatest = index === 0
            const previousRelease = RELEASES[index + 1]
            const interval = previousRelease
              ? RELEASE_INTERVALS.get(intervalKey(previousRelease.version, release.version))
              : undefined

            return (
              <Fragment key={release.version}>
                <article
                  id={`v${release.version}`}
                  className={`group relative scroll-mt-8 ${interval ? 'pb-0' : 'pb-8 last:pb-0'}`}
                >
                  <span
                    aria-hidden
                    className={`absolute top-[17px] -left-[33px] size-2.5 rounded-full border-2 border-background sm:-left-[45px] ${
                      isLatest ? 'bg-black shadow-[0_0_14px_rgba(0,0,0,0.5)] dark:bg-white dark:shadow-[0_0_14px_rgba(255,255,255,0.5)]' : 'bg-border'
                    }`}
                  />
                  <div
                    className={`rounded-xl border bg-card/60 px-5 py-5 transition-colors sm:px-6 ${
                      isLatest
                        ? 'border-neutral-300 bg-neutral-50/50 dark:border-neutral-700 dark:bg-neutral-900/50'
                        : 'border-border hover:border-foreground/20'
                    }`}
                  >
                    <header className="mb-4 flex flex-wrap items-center justify-between gap-3 border-b border-border pb-4">
                      <a
                        href={`#v${release.version}`}
                        className="text-[19px] font-semibold tracking-[-0.02em] text-foreground transition-colors hover:text-black dark:hover:text-white"
                      >
                        v{release.version}
                      </a>
                      <div className="flex items-center gap-2 text-[11px] tracking-[0.06em] uppercase">
                        {isLatest && (
                          <span className="rounded-full border border-neutral-300 bg-neutral-100 px-2 py-0.5 text-black dark:border-neutral-700 dark:bg-neutral-800 dark:text-white">
                            Latest
                          </span>
                        )}
                        <span className="text-muted-foreground">
                          {String(index + 1).padStart(2, '0')}
                        </span>
                      </div>
                    </header>
                    <ReleaseNotes notes={release.notes} />
                  </div>
                </article>
                {interval && <ReleaseIntervalNote interval={interval} />}
              </Fragment>
            )
          })}

          {HIDDEN_RELEASE_COUNT > 0 && (
            <div className="pb-5 text-center">
              <p className="text-[12px] text-muted-foreground">
                …plus {HIDDEN_RELEASE_COUNT} earlier{' '}
                {HIDDEN_RELEASE_COUNT === 1 ? 'release' : 'releases'} not shown
                here.
              </p>
            </div>
          )}
        </section>
      )}
    </SiteLayout>
  )
}

function ReleaseIntervalNote({ interval }: { interval: ReleaseInterval }) {
  const { commits, days, contributorsLabel, contributors } =
    formatReleaseIntervalParts(interval)

  return (
    <div
      data-release-interval={`${interval.from}->${interval.to}`}
      className="relative py-4"
    >
      <span
        aria-hidden
        className="absolute top-[25px] -left-7 h-px w-4 bg-border sm:-left-10 sm:w-6"
      />
      <p className="min-w-0 break-words text-[12px] leading-relaxed text-muted-foreground tabular-nums">
        {`${commits}, ${days}`}
        {contributorsLabel && (
          <>
            {`, ${contributorsLabel} (`}
            {contributors.map((login, index) => (
              <Fragment key={login}>
                {index > 0 && ', '}
                <a
                  href={`https://github.com/${login}`}
                  target="_blank"
                  rel="noopener noreferrer"
                  className="text-foreground/80 underline-offset-2 transition-colors hover:text-foreground hover:underline"
                >
                  {`@${login}`}
                </a>
              </Fragment>
            ))}
            {')'}
          </>
        )}
      </p>
    </div>
  )
}

function ReleaseNotes({ notes }: { notes: string[] }) {
  return (
    <ul className="flex list-none flex-col gap-3 p-0">
      {notes.map((note) => (
        <li key={note} className="grid grid-cols-[12px_1fr] gap-2.5 text-foreground/90">
          <span aria-hidden className="pt-[1px] text-black dark:text-white">
            +
          </span>
          <span>{note}</span>
        </li>
      ))}
    </ul>
  )
}

function Stat({ value, label }: { value: string; label: string }) {
  return (
    <div className="flex min-w-0 flex-col gap-0.5 px-4 py-3.5 sm:px-5">
      <dt className="order-2 truncate text-[10px] tracking-[0.08em] text-muted-foreground uppercase">
        {label}
      </dt>
      <dd className="order-1 truncate text-[15px] text-foreground">{value}</dd>
    </div>
  )
}
