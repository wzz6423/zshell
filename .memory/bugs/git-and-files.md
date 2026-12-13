# Git and Files Fixes

See the [feature index](../features/files-and-git.md) for current workflows. The fixes below include test-fixture regressions.

## Git status and process execution

| Symptom | Resolution | Source |
| --- | --- | --- |
| Untracked line counting could stall or report partial totals when a file changed during a Git refresh. | Open without blocking or following a replacement symlink. Validate the descriptor as a regular file, read at most its checked size within the byte budget, and discard the count on cancellation, short reads, errors, or changed metadata. | [e0e3ad7](https://github.com/wzz6423/zshell/commit/e0e3ad7f36a324b49441d96ca9d8287e931834d4) |
| A leading Unicode combining mark could hide changed paths or ignored decorations, omit line totals, or break default-branch and PR identity. | Split porcelain v2 records and match or strip path and ref prefixes by Unicode scalar so the mark cannot change the interpretation of a separator. | [5a70033](https://github.com/wzz6423/zshell/commit/5a70033ff2cd094360adcf71355a3bfcb610ffbf) |
| Git requests could remain blocked past timeout or cancellation when a helper kept an inherited pipe open after Git exited. | Give Git its own process group and poll nonblocking pipes against a monotonic deadline. On interruption, terminate that group, bound pipe shutdown, and reap the child. Route status commands through the same runner. | [6f3702c](https://github.com/wzz6423/zshell/commit/6f3702c344a2eccabf6969040ba7fad5e838a29a) |
| Git refresh could crash when porcelain v2 reported a path as both staged for deletion and untracked. | Keep the first status record per path and resolve any remaining duplicate decoration keys the same way. | [2dc743c](https://github.com/wzz6423/zshell/commit/2dc743c37bcc7a5293feba1ac730c899faf406af) |

Regression tests cover [Git status snapshots](../../mac/tests/test_git_status_snapshot.py), [Git process deadlines](../../mac/tests/test_git_command_runner.py).

## Branches, worktrees, and pull requests

| Symptom | Resolution | Source |
| --- | --- | --- |
| Disabling **Create Branch** also prevented confirmation dialogs for unrelated destructive Git actions. | Remove the branch-creation setting from the shared confirmation guard. Keep each action's own enablement, repository checks, busy and remote restrictions, and explicit confirmation. | [ea57ff1](https://github.com/wzz6423/zshell/commit/ea57ff14263511e7191564eece7ec811f933a6a4) |
| Unrelated Git metadata writes made PR status flicker. Delayed open callbacks could clear fresher results. Tracking icons, labels, and counts were vertically misaligned. | Coalesce and throttle metadata probes, reopen replaced HEAD/config watches, and retain visible state during background lookups. Ignore stale open callbacks and vertically center the tracking elements at their fitted heights. | [d7ae706](https://github.com/wzz6423/zshell/commit/d7ae7066576b7c0c29a165e123aa47e358a1b8c4) |
| A tag with the same name as a branch could turn the shortened branch name into `heads/feature`, breaking worktree filtering, branch actions, or PR lookup. | Enumerate local branches by stripping `refs/heads/`. Read full symbolic refs for HEAD and remote HEAD, removing only their expected namespaces. | [42842f1](https://github.com/wzz6423/zshell/commit/42842f127620fa05c1baf024faa25c94e1e194e2) |
| Opening one file's PR review failed when discussions on other files used up the 500-thread limit. | Apply thread, comment, and body-byte quotas only to the selected file. Keep paginating within the existing request and time budgets. | [3a8e92e](https://github.com/wzz6423/zshell/commit/3a8e92e10761e1e939ecd5673ac67e55329696bd) |
| Confirmed deletion of an unmerged local branch still failed with "not fully merged", and a stash alone did not preserve that branch's commits. | Save the branch tip under a unique `refs/zshell/deleted-branches/` ref and stash local changes, including untracked files, before force-deleting. Abort on backup or stash failure and detach HEAD when deleting the current branch. | [36bf13d](https://github.com/wzz6423/zshell/commit/36bf13d6cfc262040b3b93d0e0fbf9983fafff06) |
| Long worktree lists could expand the application window. | Put the rows in a vertical scroll view and cap the expanded Git sidebar worktree section at 160 points. | [5cd65fe](https://github.com/wzz6423/zshell/commit/5cd65feb2023e5c2f20624b3ac106e92a5dadc7e) |

Regression tests cover [branch deletion](../../mac/tests/test_git_branch_deletion.py), [PR status](../../mac/tests/test_project_pr_status.py), [PR review loading](../../mac/tests/test_project_pr_reviews.py).

## Commit history and Git panel controls

| Symptom | Resolution | Source |
| --- | --- | --- |
| **Copy Relative Path** was unavailable on a focused history file without a selected working-tree change. | Validate and route the command through the focused history row before requiring a working-tree selection. | [ed03471](https://github.com/wzz6423/zshell/commit/ed03471d5a8400eca77af26a69d1245822c18a1c) |
| The **Sync Changes** icon sat at the far left, away from the centered label and commit counts. | Reuse the fitted AppKit button cell to center the icon and label together, including counts, without shrinking the clickable area. | [393bc35](https://github.com/wzz6423/zshell/commit/393bc3577f08b9f27bf1762899ec8fc8ff0fa314) |
| Expanding a commit with many changed paths could create an unbounded number of native rows. | Retain the first 200 changed-file records and continue parsing the rest so later commits stay aligned. Show one localized, noninteractive row with the omitted count. | [31df0a3](https://github.com/wzz6423/zshell/commit/31df0a3a75264255865fb39b086ca861a0230471) |
| Commit history dropped entries or truncated paths when a filename, subject, or author name contained U+001E or U+001F. | Read seven fixed NUL-delimited fields, consume each name-status record with the proper number of paths (two for renames and copies), and suppress signature diagnostics in the log stream. | [d65a607](https://github.com/wzz6423/zshell/commit/d65a6076c8284d115d7fc9866c6df39194dee015) |
| Git section counts could be clipped, and a branch reference could hide a commit's tag badge. | Size counts to their fitting width, prefer tags for the visible badge, and include all refs in the commit row's tooltip and accessibility label. | [767f7bb](https://github.com/wzz6423/zshell/commit/767f7bbffe5a37199590cc025934fc242c0f29e0) |
| The Reduce Motion pass of the Git history fixture compared a changed HEAD against expectations from the first run. | Share the compiled probe but give each pass a fresh repository, home, signing key and expected history. | [fb6faf8](https://github.com/wzz6423/zshell/commit/fb6faf8d50379caf672df4eafe3238e6094a19bc) |

Regression tests cover [history loading and native rows](../../mac/tests/test_git_history_surfaces.py) and [focused history path copying](../../mac/tests/test_git_history_copy_path.py).

## Diff reload and review

| Symptom | Resolution | Source |
| --- | --- | --- |
| A retained staged or worktree rename diff could show the entire destination as added after the rename source changed. | Resolve the destination's current rename from the complete porcelain status result. Filtering by the destination and previous source hid the replacement source from Git's rename detection. | [0f44ff2](https://github.com/wzz6423/zshell/commit/0f44ff25214f4187b436d0bdbaab8e15f54b6c50) |
| After a commit, a retained staged rename or copy tab still used the old source path, which could be missing or reused. | On reload, use the original path only if staged status still reports a rename or copy. Otherwise compare at the destination path. | [a0692fd](https://github.com/wzz6423/zshell/commit/a0692fd57bb5529c96b6bcd2de596c2cf4b1715b) |
| After a rename was staged, a retained worktree diff could show the wrong before-side filename and contents. | Use current worktree rename/copy and untracked status to choose the index baseline and before-side path. Surface a read error if status cannot be verified. | [8ded5be](https://github.com/wzz6423/zshell/commit/8ded5be8e9110a07ab1546d0ab65248d1a10399b) |
| A concurrent write or stage could make **Mark Reviewed** record a newer patch than the diff displayed. | Produce a review snapshot only when the displayed text or image bytes match the object IDs from the raw/patch output used to fingerprint the review. Apply Git clean filters to worktree bytes and check untracked snapshots against the displayed bytes directly. | [8dd2e26](https://github.com/wzz6423/zshell/commit/8dd2e2608395da27a36f8994410f192263814b74) |

Regression tests cover [retained rename baselines](../../mac/tests/test_diff_rename_baseline.py), [displayed-content review snapshots](../../mac/tests/test_diff_review_snapshot.py).

## File tree and SSH listings

| Symptom | Resolution | Source |
| --- | --- | --- |
| Scrolling the Files panel beneath a stationary pointer left gray hover backgrounds on unselected rows. | Recompute hover from the current pointer, visible row bounds, and key-window state on scroll, row reuse, or visibility changes. | [1b4021b](https://github.com/wzz6423/zshell/commit/1b4021b3262e62a28df21076e6cd2a27ab2a10e6) |
| Creating a file in the tree could replace a dangling symlink or truncate a path occupied after the initial existence check. | Use atomic exclusive, no-follow creation (`O_CREAT`, `O_EXCL`, `O_NOFOLLOW`) and route occupied paths to the existing collision alert. | [68e9e55](https://github.com/wzz6423/zshell/commit/68e9e55923ac298250ef4ab55a23a9ffa651307f) |
| Remote additions, deletions, and renames stayed invisible after the first successful directory listing. | Refresh the root and visible expanded directories during active Files-panel sync with a five-second per-directory throttle and two concurrent requests per model. Keep the last good listing on failure, allow Retry, and reject results from old roots, endpoints, or removed directories. | [0d04e76](https://github.com/wzz6423/zshell/commit/0d04e76efdbd4366705839e6ebce47e6ed9dff86) |
| The Files panel kept using the previous SSH endpoint after switching to a local project. | Clear the endpoint before local sync. When no project or session is selected, clear both the endpoint and the tree. | [5eadf4a](https://github.com/wzz6423/zshell/commit/5eadf4a30747524586f7c4b7d7cd9e7906b660d7) |

Regression tests cover [exclusive file creation](../../mac/tests/test_file_tree_creation_race.py), [remote listing refresh](../../mac/tests/test_remote_file_tree_refresh.py), [SSH-to-local routing](../../mac/tests/test_file_tree_local_endpoint.py).

## Project files, content and terminal log search

| Symptom | Resolution | Source |
| --- | --- | --- |
| In a non-Git project, the palette could omit paths starting with a combining mark, joiner or variation selector. | Compare and strip the root prefix by Unicode scalar so the first character of a name cannot absorb the preceding slash. Verify both absolute and relative paths. | [7c34e2f](https://github.com/wzz6423/zshell/commit/7c34e2f8c33b879568bfb4d4908e605428d6c312), [project file search](../../mac/tests/test_project_file_search.py) |
| Recursive content search could hang on a FIFO and never show matches from ordinary files. | Pass `-D skip` to BSD grep so recursive searches skip FIFOs and devices. | [8064fe9](https://github.com/wzz6423/zshell/commit/8064fe9173f93a087806e9c9a467434129e3a8b4) |
| Opening a search hit read the entire file even when it exceeded the editor's 5 MiB limit and could not yield a caret location. | Require a regular file within the size limit on one nonblocking descriptor. Cap reads at 5 MiB plus one sentinel byte, reject incomplete or cancelled reads, and keep UTF-16 caret offsets for valid hits. | [5988ace](https://github.com/wzz6423/zshell/commit/5988acef6552e22484a3cde1d0d7bb4f6da13cab) |
| File-content search found matches, but the results table stayed empty. | Assign the AppKit table's existing data source and delegate so path, line, and content rows appear and can be opened with Return or a single click. | [d3ac2a1](https://github.com/wzz6423/zshell/commit/d3ac2a171bf6dbf13f490aae36ffaa95ea8d2d8d) |
| A long workspace log scan with few or no matches could delay cancellation until the scan completed. | Fold and search incrementally in blocks, check cancellation between blocks even without a match, preserve candidate starts across block boundaries, and derive snippets from the original UTF-8 bytes. | [2e9ffe969d9f6421344332856b8dcaed8abfabc6](https://github.com/wzz6423/zshell/commit/2e9ffe969d9f6421344332856b8dcaed8abfabc6) |

Regression tests cover [search and caret location](../../mac/tests/test_file_content_search.py), [AppKit search result rows](../../mac/tests/test_file_content_search_panel.py), [workspace log search index](../../mac/tests/test_workspace_log_search_index.py).

## File and Markdown previews

| Symptom | Resolution | Source |
| --- | --- | --- |
| **Focus Last Active Pane** selected a Markdown preview but left keyboard focus in the previous pane. | Give the existing AppKit preview keyboard focus only when its container becomes focused. Repeated updates leave the Find field and text selection intact. | [47a6984](https://github.com/wzz6423/zshell/commit/47a6984cff275727fc2eff665fde7dbd549da99a) |
| Restoring a local file tab from a removed worktree left a generic unreadable-file placeholder. | Show the missing path and a native **Locate File** picker. Read the chosen replacement before updating and saving the tab's path. Leave the original tab intact on cancellation or failure. | [df26171](https://github.com/wzz6423/zshell/commit/df2617178dbdb3472f91c5d087bcf6a37a48a413) |
| A local Markdown image could block preview loading or be read in full before the size limit was checked. | Use a nonblocking descriptor and accept only regular files up to 20 MiB before allocating. Read only the checked size and reject an early EOF, without changing HTTP loading. | [41d478f](https://github.com/wzz6423/zshell/commit/41d478f0a442b3c52d3fe6f042a9b9a42471f4e1) |
| Direct local image preview could buffer a huge file or stall on a non-regular file. | Validate the opened nonblocking descriptor and bound regular image reads to 64 MiB before decoding, including files that grow during the read. Leave the 5 MiB text limit unchanged. | [8789a13](https://github.com/wzz6423/zshell/commit/8789a13c9c01890b7e2aaf089bf5a1fd6aff3304) |
| After a Markdown document rename or reopen, a pre-reset image load could overwrite fresh bytes, suppress retries, or clear a newer in-flight entry. | Increment the cache generation on reset and discard completions from older generations before they touch the cache, failed URLs, or in-flight tasks. | [797275a](https://github.com/wzz6423/zshell/commit/797275a54d317d1ae511facd327a20a2745eb224) |

Regression tests cover [preview recovery and focus](../../mac/tests/test_file_preview_recovery.py), [local image preview reads](../../mac/tests/test_file_preview_reads.py), [Markdown image loading](../../mac/tests/test_markdown_image_loader.py).

## Editor saves, drafts, and input

| Symptom | Resolution | Source |
| --- | --- | --- |
| When the draft archive hit capacity, same-second timestamps could cause a newer unsaved draft to be evicted first. | Include the nanosecond component of the file modification time when ranking backups for eviction. | [172b944](https://github.com/wzz6423/zshell/commit/172b94460fba86f90b61e81efc39166e09584aed) |
| Saving a stale file tab or editable worktree diff could silently overwrite changes made on disk. | With `editor.protect-saves` on by default, compare saved baseline bytes, file identity, and symlink destination. Offer Compare, Keep Draft, Reload from Disk, or explicit Overwrite File. Recheck the compared version before overwriting and retain the draft if a write or reload fails. | [0166481](https://github.com/wzz6423/zshell/commit/0166481ede3f4e2a1d8dc3d6c969eac6c294b60f) |
| After **Reload from Disk** in a save conflict, undoing or retyping text in a file or editable diff could leave a missing or stale backup. | Only suppress unsaved text when discarding a buffer. Clear prior **Delete Backup** suppression when the buffer becomes clean so later edits can replace the backup even if the text recurs. | [File](../../mac/zshell/FileViewerView.swift), [diff](../../mac/zshell/DiffViewerView.swift), [draft store](../../mac/zshell/EditorDraftStore.swift), [regression](../../mac/tests/FileTabSaveTests.swift), [guide](../../web/content/docs/files.mdx#recover-unsaved-drafts) |
| Saving an editor tab opened through a symlink replaced the link instead of updating its target. | Resolve the current target before the atomic write while preserving the tab path and identity. Reject dangling or cyclic links without clearing the draft. | [3f4c984](https://github.com/wzz6423/zshell/commit/3f4c98405bb5a9ee459367f6e8d7fcfbae8e5960) |
| Saving an edit past 5 MiB caused a false conflict when shortening the unchanged file. | Keep ordinary reads capped. When the resolved path, identity and size match the saved bytes, compare them in bounded chunks before replacing the file. Same-size edits still conflict. | [Coordinator](../../mac/zshell/FileSaveCoordinator.swift), [regression](../../mac/tests/EditorDraftArchiveTests.swift), [editor](../../web/content/docs/files.mdx#the-editor) |
| The Alacritty inline prompt preview could go stale when IME marked text changed, cleared, or was committed. | Refresh the marked-text overlay directly, using a fresh terminal snapshot when text is present. Hide the overlay on clear without forcing a full terminal render for mark/unmark events. | [35d3c96](https://github.com/wzz6423/zshell/commit/35d3c9608db416e2be9920aa68ff9b3610dc1dc5) |
| Go to Line could disagree with TextKit gutter numbering around trailing separators, empty lines, and soft-wrapped text. | Count TextKit paragraphs for navigation and the initial line number, preserve the extra numbered fragment after a trailing form feed, NEL, or line separator, and keep soft wraps within one paragraph. | [da0c18aeb8b0252845286b57a86c7b60fec21c1c](https://github.com/wzz6423/zshell/commit/da0c18aeb8b0252845286b57a86c7b60fec21c1c) |

Regression tests cover [draft archive eviction](../../mac/tests/test_editor_draft_archive.py), [file-tab saves and conflicts](../../mac/tests/test_file_tab_save.py), [editor line locations](../../mac/tests/EditorLineLocationTests.swift), [editor line navigation surfaces](../../mac/tests/EditorLineNavigationSurfaceTests.swift).
