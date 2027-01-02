import { afterEach, describe, expect, test } from 'bun:test'
import {
  GITHUB_URL,
  GITEE_URL,
  createClientReleaseCache,
  createServerReleaseCache,
  fetchClientRelease,
  fetchLatestRelease,
  type Release,
} from '../src/lib/release'

const originalFetch = globalThis.fetch
const expectedFallback = {
  version: '0.1.24',
  minSystem: '15.6',
  dmg: `${GITHUB_URL}/releases/download/v0.1.24/zshell-v0.1.24-macOS-universal.dmg`,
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

describe('fetchClientRelease', () => {
  const validRelease: Release = {
    version: '1.4.0',
    minSystem: '15.6',
    dmg: `${GITHUB_URL}/releases/download/v1.4.0/zshell-v1.4.0-macOS-universal.dmg`,
    architecturePackages: true,
  }

  test('returns a validated release payload', async () => {
    const requested = mockFetch([async () => Response.json(validRelease)])
    let errors = 0

    await expect(
      fetchClientRelease('/zshell/api/release', () => {
        errors += 1
      }),
    ).resolves.toEqual(validRelease)
    expect(requested).toEqual(['/zshell/api/release'])
    expect(errors).toBe(0)
  })

  test('rejects non-2xx JSON, invalid schemas, malformed JSON, and network errors', async () => {
    let errors = 0
    const onError = () => {
      errors += 1
    }

    mockFetch([async () => Response.json(validRelease, { status: 503 })])
    await expect(
      fetchClientRelease('/zshell/api/release', onError),
    ).resolves.toEqual(expectedFallback)

    mockFetch([async () => new Response('not-json', { status: 200 })])
    await expect(
      fetchClientRelease('/zshell/api/release', onError),
    ).resolves.toEqual(expectedFallback)

    const invalidPayloads: unknown[] = [
      null,
      'release',
      {},
      { ...validRelease, version: '' },
      { ...validRelease, version: '   ' },
      { ...validRelease, minSystem: 15.6 },
      { ...validRelease, dmg: '' },
      { ...validRelease, architecturePackages: 'true' },
    ]
    for (const payload of invalidPayloads) {
      mockFetch([async () => Response.json(payload)])
      await expect(
        fetchClientRelease('/zshell/api/release', onError),
      ).resolves.toEqual(expectedFallback)
    }

    mockFetch([
      async () => {
        throw new TypeError('offline')
      },
    ])
    await expect(
      fetchClientRelease('/zshell/api/release', onError),
    ).resolves.toEqual(expectedFallback)

    expect(errors).toBe(invalidPayloads.length + 3)
  })

  test('retries after failure and caches a valid release', async () => {
    const requested = mockFetch([
      async () => Response.json(validRelease, { status: 503 }),
      async () => Response.json({ version: 'bad' }),
      async () => {
        throw new TypeError('offline')
      },
      async () => Response.json(validRelease),
    ])
    const load = createClientReleaseCache((onError) =>
      fetchClientRelease('/zshell/api/release', onError),
    )

    await expect(load()).resolves.toEqual(expectedFallback)
    await expect(load()).resolves.toEqual(expectedFallback)
    await expect(load()).resolves.toEqual(expectedFallback)
    await expect(load()).resolves.toEqual(validRelease)
    await expect(load()).resolves.toEqual(validRelease)
    expect(requested).toEqual([
      '/zshell/api/release',
      '/zshell/api/release',
      '/zshell/api/release',
      '/zshell/api/release',
    ])
  })

  test('shares in-flight loads and prevents a stale onError from evicting a newer request', async () => {
    const calls: Array<{
      onError: () => void
      resolve: (release: Release) => void
    }> = []
    const load = createClientReleaseCache(
      (onError) =>
        new Promise<Release>((resolve) => {
          calls.push({ onError, resolve })
        }),
    )

    const first = load()
    const firstDuplicate = load()
    expect(firstDuplicate).toBe(first)
    await Promise.resolve()
    expect(calls).toHaveLength(1)

    // Evict the first entry, then start a second request before the stale error fires again.
    calls[0].onError()
    const second = load()
    await Promise.resolve()
    expect(calls).toHaveLength(2)

    calls[0].onError()
    const third = load()
    expect(third).toBe(second)
    await Promise.resolve()
    expect(calls).toHaveLength(2)

    calls[0].resolve(expectedFallback)
    calls[1].resolve(validRelease)
    await expect(first).resolves.toEqual(expectedFallback)
    await expect(second).resolves.toEqual(validRelease)
    await expect(third).resolves.toEqual(validRelease)
  })
})

describe('createServerReleaseCache', () => {
  const validRelease: Release = {
    version: '1.4.0',
    minSystem: '15.6',
    dmg: `${GITHUB_URL}/releases/download/v1.4.0/zshell-v1.4.0-macOS-universal.dmg`,
    architecturePackages: true,
  }

  test('coalesces 20 concurrent and sequential calls into one load', async () => {
    let calls = 0
    let resolveLoad!: (release: Release) => void
    const load = createServerReleaseCache(() => {
      calls += 1
      return new Promise<Release>((resolve) => {
        resolveLoad = resolve
      })
    })

    const concurrent = Array.from({ length: 10 }, () => load())
    for (const pending of concurrent) {
      expect(pending).toBe(concurrent[0])
    }
    await Promise.resolve()
    expect(calls).toBe(1)

    resolveLoad(validRelease)
    const concurrentResults = await Promise.all(concurrent)
    const sequentialResults = await Promise.all(
      Array.from({ length: 10 }, () => load()),
    )
    expect(calls).toBe(1)
    for (const result of [...concurrentResults, ...sequentialResults]) {
      expect(result).toBe(validRelease)
    }
  })

  test('keeps a resolved fallback cached instead of retrying on every route', async () => {
    let calls = 0
    const load = createServerReleaseCache(async () => {
      calls += 1
      return expectedFallback
    })

    const results = await Promise.all(Array.from({ length: 20 }, () => load()))
    expect(calls).toBe(1)
    for (const result of results) {
      expect(result).toBe(expectedFallback)
    }
  })

  test('evicts the cached promise on unexpected rejection and retries cleanly', async () => {
    let calls = 0
    const load = createServerReleaseCache(async () => {
      calls += 1
      if (calls === 1) throw new Error('unexpected failure')
      return validRelease
    })

    const first = load()
    const duplicate = load()
    expect(duplicate).toBe(first)
    await expect(first).rejects.toThrow('unexpected failure')
    await expect(duplicate).rejects.toThrow('unexpected failure')
    await expect(load()).resolves.toBe(validRelease)
    await expect(load()).resolves.toBe(validRelease)
    expect(calls).toBe(2)
  })
})
