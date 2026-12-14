import { expect, test } from 'bun:test'
import { existsSync, readFileSync } from 'node:fs'

const changelogPage = new URL('../dist/client/changelog/index.html', import.meta.url)

test.skipIf(!existsSync(changelogPage))('separates upcoming changes from the published release timeline', () => {
  const source = readFileSync(new URL('../../CHANGELOG.md', import.meta.url), 'utf8')
  const html = readFileSync(changelogPage, 'utf8')
  const latestVersion = source.match(/^## \[(\d+\.\d+\.\d+)\]/m)?.[1]
  const latestArticle = `<article id="v${latestVersion}"`
  const latest = html.split(latestArticle)[1]?.split('</article>')[0]
  expect(latestVersion).toBeDefined()
  expect(latest).toContain('>Latest<')
  expect(html).not.toContain('id="vUnreleased"')

  const upcomingNotes = source.split(/^## /m).find((section) => section.startsWith('[Unreleased]'))
  const upcomingSection = '<section id="unreleased"'
  if (upcomingNotes && /^- /m.test(upcomingNotes)) {
    const upcoming = html.split(upcomingSection)[1]?.split('</section>')[0]
    expect(upcoming).toContain('These changes are not in the current download.')
    expect(upcoming).not.toContain('>Latest<')
    expect(html.indexOf(upcomingSection)).toBeLessThan(html.indexOf(latestArticle))
  } else {
    expect(html).not.toContain(upcomingSection)
  }
})
