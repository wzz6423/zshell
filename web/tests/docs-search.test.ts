import { afterEach, describe, expect, test } from 'bun:test'
import { existsSync, readFileSync, readdirSync } from 'node:fs'
import { createElement, isValidElement, type ReactElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { FrameworkProvider } from 'fumadocs-core/framework'
import { searchStatic, type StaticOptions } from 'fumadocs-core/search/client/orama-static'
import { createSearchAPI } from 'fumadocs-core/search/server'
import { SearchDialog } from 'fumadocs-ui/components/dialog/search'
import DocsSearchDialog, {
  DocsSearchResults,
  shouldRetrySearchOnReopen,
} from '../src/components/docs-search'
import { DocsSearchLoader, createLazySearchDialog } from '../src/components/docs-search-loader'
import { docsLayoutOptions } from '../src/lib/docs-layout'
import { uiCopy } from '../src/lib/ui-copy'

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

test('DocsSearchLoader does not render the lazy dialog before the first open', () => {
  const html = renderToStaticMarkup(
    createElement(DocsSearchLoader, { open: false, onOpenChange() {} }),
  )
  expect(html).toBe('')

  let mounts = 0
  const Deferred = createLazySearchDialog((props) => {
    mounts += 1
    return createElement('div', { 'data-open': String(props.open) })
  })
  expect(renderToStaticMarkup(createElement(Deferred, { open: false, onOpenChange() {} }))).toBe('')
  expect(mounts).toBe(0)
  expect(renderToStaticMarkup(createElement(Deferred, { open: true, onOpenChange() {} }))).toBe(
    '<div data-open="true"></div>',
  )
  expect(mounts).toBe(1)
})

describe('DocsSearchResults recovery UI', () => {
  function renderResults({
    error,
    isLoading,
    lang,
    onRetry = () => {},
  }: {
    error: unknown
    isLoading: boolean
    lang: string
    onRetry?: () => void
  }) {
    return renderToStaticMarkup(
      createElement(FrameworkProvider, {
        usePathname: () => `/${lang}/docs`,
        useParams: () => ({}),
        useRouter: () => ({ push() {}, refresh() {} }),
        children: createElement(
          SearchDialog,
          {
            open: true,
            onOpenChange() {},
            search: 'terminal',
            onSearchChange() {},
            isLoading,
            error: isLoading ? undefined : error,
          },
          createElement(DocsSearchResults, {
            error,
            isLoading,
            copy: uiCopy(lang),
            onRetry,
          }),
        ),
      }),
    )
  }

  test('renders a localized retry button, alert, and fd-search-list target on error', () => {
    for (const lang of ['en', 'zh']) {
      const copy = uiCopy(lang)
      const html = renderResults({
        error: new Error('offline'),
        isLoading: false,
        lang,
      })
      expect(html, lang).toContain('id="fd-search-list"')
      expect(html, lang).toContain('role="alert"')
      expect(html, lang).toContain(copy.searchError)
      expect(html, lang).toContain('type="button"')
      expect(html, lang).toContain(copy.retry)
    }

    let retried = 0
    const onRetry = () => {
      retried += 1
    }
    const tree = DocsSearchResults({
      error: new Error('offline'),
      isLoading: false,
      copy: uiCopy('en'),
      onRetry,
    })
    expect(isValidElement(tree)).toBe(true)
    const children = (tree as ReactElement<{ id?: string; children?: ReactElement<{ type?: string; onClick?: () => void }>[] }>).props
    expect(children.id).toBe('fd-search-list')
    const button = children.children?.[1]
    expect(button?.props.type).toBe('button')
    button?.props.onClick?.()
    expect(retried).toBe(1)
  })

  test('clears role="alert" and keeps fd-search-list while retrying', () => {
    const html = renderResults({
      error: new Error('offline'),
      isLoading: true,
      lang: 'en',
    })
    expect(html).toContain('id="fd-search-list"')
    expect(html).not.toContain('role="alert"')
    expect(html).not.toContain('Search failed')
  })

  test('retries only when reopening after an error', () => {
    const error = new Error('offline')
    expect(shouldRetrySearchOnReopen(false, true, error)).toBe(true)
    expect(shouldRetrySearchOnReopen(false, true, undefined)).toBe(false)
    expect(shouldRetrySearchOnReopen(true, true, error)).toBe(false)
    expect(shouldRetrySearchOnReopen(true, false, error)).toBe(false)
    expect(shouldRetrySearchOnReopen(false, false, error)).toBe(false)
  })
})

const distClientDir = new URL('../dist/client/', import.meta.url)
const hasBuiltClient = existsSync(distClientDir)

describe('client entry bundle', () => {
  test.skipIf(!hasBuiltClient)(
    'excludes Three.js WebGL renderer code from the entry chunk',
    () => {
      const assetsDir = new URL('assets/', distClientDir)
      const entryChunks = readdirSync(assetsDir).filter((name) =>
        /^index-.*\.js$/.test(name),
      )
      expect(entryChunks.length).toBeGreaterThan(0)
      for (const file of entryChunks) {
        const content = readFileSync(new URL(file, assetsDir), 'utf8')
        expect(content, file).not.toContain('WebGLRenderer')
        expect(content, file).not.toContain('PerspectiveCamera')
        expect(content, file).not.toContain('BufferGeometry')
      }
    },
  )

  test('does not declare unused Three.js dependencies or keep three-intro-animation.tsx', () => {
    const pkg = JSON.parse(
      readFileSync(new URL('../package.json', import.meta.url), 'utf8'),
    ) as {
      dependencies?: Record<string, string>
      devDependencies?: Record<string, string>
    }
    const removed = ['three', '@types/three', '@react-three/drei', '@react-three/fiber']
    for (const name of removed) {
      expect(pkg.dependencies?.[name], `dependencies.${name}`).toBeUndefined()
      expect(pkg.devDependencies?.[name], `devDependencies.${name}`).toBeUndefined()
    }
    expect(
      existsSync(new URL('../src/components/three-intro-animation.tsx', import.meta.url)),
    ).toBe(false)
  })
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
