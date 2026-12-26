# Browser and automation fixes

See [browser, agent and automation features](../features/remote-and-integrations.md) for the related project boundaries.

## Browser Find and snapshots

| Symptom | Resolution | Source |
| --- | --- | --- |
| Invoking Find again from the field, address bar or page could advance the match or replace a pending result. | [Refocus the open Find bar](../../mac/zshell/BrowserFind.swift) without repeating the search. If WebKit clears the selection when the page loses focus, restore the range so Next and Previous continue from the current match. | [d03e6bc](https://github.com/wzz6423/zshell/commit/d03e6bc02aa54fa4e89ba7ad8615e1047985ca5a), [ebc075c](https://github.com/wzz6423/zshell/commit/ebc075ccc7bd87fb7837f4223386bb36807d81b8), [Find regression](../../mac/tests/test_browser_find.py) |
| Browser automation snapshots missed editing hosts declared with empty or `plaintext-only` `contenteditable` attributes. | Use WebKit's computed editability and include a visible editable element when its parent is not editable. Do not add descendants solely because they inherit editability. | [bb66d21](https://github.com/wzz6423/zshell/commit/bb66d212dc14ad0d83ebb83e56270ed8c3a8c5e7); [WebKit snapshot checks](../../mac/tests/test_browser_automation.py) |

## Browser connections and data transfer

| Symptom | Resolution | Source |
| --- | --- | --- |
| Disconnecting a remote project or closing its last browser could leave accepted relay sockets open. | Track accepted clients and upstream connections, cancel both on relay shutdown, and reject connections whose accept callbacks arrive after closure. | [1485728](https://github.com/wzz6423/zshell/commit/14857282878ccb1cbb8d3e759593b04350a886ad) |
| Short socket writes could truncate browser terminal pastes, and a stalled mux could delay browser control traffic. | Complete partial sends on a bounded, ordered input queue per stream. Pin in-flight writes to their original socket and cancel pending writes on close so control traffic stays responsive. | [2b38488](https://github.com/wzz6423/zshell/commit/2b38488c11eb169e4985e382e98d231b86a02961) |
| Browser tabs buffered entire favicon responses before applying the size limit. | Enforce the 2 MiB cap at response headers and while receiving decoded data. Cancel rejected or superseded downloads without changing redirect routing or TLS validation. | [7798e1e](https://github.com/wzz6423/zshell/commit/7798e1e2093b5f121b2f73a630ff3545eafeaadb) |
| Stopping or restarting browser access during startup could install a refresh timer on a stopped server or shut down a replacement start, and session list changes re-entered `refresh()` once per change. | Guard listener `.ready`, `.failed`, timer setup, and `catch` cleanup with a `startGeneration` token bumped on start and shutdown, cancel `refreshTimer` on replacement and `deinit`, and split session serialization/delivery from triggering `refresh()`. | [BrowserAccessServer](../../mac/zshell/BrowserAccessServer.swift), [browser access lifecycle tests](../../mac/tests/test_browser_access_lifecycle.py), [browser guide](../../web/content/docs/browser.mdx); [PR #462](https://github.com/wzz6423/zshell/pull/462) |

## Automation ownership, subscriptions, and agent state

| Symptom | Resolution | Source |
| --- | --- | --- |
| Preparing a review snapshot could leave an agent prompt targeting a pane that had moved or a session that had been replaced. | Revalidate caller and project scope, pane, session, agent identity, and readiness after snapshot preparation. Reject stale targets before writing input and describe current ownership on success. | [e9d190d](https://github.com/wzz6423/zshell/commit/e9d190d6c693e17b955847e50a5b1aa6d81df49e) |
| Disconnected event subscriptions could retain slots indefinitely, eventually preventing new subscriptions. | Check connection state after registration and reclaim any closed entry. Keep the connection check outside the server lock to preserve lock ordering. | [1df2877](https://github.com/wzz6423/zshell/commit/1df287715f154d1fbea41dd5b7ad0cf697b29d7d) |
| Interrupted Claude turns could stay marked working when no Stop hook arrived. | Confirm the interrupt against the same foreground owner and a stable restored prompt on both local backends and in the remote daemon. Settle the parent without changing child states or recording a completion. Codex's native interrupt also aborts review. | [39dd3c2](https://github.com/wzz6423/zshell/commit/39dd3c2d935be43e33d0a8f710331a8221b23871); [interrupt surface checks](../../mac/tests/test_agent_interrupt_surfaces.py) |
| Probing every terminal on each monitor tick could delay menu and input handling with many sessions open. | Resolve terminal focus once per tick and refresh at most four sessions, with the focused session first and background sessions rotating fairly. | [e12adf5](https://github.com/wzz6423/zshell/commit/e12adf5880b8f7123e0678bb7556814f98c742b3) |
