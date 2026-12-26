import { afterEach, describe, expect, test } from 'bun:test'
import { createElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { FrameworkProvider } from 'fumadocs-core/framework'
import { searchStatic, type StaticOptions } from 'fumadocs-core/search/client/orama-static'
import { createSearchAPI } from 'fumadocs-core/search/server'
import DocsSearchDialog from '../src/components/docs-search'
import { docsLayoutOptions } from '../src/lib/docs-layout'

const originalFetch = globalThis.fetch

afterEach(() => {
  globalThis.fetch = originalFetch
})

// Exercise the same cached lookup as useStaticSearch without mounting a browser.
function staticClient(options: StaticOptions) {
  return { search: (query: string) => searchStatic(options, query) }
}

function searchIndex(locale: string) {
  return createSearchAPI('advanced', {
    localeFilter: true,
    indexes: [{
      id: `${locale}-terminal`,
      title: 'Terminal',
      url: `/${locale}/docs/terminal`,
      locale,
      structuredData: {
        headings: [],
        contents: [{ heading: undefined, content: 'Terminal keyboard shortcuts' }],
      },
    }],
  }).staticGET()
}

function mockFetch(handler: (url: string) => Promise<Response>) {
  const requested: string[] = []
  globalThis.fetch = (async (input: RequestInfo | URL) => {
    const url = String(input)
    requested.push(url)
    return handler(url)
  }) as typeof fetch
  return requested
}

test('the docs dialog renders without loading an index or duplicating the sidebar language switcher', () => {
  const requested = mockFetch(async () => searchIndex('en'))
  const html = renderToStaticMarkup(createElement(FrameworkProvider, {
    usePathname: () => '/en/docs',
    useParams: () => ({}),
    useRouter: () => ({ push() {}, refresh() {} }),
    children: createElement(DocsSearchDialog, { open: false, onOpenChange() {} }),
  }))
  expect(html).not.toContain('role="alert"')
  expect(requested).toEqual([])
  expect(docsLayoutOptions('en').slots?.languageSelect).toBe(false)
})

describe('docs static search index cache', () => {
  for (const failure of ['HTTP 503', 'network error', 'invalid JSON']) {
    test(`retries after ${failure} and reuses the successful index`, async () => {
      const from = `/search-retry/${encodeURIComponent(failure)}/en`
      let firstRequest = true
      const requested = mockFetch(async () => {
        if (firstRequest) {
          firstRequest = false
          if (failure === 'network error') throw new TypeError('offline')
          if (failure === 'invalid JSON') return new Response('not-json')
          return new Response('temporarily unavailable', { status: 503 })
        }
        return searchIndex('en')
      })

      const client = staticClient({ locale: 'en', from })
      await expect(client.search('terminal')).rejects.toThrow()
      expect(requested).toEqual([from])

      const recovered = await client.search('keyboard')
      expect(recovered).toContainEqual(expect.objectContaining({ url: '/en/docs/terminal' }))
      expect(requested).toEqual([from, from])

      const reopened = staticClient({ locale: 'en', from })
      expect(await reopened.search('terminal')).toContainEqual(
        expect.objectContaining({ url: '/en/docs/terminal' }),
      )
      expect(requested).toEqual([from, from])
    })
  }

  test('reports each failed request without retrying automatically', async () => {
    const from = '/search-retry/unavailable/en'
    const requested = mockFetch(async () => new Response('unavailable', { status: 503 }))
    const client = staticClient({ locale: 'en', from })

    await expect(client.search('terminal')).rejects.toThrow()
    expect(requested).toEqual([from])
    await expect(client.search('keyboard')).rejects.toThrow()
    expect(requested).toEqual([from, from])
  })

  test('shares an in-flight request between concurrent searches', async () => {
    const from = '/search-retry/concurrent/en'
    let releaseRequest!: (response: Response) => void
    const response = new Promise<Response>((resolve) => { releaseRequest = resolve })
    const requested = mockFetch(() => response)
    const client = staticClient({ locale: 'en', from })

    const terminal = client.search('terminal')
    const keyboard = staticClient({ locale: 'en', from }).search('keyboard')
    expect(requested).toEqual([from])
    releaseRequest(await searchIndex('en'))

    for (const results of await Promise.all([terminal, keyboard])) {
      expect(results).toContainEqual(expect.objectContaining({ url: '/en/docs/terminal' }))
    }
    expect(requested).toEqual([from])
  })

  test('a failed language does not evict another language or mix its results', async () => {
    const englishUrl = '/search-retry/locales/en'
    const chineseUrl = '/search-retry/locales/zh'
    let englishFailed = false
    const requested = mockFetch(async (url) => {
      if (url === englishUrl && !englishFailed) {
        englishFailed = true
        return new Response('temporarily unavailable', { status: 503 })
      }
      return searchIndex(url === englishUrl ? 'en' : 'zh')
    })
    const english = staticClient({ locale: 'en', from: englishUrl })
    const chinese = staticClient({ locale: 'zh', from: chineseUrl })

    const chineseResults = await chinese.search('terminal')
    expect(chineseResults.length).toBeGreaterThan(0)
    expect(chineseResults.every((result) => result.url === '/zh/docs/terminal')).toBe(true)
    await expect(english.search('terminal')).rejects.toThrow()
    expect(await chinese.search('terminal')).toEqual(chineseResults)

    const englishResults = await english.search('terminal')
    expect(englishResults.length).toBeGreaterThan(0)
    expect(englishResults.every((result) => result.url === '/en/docs/terminal')).toBe(true)
    expect(await chinese.search('terminal')).toEqual(chineseResults)
    expect(requested).toEqual([chineseUrl, englishUrl, englishUrl])
  })
})
