import { describe, expect, test } from 'bun:test'
import { existsSync, readFileSync } from 'node:fs'
import { createElement } from 'react'
import { renderToStaticMarkup } from 'react-dom/server'
import { DownloadSection } from '../src/components/home-page'
import { MinimalSection } from '../src/components/minimal-components'
import { docsLayoutOptions } from '../src/lib/docs-layout'
import enCopy from '../src/lib/home-copy/en'
import { homePath, i18n } from '../src/lib/i18n'
import type { Release } from '../src/lib/release'

const SAMPLE_RELEASE: Release = {
  version: '0.1.18',
  minSystem: '15.6',
  dmg: 'https://github.com/wzz6423/zshell/releases/download/v0.1.18/zshell-v0.1.18-macOS-universal.dmg',
  architecturePackages: true,
}

function escapeRegExp(value: string): string {
  return value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
}

function docsHashLinks(locale: string): Array<{ pathname: string; anchor: string; url: string }> {
  const links = docsLayoutOptions(locale).links ?? []
  const result: Array<{ pathname: string; anchor: string; url: string }> = []

  for (const item of links) {
    if (!('url' in item) || typeof item.url !== 'string') continue
    const hashIndex = item.url.indexOf('#')
    if (hashIndex === -1) continue
    result.push({
      pathname: item.url.slice(0, hashIndex),
      anchor: item.url.slice(hashIndex + 1),
      url: item.url,
    })
  }

  return result
}

function htmlFileForPath(pathname: string): string {
  const trimmed = pathname.replace(/^\/+|\/+$/g, '')
  return trimmed ? `${trimmed}/index.html` : 'index.html'
}

describe('docs navbar download anchor', () => {
  test('links to `${homePath(locale)}#download` across all 17 locales', () => {
    for (const locale of [...i18n.languages, 'zh-Hans']) {
      const hashLinks = docsHashLinks(locale)
      expect(hashLinks.length, locale).toBeGreaterThan(0)
      expect(
        hashLinks.some((link) => link.url === `${homePath(locale)}#download`),
        locale,
      ).toBe(true)
      for (const link of hashLinks) {
        expect(link.anchor.length, `${locale}: ${link.url}`).toBeGreaterThan(0)
      }
    }
  })

  test('MinimalSection forwards optional id to <section>', () => {
    const withId = renderToStaticMarkup(
      createElement(MinimalSection, { id: 'download', className: 'scroll-mt-16' }, 'content'),
    )
    expect(withId).toMatch(/<section\b[^>]*\bid="download"/)
    expect(withId).toContain('scroll-mt-16')

    const withoutId = renderToStaticMarkup(
      createElement(MinimalSection, null, 'content'),
    )
    expect(withoutId).toMatch(/^<section\b/)
    expect(withoutId).not.toMatch(/<section\b[^>]*\bid=/)
  })

  test('DownloadSection renders a #download section offset for the fixed header', () => {
    const html = renderToStaticMarkup(
      createElement(DownloadSection, { copy: enCopy, release: SAMPLE_RELEASE }),
    )
    const sectionTag = html.match(/<section\b[^>]*>/)?.[0]
    expect(sectionTag).toBeDefined()
    expect(sectionTag).toMatch(/\bid="download"/)
    expect(sectionTag).toMatch(/\bclass="[^"]*\bscroll-mt-16\b[^"]*"/)
  })
})

const distClientDir = new URL('../dist/client/', import.meta.url)
const hasBuiltClient = existsSync(distClientDir)

describe('prerendered landing page anchors', () => {
  test.skipIf(!hasBuiltClient)(
    'every hash anchor linked by docsLayoutOptions exists on its prerendered landing page',
    () => {
      for (const locale of i18n.languages) {
        const hashLinks = docsHashLinks(locale)
        expect(hashLinks.length, locale).toBeGreaterThan(0)

        for (const link of hashLinks) {
          const htmlFile = htmlFileForPath(link.pathname)
          const htmlPath = new URL(htmlFile, distClientDir)
          expect(existsSync(htmlPath), `${locale} -> ${htmlFile}`).toBe(true)

          const html = readFileSync(htmlPath, 'utf8')
          const anchorPattern = new RegExp(`\\bid=["']${escapeRegExp(link.anchor)}["']`)
          expect(html, `${locale} -> ${htmlFile} missing #${link.anchor}`).toMatch(anchorPattern)
        }
      }

      // Also verify explicit Chinese alias landing pages render the #download target.
      for (const htmlFile of ['index.html', 'zh/index.html', 'zh-Hans/index.html']) {
        const htmlPath = new URL(htmlFile, distClientDir)
        expect(existsSync(htmlPath), htmlFile).toBe(true)
        const html = readFileSync(htmlPath, 'utf8')
        const downloadSection = html.match(/<section\b[^>]*\bid=["']download["'][^>]*>/)?.[0]
        expect(downloadSection, `${htmlFile} missing <section id="download">`).toBeDefined()
        expect(downloadSection, `${htmlFile} missing scroll-mt-16`).toMatch(
          /\bclass=["'][^"']*\bscroll-mt-16\b[^"']*["']/,
        )
      }
    },
  )
})
