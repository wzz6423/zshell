Source: alacritty_terminal 0.26.0 (crates.io), Apache-2.0; full license is LICENSE-APACHE.
Local changes in src/term/cell.rs and src/term/mod.rs, plus src/term/command.rs and
src/event.rs, retain bounded OSC 133 metadata and a few native cell anchors.
Prompt and input text tags are only allocated at a shell prompt; output cells are unchanged.
Prompt tags and continuation anchors also let the renderer avoid extending formatted
prompt backgrounds vertically into terminal padding.
Alternate-screen OSC 133 prompt anchors are rendering metadata only and never
produce shell-history records.
Native cell copying, erasure, insertion, deletion and reflow preserve or invalidate anchors. Resolved
positions are cached by grid revision, including resize and bridge grid access, without bumping grid
revision on cursor moves or anchor-preserving cell writes.
A completed-command end bound follows scrolled rows so streaming output, in-place line edits, and
prompt redraws avoid scanning scrollback for completed command anchors while the PTY holds the
terminal lock. Writes invalidate a completed location only when the changed cells overlap it.
The native renderer reads explicitly recorded grid damage without manufacturing
idle cursor or insert-mode damage. Actual writes and raw grid mutations retain
their invalidation; the bridge and host track cursor state and visibility.
The crate uses the adjacent local vte copy for native OSC 7/133 callbacks.
The crate is nested under the bridge's src so its existing sandbox-safe source-copy
build phases include it. Reference-test fixtures are not vendored; their manifest
entry is omitted. No terminal executor or renderer is duplicated.

Upstream bug fixes backported from `alacritty/alacritty` (post-0.26.0):
- `985394dd42`: return `io::Error` instead of panicking when `set_nonblocking` fails on the PTY master fd.
- `7dd7b5b09e`: fix off-by-one in `ViMotion::ParagraphUp` range.
- `ede2ac144d`: bound per-cell `zerowidth` storage with `ArrayVec<char, 16>` (`arrayvec` dependency; cap matches `MAX_COMBINING_MARKS`, `serde` stays behind the `serde` feature).
- `d692748d3f`: remove unsound `unsafe` `ptr::write` loop in `Row::new` when `columns == 0`.
- `542147067d`: evict from `keyboard_mode_stack` instead of `title_stack` at max depth.
- `3eb15387ad`: fix `CSI 1 J` (`ClearMode::Above`) off-by-one when cursor is on line 1.
- `32edde84f5`: update `display_offset` only when scrolling the top region, clamped to `history_size()`.
- `407c3980a8`: guard wide-char spacer advancement in regex search iterators.
