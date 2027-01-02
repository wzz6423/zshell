import { notFound } from '@tanstack/react-router'
import { createIsomorphicFn } from '@tanstack/react-start'
import type { SerializedPageTree } from 'fumadocs-core/source/client'
import type { DocsIndex } from '@/lib/docs-index'
import { withBase } from '@/lib/utils'
import { pageHead } from '@/lib/page-head'
import { isLanguage, language } from '@/lib/i18n'

/** What a docs route hands its component. */
export type DocsPageData = {
  path: string
  pageTree: SerializedPageTree
  contentLanguage: string
  head: ReturnType<typeof pageHead>
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
}

function isValidDocsIndex(value: unknown): value is DocsIndex {
  if (!isRecord(value)) return false
  return isRecord(value.pages) && isRecord(value.pageTree)
}

/**
 * One request per language for the whole session: every page in a language
 * shares its index, and the first page of all was prerendered with the index
 * already embedded.
 */
export function createClientDocsIndexCache(
  load: (lang: string) => Promise<unknown> = (lang) =>
    fetch(withBase(`/api/docs/${lang}`)).then((res) => {
      if (!res.ok) throw notFound()
      return res.json()
    }),
): (lang: string) => Promise<DocsIndex> {
  const inFlight = new Map<string, Promise<DocsIndex>>()

  return (lang: string) => {
    let pending = inFlight.get(lang)
    if (!pending) {
      pending = Promise.resolve()
        .then(() => load(lang))
        .then((data) => {
          if (!isValidDocsIndex(data)) {
            throw new Error(`Invalid docs index payload for language "${lang}"`)
          }
          return data
        })
        .catch((error: unknown) => {
          // A failed or malformed fetch must not poison the language for the rest of the session.
          if (inFlight.get(lang) === pending) inFlight.delete(lang)
          throw error
        })
      inFlight.set(lang, pending)
    }
    return pending
  }
}

const fetchDocsIndex = createClientDocsIndexCache()

/** Resolves one own docs entry from an index, rejecting prototype keys and malformed entries. */
export function resolveDocsPage(
  index: DocsIndex,
  lang: string,
  slug: string,
): DocsPageData {
  if (!Object.hasOwn(index.pages, slug)) throw notFound()
  const page = index.pages[slug]
  if (
    !isRecord(page) ||
    typeof page.path !== 'string' ||
    typeof page.title !== 'string'
  ) {
    throw notFound()
  }

  return {
    path: page.path,
    pageTree: index.pageTree,
    contentLanguage: page.contentLanguage,
    head: pageHead(lang, `${page.title} — Zshell`, page.description, slug),
  }
}

/**
 * The index is read straight from the MDX collection while rendering, and from
 * the static JSON that same render produced once the browser takes over. The
 * compiler keeps each half out of the other's bundle.
 */
const docsIndex = createIsomorphicFn()
  .server(async (lang: string) => {
    // Load the MDX collection lazily so non-Vite callers (such as Bun tests)
    // do not evaluate `.source/server.ts`'s `import.meta.glob` at import time.
    const { buildDocsIndex } = await import('@/lib/docs-index')
    return buildDocsIndex(lang)
  })
  .client((lang: string) => fetchDocsIndex(lang))

/** Resolves one docs page. The browser fetches the compiled MDX for `path` itself. */
export async function loadDocsPage({
  slug,
  lang,
}: {
  slug: string
  lang: string
}): Promise<DocsPageData> {
  if (!isLanguage(lang)) throw notFound()
  lang = language(lang)
  const index = await docsIndex(lang)
  return resolveDocsPage(index, lang, slug)
}
