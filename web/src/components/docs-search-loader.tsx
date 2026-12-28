import { lazy, useEffect, useState, type ComponentType } from 'react'
import type { SharedProps } from 'fumadocs-ui/contexts/search'

// Search and its tokenizer are loaded only when the reader opens the dialog.
const LazyDocsSearchDialog = lazy(() => import('@/components/docs-search'))

export function createLazySearchDialog(
  Dialog: ComponentType<SharedProps>,
): ComponentType<SharedProps> {
  return function DeferredSearchDialog(props: SharedProps) {
    const [hasOpened, setHasOpened] = useState(props.open)
    useEffect(() => {
      if (props.open) setHasOpened(true)
    }, [props.open])
    if (!hasOpened && !props.open) return null
    return <Dialog {...props} />
  }
}

export const DocsSearchLoader = createLazySearchDialog(LazyDocsSearchDialog)
