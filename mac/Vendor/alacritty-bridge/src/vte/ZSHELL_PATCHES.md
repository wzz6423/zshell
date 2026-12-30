Source: vte 0.15.0, MIT or Apache-2.0. Both licenses are retained.
Only src/ansi.rs and src/lib.rs differ:
- Local OSC 7 and OSC 133 dispatch through Handler callbacks in `src/ansi.rs` at the native VT boundary, including synchronized updates. No second VT parser is used.
- Upstream bug fixes backported from `alacritty/vte` (post-0.15.0):
  - `80d9877118` (`src/lib.rs`): dispatch C1 control characters properly when UTF-8 sequences split across `Parser::advance` calls.
  - `ddc8a77d08` (`src/ansi.rs`): ignore `CSI 22 t` / `CSI 23 t` requests targeting only the icon name (param `1`).
