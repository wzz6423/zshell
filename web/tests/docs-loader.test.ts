import { describe, expect, test } from 'bun:test'
import { isNotFound } from '@tanstack/react-router'
import type { DocsIndex } from '../src/lib/docs-index'
import {
  createClientDocsIndexCache,
  resolveDocsPage,
} from '../src/lib/docs-loader'
import { pageHead } from '../src/lib/page-head'

const validIndex: DocsIndex = {
  pageTree: { $id: 'root', name: 'Docs', children: [] } as DocsIndex['pageTree'],
  pages: {
    'getting-started': {
      path: 'getting-started.mdx',
      title: 'Getting Started',
      contentLanguage: 'en',
      description: 'Install and launch Zshell.',
    },
  },
}

function expectNotFound(fn: () => unknown) {
  try {
    fn()
  } catch (error) {
    expect(isNotFound(error)).toBe(true)
    return
  }
  throw new Error('Expected notFound() to be thrown')
}

describe('resolveDocsPage', () => {
  test('throws notFound for prototype keys', () => {
    for (const slug of [
      'constructor',
      'toString',
      'valueOf',
      'hasOwnProperty',
      '__proto__',
    ]) {
      expectNotFound(() => resolveDocsPage(validIndex, 'en', slug))
    }
  })

  test('throws notFound for own entries with missing or non-string path or title', () => {
    const malformedEntries: unknown[] = [
      null,
      'not-an-object',
      [],
      { title: 'Missing path', contentLanguage: 'en' },
      { path: 123, title: 'Numeric path', contentLanguage: 'en' },
      { path: 'valid.mdx', contentLanguage: 'en' },
      { path: 'valid.mdx', title: 42, contentLanguage: 'en' },
    ]

    for (const entry of malformedEntries) {
      const index = {
        pageTree: validIndex.pageTree,
        pages: { broken: entry },
      } as unknown as DocsIndex
      expectNotFound(() => resolveDocsPage(index, 'en', 'broken'))
    }
  })

  test('resolves a valid own slug with page metadata and head', () => {
    expect(resolveDocsPage(validIndex, 'en', 'getting-started')).toEqual({
      path: 'getting-started.mdx',
      pageTree: validIndex.pageTree,
      contentLanguage: 'en',
      head: pageHead(
        'en',
        'Getting Started — Zshell',
        'Install and launch Zshell.',
        'getting-started',
      ),
    })
  })
})

describe('createClientDocsIndexCache', () => {
  test('rejects and evicts malformed payloads, then caches a subsequent valid index', async () => {
    const malformedPayloads: unknown[] = [
      null,
      {},
      { pages: [] },
      { pages: {}, pageTree: null },
    ]
    const queue: unknown[] = [...malformedPayloads, validIndex]
    const calls: string[] = []
    const getIndex = createClientDocsIndexCache(async (lang) => {
      calls.push(lang)
      return queue.shift()
    })

    for (let i = 0; i < malformedPayloads.length; i += 1) {
      await expect(getIndex('en')).rejects.toThrow()
    }

    await expect(getIndex('en')).resolves.toEqual(validIndex)
    await expect(getIndex('en')).resolves.toEqual(validIndex)
    expect(calls).toEqual(['en', 'en', 'en', 'en', 'en'])
  })

  test('coalesces concurrent requests for the same locale', async () => {
    let calls = 0
    let resolveLoad!: (value: unknown) => void
    const getIndex = createClientDocsIndexCache(() => {
      calls += 1
      return new Promise((resolve) => {
        resolveLoad = resolve
      })
    })

    const first = getIndex('zh')
    const second = getIndex('zh')
    expect(second).toBe(first)
    await Promise.resolve()
    expect(calls).toBe(1)

    resolveLoad(validIndex)
    await expect(first).resolves.toEqual(validIndex)
    await expect(second).resolves.toEqual(validIndex)
    expect(calls).toBe(1)
  })
})
