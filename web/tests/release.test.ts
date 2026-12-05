import { afterEach, describe, expect, test } from 'bun:test'
import {
  GITHUB_URL,
  GITEE_URL,
  fetchLatestRelease,
} from '../src/lib/release'

const originalFetch = globalThis.fetch
const expectedFallback = {
  version: '0.1.20',
  minSystem: '15.6',
  dmg: `${GITHUB_URL}/releases/download/v0.1.20/zshell-v0.1.20-macOS-universal.dmg`,
  architecturePackages: true,
}

function item({
  version,
  build,
  minSystem,
  enclosure,
}: {
  version: string
  build: string
  minSystem?: string
  enclosure?: string
}) {
  return `<item>
    <sparkle:shortVersionString>${version}</sparkle:shortVersionString>
    <sparkle:version>${build}</sparkle:version>
    ${minSystem ? `<sparkle:minimumSystemVersion>${minSystem}</sparkle:minimumSystemVersion>` : ''}
    ${enclosure ? `<enclosure url="${enclosure}" />` : ''}
  </item>`
}

function mockFetch(responses: Array<() => Promise<Response>>) {
  const requested: string[] = []
  globalThis.fetch = (async (input: RequestInfo | URL) => {
    requested.push(String(input))
    const response = responses.shift()
    if (!response) throw new Error('Unexpected appcast request')
    return response()
  }) as typeof fetch
  return requested
}

afterEach(() => {
  globalThis.fetch = originalFetch
})

describe('fetchLatestRelease', () => {
  test('selects the highest numeric build when the appcast is out of order', async () => {
    const requested = mockFetch([
      async () =>
        new Response(
          `<rss>${item({ version: '2.0.0', build: '40' })}${item({ version: '1.9.0', build: '41' })}</rss>`,
        ),
    ])

    await expect(fetchLatestRelease()).resolves.toMatchObject({
      version: '1.9.0',
      minSystem: expectedFallback.minSystem,
    })
    expect(requested).toEqual([
      `${GITEE_URL}/releases/download/update-release/appcast.xml`,
    ])
  })

  test('skips non-numeric builds without hiding a valid release', async () => {
    mockFetch([
      async () =>
        new Response(
          `<rss>${item({ version: '99.0.0', build: 'not-a-number' })}${item({ version: '1.2.3', build: '42' })}</rss>`,
        ),
    ])

    await expect(fetchLatestRelease()).resolves.toMatchObject({ version: '1.2.3' })
  })

  test('uses architecture-specific package metadata for the universal DMG', async () => {
    mockFetch([
      async () =>
        new Response(
          `<rss>${item({
            version: '1.2.3',
            build: '42',
            minSystem: '14.4',
            enclosure: `${GITEE_URL}/releases/download/v1.2.3/zshell-v1.2.3-macOS-universal.zip`,
          })}</rss>`,
        ),
    ])

    await expect(fetchLatestRelease()).resolves.toEqual({
      version: '1.2.3',
      minSystem: '14.4',
      dmg: `${GITHUB_URL}/releases/download/v1.2.3/zshell-v1.2.3-macOS-universal.dmg`,
      architecturePackages: true,
    })
  })

  test('uses the legacy package URL when the enclosure is not a universal ZIP', async () => {
    mockFetch([
      async () =>
        new Response(
          `<rss>${item({
            version: '1.2.3',
            build: '42',
            enclosure: `${GITHUB_URL}/releases/download/v1.2.3/zshell-1.2.3.dmg`,
          })}</rss>`,
        ),
    ])

    await expect(fetchLatestRelease()).resolves.toEqual({
      version: '1.2.3',
      minSystem: expectedFallback.minSystem,
      dmg: `${GITHUB_URL}/releases/download/v1.2.3/zshell-1.2.3.dmg`,
      architecturePackages: false,
    })
  })

  test('falls through an invalid mirror and returns the fallback when all mirrors fail', async () => {
    const requested = mockFetch([
      async () => new Response('<rss><broken>'),
      async () => new Response(`<rss>${item({ version: '3.0.0', build: '60' })}</rss>`),
    ])

    await expect(fetchLatestRelease()).resolves.toMatchObject({ version: '3.0.0' })
    expect(requested).toEqual([
      `${GITEE_URL}/releases/download/update-release/appcast.xml`,
      `${GITHUB_URL}/releases/latest/download/appcast.xml`,
    ])

    mockFetch([
      async () => {
        throw new Error('offline')
      },
      async () => new Response('unavailable', { status: 503 }),
    ])
    await expect(fetchLatestRelease()).resolves.toEqual(expectedFallback)
  })
})
