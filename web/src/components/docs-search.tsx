import { useCallback, useEffect, useRef, useState } from 'react'
import { experimental_useSearch } from 'fumadocs-core/search/client'
import { searchStatic } from 'fumadocs-core/search/client/orama-static'
import { useI18n } from 'fumadocs-ui/contexts/i18n'
import type { SharedProps } from 'fumadocs-ui/contexts/search'
import {
  SearchDialog,
  SearchDialogClose,
  SearchDialogContent,
  SearchDialogHeader,
  SearchDialogIcon,
  SearchDialogInput,
  SearchDialogList,
  SearchDialogOverlay,
} from 'fumadocs-ui/components/dialog/search'
import { uiCopy } from '@/lib/ui-copy'
import { DEFAULT_LANGUAGE, language } from '@/lib/i18n'
import { withBase } from '@/lib/utils'

export function shouldRetrySearchOnReopen(
  wasOpen: boolean,
  isOpen: boolean,
  error: unknown,
): boolean {
  return isOpen && !wasOpen && Boolean(error)
}

export function DocsSearchResults({
  error,
  isLoading,
  copy,
  onRetry,
}: {
  error: unknown
  isLoading: boolean
  copy: Pick<ReturnType<typeof uiCopy>, 'searchError' | 'retry'>
  onRetry: () => void
}) {
  if (error && !isLoading) {
    // Keep id="fd-search-list" present so SearchDialogInput's aria-controls never dangles.
    return (
      <div id="fd-search-list" className="flex items-center justify-between gap-3 p-4 text-sm">
        <p role="alert">{copy.searchError}</p>
        <button
          type="button"
          onClick={onRetry}
          className="shrink-0 rounded-md border border-border px-3 py-1.5 text-sm font-medium text-foreground transition-colors hover:bg-muted"
        >
          {copy.retry}
        </button>
      </div>
    )
  }

  return <SearchDialogList />
}

/**
 * Docs search. Each language has a static index the browser downloads once and
 * queries locally — see `src/routes/api/search.ts` for how it is built.
 *
 * The engine's default tokenizer is multilingual, so a Chinese query is split
 * the same way here as the index was built there — nothing has to be kept in
 * sync by hand, and a tokenizer never has to survive the index's trip through
 * JSON.
 */
export default function DocsSearchDialog(props: SharedProps) {
  const { locale } = useI18n()
  const lang = language(locale)
  const copy = uiCopy(lang)
  const from = withBase(lang === DEFAULT_LANGUAGE ? '/api/search' : `/api/search-index/${lang}`)
  const [retryAttempt, setRetryAttempt] = useState(0)
  const run = useCallback(
    (text: string) => {
      // retryAttempt is part of the callback identity so experimental_useSearch re-runs on retry.
      void retryAttempt
      return searchStatic({ from, locale: lang }, text)
    },
    [from, lang, retryAttempt],
  )
  const query = experimental_useSearch(run)
  const retry = useCallback(() => {
    setRetryAttempt((attempt) => attempt + 1)
  }, [])
  const wasOpenRef = useRef(props.open)

  useEffect(() => {
    const reopened = shouldRetrySearchOnReopen(wasOpenRef.current, props.open, query.error)
    wasOpenRef.current = props.open
    if (reopened) retry()
  }, [props.open, query.error, retry])

  return (
    <SearchDialog
      {...query}
      {...props}
      error={query.isLoading ? undefined : query.error}
    >
      <SearchDialogOverlay />
      <SearchDialogContent>
        <SearchDialogHeader>
          <SearchDialogIcon />
          <SearchDialogInput />
          <SearchDialogClose />
        </SearchDialogHeader>
        <DocsSearchResults
          error={query.error}
          isLoading={query.isLoading}
          copy={copy}
          onRetry={retry}
        />
      </SearchDialogContent>
    </SearchDialog>
  )
}
