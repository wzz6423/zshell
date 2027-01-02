use crate::vt_snapshot::*;
use std::borrow::Cow;
use std::collections::VecDeque;
use std::ffi::{c_char, c_void, CStr};
use std::fs::File;
use std::io::{self, Read};
use std::os::fd::{AsRawFd, RawFd};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use alacritty_terminal::event::{Event, EventListener, Notify, OnResize, WindowSize};
use alacritty_terminal::grid::{BidirectionalIterator, Dimensions, Scroll};
use alacritty_terminal::index::Direction;
use alacritty_terminal::index::{Boundary, Column, Line, Point, Side};
use alacritty_terminal::selection::{Selection, SelectionType};
use alacritty_terminal::sync::FairMutex;
use alacritty_terminal::term::cell::Flags;
use alacritty_terminal::term::search::{Match, RegexIter, RegexSearch};
use alacritty_terminal::term::{Config, Osc52, Term, TermDamage, TermMode};
use alacritty_terminal::tty::{self, EventedPty, EventedReadWrite};
use alacritty_terminal::vte::ansi::{Color, CursorShape, CursorStyle, NamedColor};
use polling::{Event as PollingEvent, PollMode, Poller};

use crate::graphics_event_loop::{
    GraphicsEventLoop, GraphicsEventLoopSender, GraphicsMsg, GraphicsNotifier, PendingReadPty,
};
use crate::kitty_graphics::{KittyGraphicsScreen, KittyGraphicsSize, KittyGraphicsStore};

// MARK: - C types

/// Event kinds pushed to Swift from the PTY thread. Swift bounces these onto
/// the main thread before touching any view state.
pub const ZSHELL_EVENT_WAKEUP: u32 = 0;
pub const ZSHELL_EVENT_TITLE: u32 = 1;
pub const ZSHELL_EVENT_BELL: u32 = 2;
pub const ZSHELL_EVENT_EXIT: u32 = 3;
pub const ZSHELL_EVENT_CLIPBOARD_STORE: u32 = 4;
pub const ZSHELL_EVENT_CLIPBOARD_LOAD: u32 = 5;
pub const ZSHELL_EVENT_WORKING_DIRECTORY: u32 = 6;
pub const ZSHELL_EVENT_PROGRESS: u32 = 7;
pub const ZSHELL_EVENT_NOTIFICATION: u32 = 8;
pub const ZSHELL_EVENT_SHELL_PROMPT_START: u32 = 9;
pub const ZSHELL_EVENT_SHELL_COMMAND_START: u32 = 10;
pub const ZSHELL_EVENT_SHELL_COMMAND_EXECUTING: u32 = 11;
pub const ZSHELL_EVENT_SHELL_COMMAND_FINISHED: u32 = 12;
pub const ZSHELL_EVENT_MOUSE_SHAPE: u32 = 13;
pub const ZSHELL_EVENT_COMMAND_RECORDS: u32 = 14;

/// Nothing changed; the host can drop the frame entirely.
pub const ZSHELL_DAMAGE_NONE: u32 = 0;
/// Only the listed rows changed.
pub const ZSHELL_DAMAGE_PARTIAL: u32 = 1;
/// Everything changed — a resize, a screen swap, a scroll.
pub const ZSHELL_DAMAGE_FULL: u32 = 2;

#[repr(C)]
pub struct ZshellDamage {
    pub kind: u32,
    /// Viewport row indices, owned by the handle and valid only until the next
    /// call on it. Empty unless `kind` is `ZSHELL_DAMAGE_PARTIAL`.
    pub rows: *const usize,
    pub rows_len: usize,
}

pub type ZshellEventCallback =
    extern "C" fn(context: *mut c_void, kind: u32, data: *const u8, len: usize);

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZshellCell {
    /// Unicode scalar; a space for an empty cell.
    pub ch: u32,
    /// Packed 0x00RRGGBB, already resolved through the palette and any OSC 4
    /// overrides — the renderer never resolves colors itself.
    pub fg: u32,
    pub bg: u32,
    /// UTF-8 text in `ZshellSnapshot::text` when this cell has combining marks.
    pub text_offset: u32,
    pub text_len: u16,
    pub flags: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZshellURLRange {
    /// Inclusive viewport-relative cell bounds. Lines can be outside the
    /// viewport when a soft-wrapped URL begins or ends in scrollback.
    pub start_line: i32,
    pub start_column: usize,
    pub end_line: i32,
    pub end_column: usize,
}

struct SnapshotCursorPositions {
    draw: (isize, isize),
    ime: (isize, isize),
}

#[derive(Clone, Copy, PartialEq, Eq)]
struct DamageCursor {
    point: Point,
    shape: CursorShape,
    blinking: bool,
    color: Option<alacritty_terminal::vte::ansi::Rgb>,
}

fn damage_cursor_state<T: EventListener>(term: &Term<T>) -> Option<DamageCursor> {
    let content = term.renderable_content();
    (content.display_offset == 0
        && term.mode().contains(TermMode::SHOW_CURSOR)
        && !matches!(content.cursor.shape, CursorShape::Hidden))
    .then_some(DamageCursor {
        point: content.cursor.point,
        shape: content.cursor.shape,
        blinking: term.cursor_style().blinking,
        color: content.colors[NamedColor::Cursor as usize],
    })
}

fn snapshot_cursor_positions(
    draw_point: Point,
    ime_point: Point,
    shape: CursorShape,
    show_cursor: bool,
    display_offset: usize,
) -> SnapshotCursorPositions {
    let draw = if !show_cursor || matches!(shape, CursorShape::Hidden) || display_offset != 0 {
        (-1, -1)
    } else {
        (draw_point.line.0 as isize, draw_point.column.0 as isize)
    };
    let ime = (ime_point.line.0 as isize, ime_point.column.0 as isize);
    SnapshotCursorPositions { draw, ime }
}

#[repr(C)]
pub struct ZshellSnapshot {
    /// `columns * rows` cells in row-major order, owned by the handle and
    /// valid only until the next call on it.
    pub cells: *const ZshellCell,
    pub columns: usize,
    pub rows: usize,
    /// Viewport-relative cursor, or -1 when it should not be drawn.
    pub cursor_line: isize,
    pub cursor_column: isize,
    /// Logical input cursor, independent of terminal cursor visibility.
    pub ime_cursor_line: isize,
    pub ime_cursor_column: isize,
    pub cursor_shape: u32,
    pub cursor_color: u32,
    pub background: u32,
    pub cursor_blinking: bool,
    /// UTF-8 backing for cells whose `text_len` is non-zero.
    pub text: *const u8,
    pub text_len: usize,
    /// Rows scrolled back from the live prompt, and the total including
    /// scrollback — together these drive Zshell's overlay scrollbar.
    pub display_offset: usize,
    pub total_lines: usize,
    pub screen_lines: usize,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZshellKittyPlacement {
    pub placement_serial: u64,
    pub image_id: u32,
    pub placement_id: u32,
    /// PNG bytes retained by the terminal handle until its next FFI call.
    pub png: *const u8,
    pub png_len: usize,
    pub image_width: u32,
    pub image_height: u32,
    pub image_generation: u64,
    pub viewport_row: i32,
    pub column: usize,
    pub source_x: u32,
    pub source_y: u32,
    pub source_width: u32,
    pub source_height: u32,
    pub display_columns: u32,
    pub display_rows: u32,
    pub occupied_columns: u32,
    pub occupied_rows: u32,
    pub x_offset: u32,
    pub y_offset: u32,
    pub z_index: i32,
}

#[repr(C)]
pub struct ZshellKittySnapshot {
    pub revision: u64,
    pub placements: *const ZshellKittyPlacement,
    pub placements_len: usize,
}

#[repr(C)]
pub struct ZshellConfig {
    /// Shell to exec, and its argv beyond argv[0].
    pub shell: *const c_char,
    pub args: *const *const c_char,
    pub args_len: usize,
    pub working_directory: *const c_char,
    /// `KEY=VALUE` pairs.
    pub env: *const *const c_char,
    pub env_len: usize,
    pub columns: u16,
    pub rows: u16,
    pub cell_width: u16,
    pub cell_height: u16,
    pub scrollback_lines: usize,
    /// 0 block, 1 underline, 2 beam.
    pub cursor_shape: u8,
    pub cursor_blinking: bool,
}

fn configured_cursor_style(shape: u8, blinking: bool) -> CursorStyle {
    CursorStyle {
        shape: match shape {
            1 => CursorShape::Underline,
            2 => CursorShape::Beam,
            _ => CursorShape::Block,
        },
        blinking,
    }
}

// MARK: - OSC interception

/// `alacritty_terminal` handles OSC sequences that mutate its grid, but does
/// not expose host events for working directories or desktop notifications.
/// Termy solves this at the PTY boundary; Zshell uses the same seam so the
/// emulator still receives every sequence it understands while app
/// integrations are lifted out first.
#[derive(Debug, Clone, PartialEq, Eq)]
enum OscEvent {
    WorkingDirectory(String),
    Progress { state: u8, percent: Option<u8> },
    Notification { title: String, body: String },
    ShellPromptStart,
    ShellCommandStart,
    ShellCommandExecuting,
    ShellCommandFinished(Option<i32>),
    MouseShape(String),
}

#[derive(Debug, Default)]
struct OscInterceptor {
    state: OscParseState,
    buffer: Vec<u8>,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum OscParseState {
    #[default]
    Ground,
    Escape,
    Start,
    Payload,
    PayloadEscape,
    Passthrough,
    PassthroughEscape,
}

/// Terminal output is untrusted and an unterminated OSC must not grow forever.
const MAX_OSC_BYTES: usize = 64 * 1024;

impl OscInterceptor {
    fn process<'a>(&mut self, input: &'a [u8]) -> (Cow<'a, [u8]>, Vec<OscEvent>) {
        if self.state == OscParseState::Ground
            && input.last() != Some(&0x1b)
            && !input.windows(2).any(|pair| pair == b"\x1b]")
        {
            return (Cow::Borrowed(input), Vec::new());
        }

        let mut output = Vec::with_capacity(input.len());
        let mut events = Vec::new();

        for &byte in input {
            match self.state {
                OscParseState::Ground => {
                    if byte == 0x1b {
                        self.state = OscParseState::Escape;
                    } else {
                        output.push(byte);
                    }
                }
                OscParseState::Escape => {
                    if byte == b']' {
                        self.buffer.clear();
                        self.state = OscParseState::Start;
                    } else {
                        output.extend_from_slice(&[0x1b, byte]);
                        self.state = OscParseState::Ground;
                    }
                }
                OscParseState::Start => {
                    if byte == 0x07 {
                        self.finish(&mut output, &mut events);
                    } else if byte == 0x1b {
                        self.state = OscParseState::PayloadEscape;
                    } else {
                        self.buffer.push(byte);
                        self.state = OscParseState::Payload;
                    }
                }
                OscParseState::Payload => {
                    if byte == 0x07 {
                        self.finish(&mut output, &mut events);
                    } else if byte == 0x1b {
                        self.state = OscParseState::PayloadEscape;
                    } else {
                        self.buffer.push(byte);
                        // Stream non-intercepted OSC 52 and oversized OSCs directly so large
                        // payloads are neither buffered unboundedly nor cut with a fake BEL.
                        if self.buffer == b"52;" || self.buffer.len() >= MAX_OSC_BYTES {
                            self.begin_passthrough(&mut output);
                        }
                    }
                }
                OscParseState::PayloadEscape => {
                    if byte == b'\\' {
                        self.finish(&mut output, &mut events);
                    } else if self.buffer.len() + 2 <= MAX_OSC_BYTES {
                        self.buffer.extend_from_slice(&[0x1b, byte]);
                        if self.buffer.len() >= MAX_OSC_BYTES {
                            self.begin_passthrough(&mut output);
                        } else {
                            self.state = OscParseState::Payload;
                        }
                    } else {
                        self.begin_passthrough(&mut output);
                        output.push(0x1b);
                        if byte == 0x1b {
                            self.state = OscParseState::PassthroughEscape;
                        } else if byte == 0x07 {
                            output.push(byte);
                            self.reset();
                        } else {
                            output.push(byte);
                        }
                    }
                }
                OscParseState::Passthrough => {
                    if byte == 0x07 {
                        output.push(byte);
                        self.reset();
                    } else if byte == 0x1b {
                        self.state = OscParseState::PassthroughEscape;
                    } else {
                        output.push(byte);
                    }
                }
                OscParseState::PassthroughEscape => {
                    if byte == b'\\' {
                        output.extend_from_slice(b"\x1b\\");
                        self.reset();
                    } else if byte == 0x1b {
                        output.push(0x1b);
                    } else if byte == 0x07 {
                        output.extend_from_slice(&[0x1b, 0x07]);
                        self.reset();
                    } else {
                        output.extend_from_slice(&[0x1b, byte]);
                        self.state = OscParseState::Passthrough;
                    }
                }
            }
        }

        (Cow::Owned(output), events)
    }

    fn begin_passthrough(&mut self, output: &mut Vec<u8>) {
        output.extend_from_slice(b"\x1b]");
        output.extend_from_slice(&self.buffer);
        self.buffer.clear();
        self.state = OscParseState::Passthrough;
    }

    fn finish(&mut self, output: &mut Vec<u8>, events: &mut Vec<OscEvent>) {
        if let Some(event) = self.parse_payload() {
            events.push(event);
            // Native command anchors must observe these after the preceding cells.
            if self.buffer.starts_with(b"7;") || self.buffer.starts_with(b"133;") {
                self.emit_passthrough(output);
            }
        } else if !self.should_consume_payload() {
            // Alacritty still needs titles, colors, OSC 8 links, OSC 52, and
            // every other sequence it already implements.
            self.emit_passthrough(output);
        }
        self.reset();
    }

    fn reset(&mut self) {
        self.buffer.clear();
        self.state = OscParseState::Ground;
    }

    /// BEL and ST are equivalent OSC terminators. Normalizing passthrough to
    /// BEL avoids retaining another bit of parser state.
    fn emit_passthrough(&self, output: &mut Vec<u8>) {
        output.extend_from_slice(b"\x1b]");
        output.extend_from_slice(&self.buffer);
        output.push(0x07);
    }

    fn should_consume_payload(&self) -> bool {
        std::str::from_utf8(&self.buffer).is_ok_and(|payload| {
            payload.starts_with("7;")
                || payload.starts_with("9;")
                || payload.starts_with("22;")
                || payload.starts_with("777;notify;")
        })
    }

    fn parse_payload(&self) -> Option<OscEvent> {
        let payload = std::str::from_utf8(&self.buffer).ok()?;

        if let Some(url) = payload.strip_prefix("7;") {
            return working_directory_from_osc7(url).map(OscEvent::WorkingDirectory);
        }

        if let Some(name) = payload.strip_prefix("22;") {
            // OSC 22 pointer shape. Like Ghostty, Zshell takes a single CSS
            // cursor keyword and no kitty push/pop stack; the host owns the
            // keyword list, so the name crosses as-is and typos die there.
            return clean_terminal_text(name, 64).map(OscEvent::MouseShape);
        }

        if let Some(value) = payload.strip_prefix("133;") {
            return parse_shell_integration(value);
        }

        if let Some(value) = payload.strip_prefix("777;notify;") {
            return parse_osc777_notification(value);
        }

        let rest = payload.strip_prefix("9;")?;
        if let Some(progress) = rest.strip_prefix("4;") {
            return parse_progress(progress);
        }
        if let Some(path) = rest.strip_prefix("9;") {
            return clean_terminal_text(path.trim().trim_matches('"'), 4096)
                .map(OscEvent::WorkingDirectory);
        }

        clean_terminal_text(rest, 4096).map(|body| OscEvent::Notification {
            title: String::new(),
            body,
        })
    }
}

// MARK: - Escape-stream scanning

/// Watches the raw stream for escape sequences the host must react to but
/// `alacritty_terminal` will not surface. DEC private mode 2026: Alacritty
/// buffers the enclosed bytes atomically, but Zshell's host-driven cursor timer
/// can otherwise request a frame while that buffer is still being assembled.
/// Pointer shape: Ghostty's stream handler moves the pointer when mouse
/// reporting toggles and when RIS lands, and the emulator reports neither.
#[derive(Debug, Default)]
struct StreamScanner {
    state: ScanState,
    parameters: Vec<u8>,
    utf8_continuations: u8,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
enum ScanState {
    #[default]
    Ground,
    Escape,
    Csi,
    ControlString,
    ControlStringEscape,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum SyncUpdateEvent {
    Start,
    End,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum ScanEvent {
    SyncUpdate(SyncUpdateEvent),
    /// A pointer-shape name for the host, coupled exactly as Ghostty's stream
    /// handler couples them: enabling any mouse-reporting mode shows
    /// `default`, disabling one restores `text`, and RIS restores `text`.
    MouseShape(&'static str),
}

const SYNCHRONIZED_UPDATE_TIMEOUT: Duration = Duration::from_millis(150);

/// Alacritty's default URL hint plus local file paths containing a slash,
/// plus bare web addresses (`www.baidu.com`, `baidu.com/docs`,
/// `localhost:3000`). Requiring a slash for paths avoids turning ordinary
/// dotted words into links; bare hosts need a known TLD, a `www.` prefix, or
/// the `localhost` name for the same reason, so file names like `main.swift`
/// and version strings like `1.2.3` still stay plain text. Full-width CJK
/// punctuation is excluded so a URL followed by Chinese or Japanese prose
/// without spaces ends where the sentence resumes.
#[rustfmt::skip]
const LINK_REGEX: &str = "(?i)((ipfs:|ipns:|magnet:|mailto:|gemini://|gopher://|https://|http://|news:|file:|git://|ssh:|ftp://)|\
                          (/|~/|\\./|\\.\\./|[A-Za-z0-9._@%+~-]+/))\
                         [^\u{0000}-\u{001F}\u{007F}-\u{009F}<>\"\\s{-}\\^⟨⟩`\\\\。，、；：？！）]+\
                         |(?:www\\.)?[A-Za-z0-9][A-Za-z0-9-]*(?:\\.[A-Za-z0-9-]+)*\\.\
                         (?:com|net|org|edu|gov|mil|int|info|xyz|top|site|online|cloud|vip|app|dev|io|ai|me|cc|tv|fm|gg|sh|so|co|\
                         cn|jp|de|uk|ru|fr|kr|us|nl|se|no|fi|dk|es|it|pt|pl|cz|at|ch|be|au|br|mx|in|hk|tw|sg|my|id|ca|ie|nz|za)\
                         (?::\\d{1,5})?(?:[/?#][^\u{0000}-\u{001F}\u{007F}-\u{009F}<>\"\\s{-}\\^⟨⟩`\\\\。，、；：？！）]*)?\
                         |localhost(?::\\d{1,5})?(?:[/?#][^\u{0000}-\u{001F}\u{007F}-\u{009F}<>\"\\s{-}\\^⟨⟩`\\\\。，、；：？！）]*)?";

/// Avoid walking an effectively unbounded soft-wrapped logical line on hover.
const MAX_URL_SEARCH_LINES: i32 = 100;

impl StreamScanner {
    fn process(&mut self, input: &[u8]) -> Vec<ScanEvent> {
        let mut events = Vec::new();

        for &byte in input {
            // UTF-8 continuation bytes overlap C1 controls. In particular,
            // Claude's ❯ contains 0x9d; treating it as OSC hides the following
            // synchronized-update end and leaves the host frame suppressed.
            if self.utf8_continuations > 0 && (0x80..=0xbf).contains(&byte) {
                self.utf8_continuations -= 1;
                continue;
            }
            self.utf8_continuations = match byte {
                0xc2..=0xdf => 1,
                0xe0..=0xef => 2,
                0xf0..=0xf4 => 3,
                _ => 0,
            };

            match self.state {
                ScanState::Ground => match byte {
                    0x1b => self.state = ScanState::Escape,
                    0x9b => self.start_csi(),
                    0x90 | 0x98 | 0x9d | 0x9e | 0x9f => self.state = ScanState::ControlString,
                    _ => {}
                },
                ScanState::Escape => match byte {
                    b'[' => self.start_csi(),
                    b']' | b'P' | b'X' | b'^' | b'_' => self.state = ScanState::ControlString,
                    // RIS. Bare `ESC c` only: a preceding intermediate byte —
                    // a charset designation like `ESC ( c` — leaves Escape
                    // state before this arm can see the final byte.
                    b'c' => {
                        events.push(ScanEvent::MouseShape("text"));
                        self.state = ScanState::Ground;
                    }
                    0x1b => {}
                    _ => self.state = ScanState::Ground,
                },
                ScanState::Csi => match byte {
                    0x1b => {
                        self.parameters.clear();
                        self.state = ScanState::Escape;
                    }
                    0x40..=0x7e => {
                        self.dispatch_csi(byte, &mut events);
                        self.parameters.clear();
                        self.state = ScanState::Ground;
                    }
                    0x20..=0x3f if self.parameters.len() < 32 => {
                        self.parameters.push(byte);
                    }
                    0x18 | 0x1a => {
                        self.parameters.clear();
                        self.state = ScanState::Ground;
                    }
                    _ => {}
                },
                ScanState::ControlString => match byte {
                    0x07 | 0x9c => self.state = ScanState::Ground,
                    0x1b => self.state = ScanState::ControlStringEscape,
                    _ => {}
                },
                ScanState::ControlStringEscape => match byte {
                    b'\\' | 0x9c => self.state = ScanState::Ground,
                    0x1b => {}
                    _ => self.state = ScanState::ControlString,
                },
            }
        }

        events
    }

    fn start_csi(&mut self) {
        self.parameters.clear();
        self.state = ScanState::Csi;
    }

    /// DECSET/DECRST, one event per recognized mode in the parameter list:
    /// 2026 gates frames, and the mouse-reporting family moves the pointer
    /// shape the way Ghostty's stream handler does.
    fn dispatch_csi(&self, final_byte: u8, events: &mut Vec<ScanEvent>) {
        let enabled = match final_byte {
            b'h' => true,
            b'l' => false,
            _ => return,
        };
        let Some(modes) = self.parameters.strip_prefix(b"?") else {
            return;
        };
        for mode in modes.split(|&byte| byte == b';') {
            match mode {
                b"2026" => events.push(ScanEvent::SyncUpdate(if enabled {
                    SyncUpdateEvent::Start
                } else {
                    SyncUpdateEvent::End
                })),
                b"9" | b"1000" | b"1002" | b"1003" => {
                    events.push(ScanEvent::MouseShape(if enabled {
                        "default"
                    } else {
                        "text"
                    }))
                }
                _ => {}
            }
        }
    }
}

fn working_directory_from_osc7(value: &str) -> Option<String> {
    let path = if let Some(rest) = value.strip_prefix("file://") {
        let slash = rest.find('/')?;
        &rest[slash..]
    } else {
        value
    };
    let decoded = percent_decode(path);
    clean_terminal_text(&decoded, 4096)
}

fn parse_progress(value: &str) -> Option<OscEvent> {
    let mut parts = value.split(';');
    let state = parts.next()?.parse::<u8>().ok()?;
    if state > 4 {
        return None;
    }
    let percent = parts
        .next()
        .and_then(|value| value.parse::<u8>().ok())
        .map(|value| value.min(100));
    Some(OscEvent::Progress { state, percent })
}

/// Rxvt/VTE/Ghostty desktop notifications use
/// `OSC 777 ; notify ; title ; body ST`. Keep both fields together: the
/// original shell uses a typed title to attach command exit metadata.
fn parse_osc777_notification(value: &str) -> Option<OscEvent> {
    let (title, body) = value.split_once(';').unwrap_or((value, ""));
    if body.is_empty() {
        return clean_terminal_text(title, 4096).map(|title| OscEvent::Notification {
            title,
            body: String::new(),
        });
    }
    let body = clean_terminal_text(body, 4096)?;
    let title = clean_terminal_text(title, 512).unwrap_or_default();
    Some(OscEvent::Notification { title, body })
}

/// FinalTerm semantic prompt markers, also emitted by modern shell
/// integrations in Ghostty, iTerm2, VS Code, and Windows Terminal.
fn parse_shell_integration(value: &str) -> Option<OscEvent> {
    let mut fields = value.split(';');
    match fields.next()? {
        "A" => Some(OscEvent::ShellPromptStart),
        "B" => Some(OscEvent::ShellCommandStart),
        "C" => Some(OscEvent::ShellCommandExecuting),
        "D" => {
            let exit_code = fields
                .next()
                .filter(|value| !value.is_empty())
                .and_then(|value| value.parse::<i32>().ok());
            Some(OscEvent::ShellCommandFinished(exit_code))
        }
        _ => None,
    }
}

fn clean_terminal_text(value: &str, max_bytes: usize) -> Option<String> {
    if value.is_empty() || value.chars().any(|character| character.is_control()) {
        return None;
    }
    let end = value
        .char_indices()
        .map(|(index, _)| index)
        .take_while(|index| *index <= max_bytes)
        .last()
        .unwrap_or(0);
    let end = if value.len() <= max_bytes {
        value.len()
    } else if end == 0 {
        return None;
    } else {
        end
    };
    Some(value[..end].to_owned())
}

fn percent_decode(value: &str) -> String {
    let bytes = value.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' && index + 2 < bytes.len() {
            if let (Some(high), Some(low)) =
                (hex_value(bytes[index + 1]), hex_value(bytes[index + 2]))
            {
                decoded.push((high << 4) | low);
                index += 3;
                continue;
            }
        }
        decoded.push(bytes[index]);
        index += 1;
    }
    String::from_utf8_lossy(&decoded).into_owned()
}

fn hex_value(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

// MARK: - Event proxy

/// Swift's view pointer, carried to the PTY thread. Zshell keeps the surface
/// alive for as long as the handle exists, and every callback is bounced onto
/// the main thread on the Swift side before it touches anything.
#[derive(Clone, Copy)]
struct SwiftContext(*mut c_void);
unsafe impl Send for SwiftContext {}
unsafe impl Sync for SwiftContext {}

/// State the PTY thread needs in order to answer queries without calling into
/// Swift: the palette for color reports, and the geometry for size reports.
/// Per terminal, since Zshell runs many panes at different sizes.
pub(crate) struct Shared {
    theme: ZshellTheme,
    window_size: WindowSize,
    synchronized_update: bool,
    synchronized_update_ending: bool,
    synchronized_update_deadline: Option<Instant>,
    /// OSC 52 read formatters waiting for Zshell's confirmation sheet. Keeping
    /// the formatter here preserves whether the request used BEL or ST.
    pending_clipboard: VecDeque<(u64, Arc<dyn Fn(&str) -> String + Sync + Send + 'static>)>,
    next_clipboard_id: u64,
}

#[derive(Clone)]
pub(crate) struct Proxy {
    callback: ZshellEventCallback,
    context: SwiftContext,
    /// Filled once the event loop exists. Replies that the terminal generates
    /// on its own (DSR, color and size queries) are written straight back here
    /// instead of crossing into Swift and back.
    sender: Arc<OnceLock<GraphicsEventLoopSender>>,
    shared: Arc<FairMutex<Shared>>,
    /// Bumped on every PTY wakeup, resize, and clear so active find matches
    /// are recomputed lazily on the next step instead of scanning on PTY output.
    grid_revision: Arc<AtomicU64>,
}

impl Proxy {
    fn emit(&self, kind: u32, payload: &[u8]) {
        (self.callback)(self.context.0, kind, payload.as_ptr(), payload.len());
    }

    fn write_pty(&self, text: String) {
        if let Some(sender) = self.sender.get() {
            let _ = sender.send(GraphicsMsg::Input(text.into_bytes().into()));
        }
    }

    fn record_synchronized_update(&self, event: SyncUpdateEvent) {
        let mut shared = self.shared.lock();
        match event {
            SyncUpdateEvent::Start => {
                shared.synchronized_update = true;
                shared.synchronized_update_ending = false;
                shared.synchronized_update_deadline =
                    Some(Instant::now() + SYNCHRONIZED_UPDATE_TIMEOUT);
            }
            SyncUpdateEvent::End if shared.synchronized_update => {
                // The reader sees ESU before Alacritty has parsed the bytes.
                // Keep suppression active until its Wakeup confirms the
                // buffered frame has been committed.
                shared.synchronized_update_ending = true;
            }
            SyncUpdateEvent::End => {}
        }
    }

    fn finish_synchronized_update_if_ready(&self) {
        let mut shared = self.shared.lock();
        let timed_out = shared
            .synchronized_update_deadline
            .is_some_and(|deadline| deadline <= Instant::now());
        if shared.synchronized_update && (shared.synchronized_update_ending || timed_out) {
            shared.synchronized_update = false;
            shared.synchronized_update_ending = false;
            shared.synchronized_update_deadline = None;
        }
    }

    fn emit_osc(&self, event: OscEvent) {
        match event {
            OscEvent::WorkingDirectory(path) => {
                self.emit(ZSHELL_EVENT_WORKING_DIRECTORY, path.as_bytes())
            }
            OscEvent::Progress { state, percent } => self.emit(
                ZSHELL_EVENT_PROGRESS,
                &[state, percent.unwrap_or(0), u8::from(percent.is_some())],
            ),
            OscEvent::Notification { title, body } => {
                // OSC text rejects NUL, so one separator preserves the pair
                // without exposing an emulator-specific payload to sessions.
                let mut payload = title.into_bytes();
                payload.push(0);
                payload.extend_from_slice(body.as_bytes());
                self.emit(ZSHELL_EVENT_NOTIFICATION, &payload)
            }
            OscEvent::ShellPromptStart => {}
            OscEvent::ShellCommandStart => {}
            OscEvent::ShellCommandExecuting => {}
            OscEvent::ShellCommandFinished(_) => {}
            OscEvent::MouseShape(name) => self.emit(ZSHELL_EVENT_MOUSE_SHAPE, name.as_bytes()),
        }
    }
}

/// Reader installed in front of Alacritty's stock event loop. Most reads take
/// the borrowed fast path and return directly from the caller's buffer.
struct OscReader {
    inner: File,
    interceptor: OscInterceptor,
    scanner: StreamScanner,
    pending: VecDeque<u8>,
    proxy: Proxy,
}

impl OscReader {
    fn has_pending(&self) -> bool {
        !self.pending.is_empty()
    }
}

impl Read for OscReader {
    fn read(&mut self, output: &mut [u8]) -> io::Result<usize> {
        if output.is_empty() {
            return Ok(0);
        }
        if !self.pending.is_empty() {
            return Ok(drain_bytes(&mut self.pending, output));
        }

        let count = self.inner.read(output)?;
        if count == 0 {
            return Ok(0);
        }

        for event in self.scanner.process(&output[..count]) {
            match event {
                ScanEvent::SyncUpdate(sync) => self.proxy.record_synchronized_update(sync),
                // Synthetic OSC 22: the host treats Ghostty's implied shape
                // changes exactly like ones a program asked for by name.
                ScanEvent::MouseShape(name) => {
                    self.proxy.emit_osc(OscEvent::MouseShape(name.to_owned()));
                }
            }
        }

        let (filtered, events) = self.interceptor.process(&output[..count]);
        for event in events {
            self.proxy.emit_osc(event);
        }

        match filtered {
            Cow::Borrowed(_) => Ok(count),
            Cow::Owned(bytes) => {
                let written = bytes.len().min(output.len());
                output[..written].copy_from_slice(&bytes[..written]);
                self.pending.extend(bytes[written..].iter().copied());
                Ok(written)
            }
        }
    }
}

fn drain_bytes(bytes: &mut VecDeque<u8>, output: &mut [u8]) -> usize {
    let count = bytes.len().min(output.len());
    for target in &mut output[..count] {
        *target = bytes.pop_front().expect("count is bounded by queue length");
    }
    count
}

/// Delegates polling, writes, resizes, and child-exit handling to Alacritty's
/// PTY while substituting the OSC-aware reader above.
struct OscPty {
    inner: tty::Pty,
    reader: OscReader,
    /// Shared with `ZshellTerminal`; cleared in `Drop` before `inner` closes
    /// the master FD so `tcgetpgrp` cannot race onto a reused descriptor.
    master_fd: Arc<Mutex<Option<RawFd>>>,
}

impl OscPty {
    fn new(
        inner: tty::Pty,
        proxy: Proxy,
        master_fd: Arc<Mutex<Option<RawFd>>>,
    ) -> io::Result<Self> {
        let reader = inner.file().try_clone()?;
        Ok(Self {
            inner,
            reader: OscReader {
                inner: reader,
                interceptor: OscInterceptor::default(),
                scanner: StreamScanner::default(),
                pending: VecDeque::new(),
                proxy,
            },
            master_fd,
        })
    }
}

impl Drop for OscPty {
    fn drop(&mut self) {
        *self
            .master_fd
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner()) = None;
    }
}

impl EventedReadWrite for OscPty {
    type Reader = OscReader;
    type Writer = File;

    unsafe fn register(
        &mut self,
        poller: &Arc<Poller>,
        interest: PollingEvent,
        mode: PollMode,
    ) -> io::Result<()> {
        unsafe { self.inner.register(poller, interest, mode) }
    }

    fn reregister(
        &mut self,
        poller: &Arc<Poller>,
        interest: PollingEvent,
        mode: PollMode,
    ) -> io::Result<()> {
        self.inner.reregister(poller, interest, mode)
    }

    fn deregister(&mut self, poller: &Arc<Poller>) -> io::Result<()> {
        self.inner.deregister(poller)
    }

    fn reader(&mut self) -> &mut Self::Reader {
        &mut self.reader
    }

    fn writer(&mut self) -> &mut Self::Writer {
        self.inner.writer()
    }
}

impl EventedPty for OscPty {
    fn next_child_event(&mut self) -> Option<tty::ChildEvent> {
        self.inner.next_child_event()
    }
}

impl PendingReadPty for OscPty {
    fn has_pending_read(&self) -> bool {
        self.reader.has_pending()
    }
}

impl OnResize for OscPty {
    fn on_resize(&mut self, window_size: WindowSize) {
        self.inner.on_resize(window_size);
    }
}

impl EventListener for Proxy {
    fn send_event(&self, event: Event) {
        match event {
            Event::CommandRecordsChanged => self.emit(ZSHELL_EVENT_COMMAND_RECORDS, &[]),
            Event::SemanticPrompt { action, exit_code } => match action {
                b'A' => self.emit(ZSHELL_EVENT_SHELL_PROMPT_START, &[]),
                b'B' => self.emit(ZSHELL_EVENT_SHELL_COMMAND_START, &[]),
                b'C' => self.emit(ZSHELL_EVENT_SHELL_COMMAND_EXECUTING, &[]),
                b'D' => self.emit(
                    ZSHELL_EVENT_SHELL_COMMAND_FINISHED,
                    &exit_code.unwrap_or(-1).to_le_bytes(),
                ),
                _ => {}
            },
            Event::Wakeup => {
                self.grid_revision.fetch_add(1, Ordering::Release);
                self.finish_synchronized_update_if_ready();
                self.emit(ZSHELL_EVENT_WAKEUP, &[]);
            }
            Event::Bell => self.emit(ZSHELL_EVENT_BELL, &[]),
            Event::Title(title) => self.emit(ZSHELL_EVENT_TITLE, title.as_bytes()),
            // Zshell derives the tab title from the shell and directory, so a
            // reset is simply the absence of a title.
            Event::ResetTitle => self.emit(ZSHELL_EVENT_TITLE, &[]),
            Event::Exit | Event::ChildExit(_) => self.emit(ZSHELL_EVENT_EXIT, &[]),
            Event::ClipboardStore(_, text) => {
                self.emit(ZSHELL_EVENT_CLIPBOARD_STORE, text.as_bytes())
            }
            Event::ClipboardLoad(_, format) => {
                let id = {
                    let mut shared = self.shared.lock();
                    let id = shared.next_clipboard_id;
                    shared.next_clipboard_id = shared.next_clipboard_id.wrapping_add(1).max(1);
                    // A malicious stream must not retain unbounded formatters
                    // while confirmation sheets are waiting.
                    if shared.pending_clipboard.len() >= 16 {
                        shared.pending_clipboard.pop_front();
                    }
                    shared.pending_clipboard.push_back((id, format));
                    id
                };
                self.emit(ZSHELL_EVENT_CLIPBOARD_LOAD, &id.to_le_bytes());
            }
            Event::PtyWrite(text) => self.write_pty(text),
            Event::ColorRequest(index, format) => {
                let theme = self.shared.lock().theme;
                self.write_pty(format(unpack(color_for_index(index, &theme))));
            }
            Event::TextAreaSizeRequest(format) => {
                let size = self.shared.lock().window_size;
                self.write_pty(format(size));
            }
            Event::MouseCursorDirty | Event::CursorBlinkingChange => {}
        }
    }
}

// MARK: - Handle

pub struct ZshellTerminal {
    term: Arc<FairMutex<Term<Proxy>>>,
    term_config: Config,
    notifier: GraphicsNotifier,
    shared: Arc<FairMutex<Shared>>,
    kitty_graphics: Arc<FairMutex<KittyGraphicsStore>>,
    kitty_graphics_size: Arc<FairMutex<KittyGraphicsSize>>,
    cells: Vec<ZshellCell>,
    /// Variable-length UTF-8 cell contents for combining character clusters.
    cell_text: Vec<u8>,
    child_pid: i32,
    /// Kept so the host can ask which process group is in the foreground —
    /// that is how Zshell tells a shell at its prompt from a running TUI.
    /// Cleared by `OscPty::drop` before the master FD is closed.
    master_fd: Arc<Mutex<Option<RawFd>>>,
    /// Every match of the active find, in buffer order, and which one is
    /// selected. Collected up front so the host can show a total.
    matches: Vec<(Point, Point)>,
    match_index: Option<usize>,
    find_needle: Option<String>,
    /// Shared with `Proxy`; bumped on PTY wakeup, resize, and clear.
    grid_revision: Arc<AtomicU64>,
    /// `grid_revision` recorded when `matches` was last computed.
    find_grid_revision: u64,
    /// Alacritty's URL hint DFA is reused because this lookup runs on every
    /// mouse move while the pointer is over the terminal.
    url_regex: RegexSearch,
    /// Reused per frame so damage reporting does not allocate.
    dirty_rows: Vec<usize>,
    kitty_placements: Vec<ZshellKittyPlacement>,
    /// Retains each placement's PNG while C pointers are visible to Swift.
    kitty_images: Vec<Arc<[u8]>>,
    last_kitty_damage_revision: u64,
    last_damage_cursor: Option<DamageCursor>,
    /// Set once the shell has exited, so teardown and foreground queries do not
    /// treat a stopped loop as active.
    exited: bool,
}

unsafe fn cstr(pointer: *const c_char) -> Option<String> {
    if pointer.is_null() {
        return None;
    }
    CStr::from_ptr(pointer).to_str().ok().map(str::to_owned)
}

unsafe fn cstr_array(pointer: *const *const c_char, len: usize) -> Vec<String> {
    if pointer.is_null() {
        return Vec::new();
    }
    (0..len).filter_map(|i| cstr(*pointer.add(i))).collect()
}

// MARK: - Lifecycle

/// Spawns a shell on a new PTY and starts reading it.
///
/// # Safety
/// Every pointer in `config` must be valid for the duration of the call, and
/// `context` must outlive the returned handle.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_new(
    config: *const ZshellConfig,
    theme: *const ZshellTheme,
    callback: ZshellEventCallback,
    context: *mut c_void,
) -> *mut ZshellTerminal {
    if config.is_null() || theme.is_null() {
        return std::ptr::null_mut();
    }
    let Ok(url_regex) = RegexSearch::new(LINK_REGEX) else {
        return std::ptr::null_mut();
    };
    let config = &*config;
    let columns = config.columns.max(1) as usize;
    let screen_lines = config.rows.max(1) as usize;

    let window_size = WindowSize {
        num_lines: config.rows.max(1),
        num_cols: config.columns.max(1),
        cell_width: config.cell_width.max(1),
        cell_height: config.cell_height.max(1),
    };

    let shell = cstr(config.shell);
    let args = cstr_array(config.args, config.args_len);
    let mut options = tty::Options {
        shell: shell.map(|program| tty::Shell::new(program, args)),
        working_directory: cstr(config.working_directory).map(PathBuf::from),
        drain_on_exit: false,
        ..Default::default()
    };
    for entry in cstr_array(config.env, config.env_len) {
        if let Some((key, value)) = entry.split_once('=') {
            options.env.insert(key.to_owned(), value.to_owned());
        }
    }

    let shared = Arc::new(FairMutex::new(Shared {
        theme: *theme,
        window_size,
        synchronized_update: false,
        synchronized_update_ending: false,
        synchronized_update_deadline: None,
        pending_clipboard: VecDeque::new(),
        next_clipboard_id: 1,
    }));
    let grid_revision = Arc::new(AtomicU64::new(0));
    let proxy = Proxy {
        callback,
        context: SwiftContext(context),
        sender: Arc::new(OnceLock::new()),
        shared: shared.clone(),
        grid_revision: grid_revision.clone(),
    };

    let term_config = Config {
        scrolling_history: config.scrollback_lines.max(1),
        default_cursor_style: configured_cursor_style(config.cursor_shape, config.cursor_blinking),
        // Zshell owns clipboard policy at the app level. Reads are enabled in
        // the emulator only so the host can present its confirmation sheet;
        // the bridge writes nothing back until that request is approved.
        osc52: Osc52::CopyPaste,
        ..Default::default()
    };
    let size = TermSize {
        columns,
        screen_lines,
    };
    let term = Arc::new(FairMutex::new(Term::new(
        term_config.clone(),
        &size,
        proxy.clone(),
    )));
    let kitty_graphics = Arc::new(FairMutex::new(KittyGraphicsStore::default()));
    let kitty_graphics_size = Arc::new(FairMutex::new(KittyGraphicsSize {
        columns,
        rows: screen_lines,
        cell_width: f32::from(config.cell_width.max(1)),
        cell_height: f32::from(config.cell_height.max(1)),
    }));

    let pty = match tty::new(&options, window_size, 0) {
        Ok(pty) => pty,
        Err(_) => return std::ptr::null_mut(),
    };
    let child_pid = pty.child().id() as i32;
    let master_fd = Arc::new(Mutex::new(Some(pty.file().as_raw_fd())));

    let pty = match OscPty::new(pty, proxy.clone(), master_fd.clone()) {
        Ok(pty) => pty,
        Err(_) => return std::ptr::null_mut(),
    };
    let event_loop = match GraphicsEventLoop::new(
        term.clone(),
        proxy.clone(),
        pty,
        kitty_graphics.clone(),
        kitty_graphics_size.clone(),
    ) {
        Ok(event_loop) => event_loop,
        Err(_) => return std::ptr::null_mut(),
    };
    let sender = event_loop.channel();
    // Now that the loop exists, terminal-generated replies have somewhere to go.
    let _ = proxy.sender.set(sender.clone());
    event_loop.spawn();

    Box::into_raw(Box::new(ZshellTerminal {
        term,
        term_config,
        notifier: GraphicsNotifier(sender),
        shared,
        kitty_graphics,
        kitty_graphics_size,
        cells: Vec::new(),
        cell_text: Vec::new(),
        child_pid,
        master_fd,
        matches: Vec::new(),
        match_index: None,
        find_needle: None,
        grid_revision,
        find_grid_revision: 0,
        url_regex,
        dirty_rows: Vec::new(),
        kitty_placements: Vec::new(),
        kitty_images: Vec::new(),
        last_kitty_damage_revision: 0,
        last_damage_cursor: None,
        exited: false,
    }))
}

/// Stops the read loop and releases the handle.
///
/// # Safety
/// `handle` must come from `zshell_alacritty_new` and must not be used after.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_free(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    let terminal = Box::from_raw(handle);
    let _ = terminal.notifier.0.send(GraphicsMsg::Shutdown);
}

/// PID of the shell, for Zshell's process panel and its teardown signals.
///
/// # Safety
/// `handle` must be a live handle from `zshell_alacritty_new`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_child_pid(handle: *mut ZshellTerminal) -> i32 {
    if handle.is_null() {
        return 0;
    }
    (*handle).child_pid
}

/// PID of the foreground process group on the PTY — the running job rather
/// than the shell that launched it. Returns 0 after the PTY closes or exits,
/// and falls back to the shell's own PID if `tcgetpgrp` fails on a live PTY.
///
/// # Safety
/// `handle` must be a live handle from `zshell_alacritty_new`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_foreground_pid(handle: *mut ZshellTerminal) -> i32 {
    if handle.is_null() {
        return 0;
    }
    let terminal = &*handle;
    if terminal.exited {
        return 0;
    }
    let guard = terminal
        .master_fd
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    let Some(fd) = *guard else {
        return 0;
    };
    let pgid = libc_tcgetpgrp(fd);
    if pgid > 0 {
        pgid
    } else {
        terminal.child_pid
    }
}

extern "C" {
    #[link_name = "tcgetpgrp"]
    fn libc_tcgetpgrp(fd: RawFd) -> i32;
}

// MARK: - Input

/// # Safety
/// `handle` must be live and `bytes` valid for `len`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_write(
    handle: *mut ZshellTerminal,
    bytes: *const u8,
    len: usize,
) {
    if handle.is_null() || bytes.is_null() || len == 0 {
        return;
    }
    let terminal = &mut *handle;
    let payload = std::slice::from_raw_parts(bytes, len).to_vec();
    // Any keystroke means the user is done reading scrollback.
    terminal.term.lock().scroll_display(Scroll::Bottom);
    terminal.notifier.notify(payload);
}

/// Writes focus/mouse protocol input without snapping a viewport the user is
/// reading back to the live prompt.
///
/// # Safety
/// `handle` must be live and `bytes` valid for `len`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_write_control(
    handle: *mut ZshellTerminal,
    bytes: *const u8,
    len: usize,
) {
    if handle.is_null() || bytes.is_null() || len == 0 {
        return;
    }
    let terminal = &mut *handle;
    let payload = std::slice::from_raw_parts(bytes, len).to_vec();
    terminal.notifier.notify(payload);
}

/// Completes a pending OSC 52 clipboard read after Zshell's confirmation sheet
/// has resolved it. Denied requests are removed without ever writing clipboard
/// contents to the PTY.
///
/// # Safety
/// `handle` must be live and `bytes` valid for `len` when non-null.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_resolve_clipboard(
    handle: *mut ZshellTerminal,
    request_id: u64,
    bytes: *const u8,
    len: usize,
    approved: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let format = {
        let mut shared = terminal.shared.lock();
        let Some(index) = shared
            .pending_clipboard
            .iter()
            .position(|(id, _)| *id == request_id)
        else {
            return;
        };
        shared
            .pending_clipboard
            .remove(index)
            .map(|(_, format)| format)
    };
    let Some(format) = format else { return };
    if !approved {
        return;
    }
    let text = if bytes.is_null() || len == 0 {
        ""
    } else {
        std::str::from_utf8(std::slice::from_raw_parts(bytes, len)).unwrap_or("")
    };
    terminal.notifier.notify(format(text).into_bytes());
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_resize(
    handle: *mut ZshellTerminal,
    columns: u16,
    rows: u16,
    cell_width: u16,
    cell_height: u16,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let window_size = WindowSize {
        num_lines: rows.max(1),
        num_cols: columns.max(1),
        cell_width: cell_width.max(1),
        cell_height: cell_height.max(1),
    };
    terminal.shared.lock().window_size = window_size;
    *terminal.kitty_graphics_size.lock() = KittyGraphicsSize {
        columns: columns.max(1) as usize,
        rows: rows.max(1) as usize,
        cell_width: f32::from(cell_width.max(1)),
        cell_height: f32::from(cell_height.max(1)),
    };

    let size = TermSize {
        columns: columns.max(1) as usize,
        screen_lines: rows.max(1) as usize,
    };
    {
        let mut term = terminal.term.lock();
        term.resize(size);
        terminal.grid_revision.fetch_add(1, Ordering::Release);
    }
    terminal.notifier.on_resize(window_size);
}

#[repr(C)]
#[derive(Default)]
pub struct ZshellScrollMetrics {
    pub history_lines: usize,
    pub screen_lines: usize,
    pub display_offset: usize,
}

/// Scroll notifications need only the grid dimensions, not a copy of every cell.
///
/// # Safety
/// `handle` must be live or null.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_scroll_metrics(
    handle: *mut ZshellTerminal,
) -> ZshellScrollMetrics {
    let Some(terminal) = handle.as_ref() else {
        return ZshellScrollMetrics::default();
    };
    let term = terminal.term.lock();
    ZshellScrollMetrics {
        history_lines: term.history_size(),
        screen_lines: term.screen_lines(),
        display_offset: term.grid().display_offset(),
    }
}

/// Scrolls by `delta` lines, positive toward older output.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_scroll(handle: *mut ZshellTerminal, delta: i32) {
    if handle.is_null() {
        return;
    }
    (*handle).term.lock().scroll_display(Scroll::Delta(delta));
}

/// Puts the viewport `offset` lines above the live prompt.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_scroll_to_offset(
    handle: *mut ZshellTerminal,
    offset: usize,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let current = term.grid().display_offset() as i32;
    term.scroll_display(Scroll::Delta(offset as i32 - current));
}

/// # Safety
/// `handle` must be live and `theme` valid for the call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_set_theme(
    handle: *mut ZshellTerminal,
    theme: *const ZshellTheme,
) {
    if handle.is_null() || theme.is_null() {
        return;
    }
    (*handle).shared.lock().theme = *theme;
}

/// Updates the default cursor used when the terminal application has not
/// explicitly selected its own DECSCUSR style.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_set_cursor_style(
    handle: *mut ZshellTerminal,
    shape: u8,
    blinking: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.term_config.default_cursor_style = configured_cursor_style(shape, blinking);
    let term_config = terminal.term_config.clone();
    terminal.term.lock().set_options(term_config);
}

// MARK: - Selection

/// Starts a selection at a viewport cell. `kind` is 0 simple, 1 semantic
/// (word), 2 line — matching single, double, and triple click.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_selection_start(
    handle: *mut ZshellTerminal,
    line: i32,
    column: usize,
    kind: u32,
    right_half: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let offset = term.grid().display_offset();
    let point = Point::new(Line(line - offset as i32), Column(column));
    let side = if right_half { Side::Right } else { Side::Left };
    let selection_type = match kind {
        1 => SelectionType::Semantic,
        2 => SelectionType::Lines,
        _ => SelectionType::Simple,
    };
    term.selection = Some(Selection::new(selection_type, point, side));
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_selection_update(
    handle: *mut ZshellTerminal,
    line: i32,
    column: usize,
    right_half: bool,
) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let offset = term.grid().display_offset();
    let point = Point::new(Line(line - offset as i32), Column(column));
    let side = if right_half { Side::Right } else { Side::Left };
    if let Some(selection) = term.selection.as_mut() {
        selection.update(point, side);
    }
}

/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_selection_clear(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    (*handle).term.lock().selection = None;
}

/// Selects every row, scrollback included.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_select_all(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let start = Point::new(term.topmost_line(), Column(0));
    let end = Point::new(term.bottommost_line(), term.last_column());
    let mut selection = Selection::new(SelectionType::Simple, start, Side::Left);
    selection.update(end, Side::Right);
    term.selection = Some(selection);
}

/// Whether anything is selected.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_has_selection(handle: *mut ZshellTerminal) -> bool {
    if handle.is_null() {
        return false;
    }
    (*handle)
        .term
        .lock()
        .selection_to_string()
        .is_some_and(|text| !text.is_empty())
}

/// Copies the selection into `buffer`, returning the byte length written, or
/// the length required when `buffer` is null or `capacity` is too small.
///
/// # Safety
/// `handle` must be live and `buffer` valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_selection_text(
    handle: *mut ZshellTerminal,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let text = (*handle)
        .term
        .lock()
        .selection_to_string()
        .unwrap_or_default();
    let bytes = text.as_bytes();
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

// MARK: - Find

fn recompute_find_matches<T: EventListener>(
    term: &Term<T>,
    find_needle: Option<&str>,
    grid_revision: &AtomicU64,
    matches: &mut Vec<(Point, Point)>,
    find_grid_revision: &mut u64,
) {
    matches.clear();
    // Sample the revision while holding `term` so a concurrent wakeup cannot
    // stamp a newer revision onto older matches.
    *find_grid_revision = grid_revision.load(Ordering::Acquire);
    let Some(needle) = find_needle else {
        return;
    };
    let Ok(mut regex) = RegexSearch::new(&regex_escape(needle)) else {
        return;
    };
    let start = Point::new(term.topmost_line(), Column(0));
    let end = Point::new(term.bottommost_line(), term.last_column());
    for found in RegexIter::new(start, end, Direction::Right, term, &mut regex) {
        matches.push((*found.start(), *found.end()));
        // A pathological pattern on a full scrollback would otherwise scan for
        // long enough to stall the caller, which is on the main thread.
        if matches.len() >= 10_000 {
            break;
        }
    }
}

/// Counts every match of `needle` in the screen and scrollback, leaving
/// selection unset until the caller steps.
///
/// The needle is matched literally: Zshell's find bar is a plain text field, so
/// regex metacharacters in it are escaped rather than interpreted.
///
/// # Safety
/// `handle` must be live and `needle` a valid C string.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_find(
    handle: *mut ZshellTerminal,
    needle: *const c_char,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    terminal.matches.clear();
    terminal.match_index = None;

    let Some(needle) = cstr(needle).filter(|value| !value.is_empty()) else {
        terminal.find_needle = None;
        terminal.find_grid_revision = terminal.grid_revision.load(Ordering::Acquire);
        terminal.term.lock().selection = None;
        return 0;
    };
    terminal.find_needle = Some(needle);

    let term = terminal.term.lock();
    recompute_find_matches(
        &term,
        terminal.find_needle.as_deref(),
        &terminal.grid_revision,
        &mut terminal.matches,
        &mut terminal.find_grid_revision,
    );
    terminal.matches.len()
}

/// Returns the number of matches currently held by the active find.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_find_count(handle: *mut ZshellTerminal) -> usize {
    if handle.is_null() {
        return 0;
    }
    (*handle).matches.len()
}

/// Selects and reveals the next or previous match, returning its zero-based
/// index, or -1 when there are none.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_find_step(
    handle: *mut ZshellTerminal,
    forward: bool,
) -> isize {
    if handle.is_null() {
        return -1;
    }
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    if terminal.find_needle.is_some()
        && terminal.find_grid_revision != terminal.grid_revision.load(Ordering::Acquire)
    {
        recompute_find_matches(
            &term,
            terminal.find_needle.as_deref(),
            &terminal.grid_revision,
            &mut terminal.matches,
            &mut terminal.find_grid_revision,
        );
    }
    let count = terminal.matches.len();
    if count == 0 {
        terminal.match_index = None;
        term.selection = None;
        return -1;
    }

    let next = match (terminal.match_index, forward) {
        (None, true) => 0,
        (None, false) => count - 1,
        (Some(current), true) => (current + 1) % count,
        (Some(current), false) => (current.min(count) + count - 1) % count,
    };
    terminal.match_index = Some(next);
    let (start, end) = terminal.matches[next];

    let mut selection = Selection::new(SelectionType::Simple, start, Side::Left);
    selection.update(end, Side::Right);
    term.selection = Some(selection);
    term.scroll_to_point(start);
    next as isize
}

/// # Safety
/// `handle` must be live and `needle` a valid C string.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_reveal_log_match(
    handle: *mut ZshellTerminal,
    needle: *const c_char,
    occurrence: usize,
    expected_total: usize,
) -> bool {
    if handle.is_null() || occurrence >= expected_total {
        return false;
    }
    let Some(needle) = cstr(needle).filter(|value| !value.is_empty()) else {
        return false;
    };
    let terminal = &mut *handle;
    let mut term = terminal.term.lock();
    let Some((start, end)) = log_match(&term, &needle, occurrence, expected_total) else {
        return false;
    };
    let mut selection = Selection::new(SelectionType::Simple, start, Side::Left);
    selection.update(end, Side::Right);
    term.selection = Some(selection);
    term.scroll_to_point(start);
    true
}

fn log_match<T: EventListener>(
    term: &Term<T>,
    needle: &str,
    occurrence: usize,
    expected_total: usize,
) -> Option<(Point, Point)> {
    if needle.is_empty() || needle.contains(['\r', '\n']) {
        return None;
    }
    let needle = needle.to_ascii_lowercase();
    let mut line = String::new();
    let mut positions: Vec<(usize, Point)> = Vec::new();
    let mut selected = None;
    let mut total = 0;
    for line_number in term.topmost_line().0..=term.bottommost_line().0 {
        let row = &term.grid()[Line(line_number)];
        let wrapped = row[Column(term.columns() - 1)]
            .flags
            .contains(Flags::WRAPLINE);
        let length = if wrapped {
            term.columns()
        } else {
            row[..]
                .iter()
                .rposition(cell_has_visible_content)
                .map_or(0, |column| column + 1)
        };
        for column in 0..length {
            let cell = &row[Column(column)];
            if cell
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }
            positions.push((line.len(), Point::new(Line(line_number), Column(column))));
            // Matches the log index, which reads a tab cell as the blank it draws.
            line.push(if cell.c == '\t' { ' ' } else { cell.c });
            for mark in cell.zerowidth().into_iter().flatten() {
                line.push(*mark);
            }
        }
        if !wrapped || line_number == term.bottommost_line().0 {
            let folded = line.to_ascii_lowercase();
            for (offset, _) in folded.match_indices(&needle) {
                if total == occurrence {
                    let first = positions
                        .partition_point(|(start, _)| *start <= offset)
                        .checked_sub(1)?;
                    let last = positions
                        .partition_point(|(start, _)| *start < offset + needle.len())
                        .checked_sub(1)?;
                    selected = Some((positions[first].1, positions[last].1));
                }
                total += 1;
                if total > expected_total {
                    return None;
                }
            }
            line.clear();
            positions.clear();
        }
    }
    selected.filter(|_| total == expected_total)
}

/// Clears the find and its selection.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_find_end(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.matches.clear();
    terminal.match_index = None;
    terminal.find_needle = None;
    terminal.term.lock().selection = None;
}

/// Escapes a literal needle for the regex engine, so a search for `a.b` does
/// not also match `axb`.
fn regex_escape(needle: &str) -> String {
    let mut escaped = String::with_capacity(needle.len() * 2);
    for character in needle.chars() {
        if "\\.+*?()|[]{}^$".contains(character) {
            escaped.push('\\');
        }
        escaped.push(character);
    }
    escaped
}

// MARK: - Screen contents

/// Leave room for blank rows below the prompt. Swift can request the full
/// export if removing old restore banners takes it below the requested count.
///
/// # Safety
/// `handle` must be live and `truncated` writable. Free the result with
/// `zshell_alacritty_string_free`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_history_tail(
    handle: *mut ZshellTerminal,
    lines: usize,
    truncated: *mut bool,
) -> *mut c_char {
    if handle.is_null() || truncated.is_null() || lines == 0 {
        return std::ptr::null_mut();
    }
    let terminal = &*handle;
    let theme = terminal.shared.lock().theme;
    let (bytes, omitted) = {
        let term = terminal.term.lock();
        serialize_vt_tail(&term, &theme, lines.saturating_add(term.screen_lines()))
    };
    *truncated = omitted;
    std::ffi::CString::new(bytes).map_or(std::ptr::null_mut(), std::ffi::CString::into_raw)
}

/// Writes the whole buffer — scrollback and screen — as a styled VT stream
/// into `buffer`, using the same length protocol as selection text. This backs
/// Zshell's history capture and its tab-switcher previews.
///
/// # Safety
/// `handle` must be live and `buffer` valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_buffer_text(
    handle: *mut ZshellTerminal,
    scrollback_only: bool,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let term = terminal.term.lock();
    let bytes = serialize_vt(&term, &theme, scrollback_only);
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

/// Apply the same URL delimiter heuristics as Alacritty's hint system.
fn post_process_url_match<T: EventListener>(term: &Term<T>, regex_match: &Match) -> Option<Match> {
    let mut iter = term.grid().iter_from(*regex_match.start());
    let mut c = iter.cell().c;

    // A URL inside prose commonly ends immediately before an unmatched
    // closing bracket, while balanced brackets can legitimately be in a URL.
    let end = *regex_match.end();
    let mut open_parens = 0;
    let mut open_brackets = 0;
    loop {
        match c {
            '(' => open_parens += 1,
            '[' => open_brackets += 1,
            ')' if open_parens == 0 => {
                iter.prev();
                break;
            }
            ')' => open_parens -= 1,
            ']' if open_brackets == 0 => {
                iter.prev();
                break;
            }
            ']' => open_brackets -= 1,
            _ => {}
        }

        if iter.point() == end {
            break;
        }

        let Some(indexed) = iter.next() else {
            break;
        };
        c = indexed.cell.c;
    }

    let start = *regex_match.start();
    while iter.point() != start {
        // Full-width CJK sentence punctuation ends a URL in Chinese and
        // Japanese prose the same way ASCII punctuation does in English.
        if !matches!(
            c,
            '.' | ','
                | ':'
                | ';'
                | '?'
                | '!'
                | '('
                | '['
                | '\''
                | '。'
                | '，'
                | '、'
                | '；'
                | '：'
                | '？'
                | '！'
                | '）'
        ) {
            break;
        }

        let Some(indexed) = iter.prev() else {
            break;
        };
        c = indexed.cell.c;
    }

    (start <= iter.point()).then(|| start..=iter.point())
}

// A known TLD must end the hostname, not merely prefix a longer word or
// dotted filename. Keep sentence punctuation outside the returned link.
fn plain_url_has_token_boundaries<T: EventListener>(term: &Term<T>, bounds: &Match) -> bool {
    let continues_word = |c: char| c.is_ascii_alphanumeric() || matches!(c, '-' | '_');
    let mut before = term.grid().iter_from(*bounds.start());
    if let Some(previous) = before.prev() {
        if (previous.point.line == bounds.start().line
            || previous.cell.flags.contains(Flags::WRAPLINE))
            && (continues_word(previous.cell.c) || previous.cell.c == '.')
        {
            return false;
        }
    }
    let mut after = term.grid().iter_from(*bounds.end());
    if let Some(next) = after.next() {
        if next.point.line != bounds.end().line
            && !term.grid()[*bounds.end()].flags.contains(Flags::WRAPLINE)
        {
            return true;
        }
        if continues_word(next.cell.c) {
            return false;
        }
        if next.cell.c == '.' {
            if let Some(after_dot) = after.next() {
                if (after_dot.point.line == next.point.line
                    || next.cell.flags.contains(Flags::WRAPLINE))
                    && continues_word(after_dot.cell.c)
                {
                    return false;
                }
            }
        }
    }
    true
}

/// Finds Alacritty's default plain-text URL hint under a grid point.
fn plain_url_at<T: EventListener>(
    term: &Term<T>,
    regex: &mut RegexSearch,
    point: Point,
) -> Option<(String, Match)> {
    let mut start = term.line_search_left(point);
    let mut end = term.line_search_right(point);
    start.line = start.line.max(point.line - MAX_URL_SEARCH_LINES);
    end.line = end.line.min(point.line + MAX_URL_SEARCH_LINES);

    let raw_match =
        RegexIter::new(start, end, Direction::Right, term, regex).find(|rm| rm.contains(&point))?;
    let raw_end = *raw_match.end();
    let mut next_match = Some(raw_match);

    // Post-processing can split a greedy regex match at an unmatched closing
    // bracket. Keep searching inside the original range so a later URL remains
    // clickable, matching Alacritty's hint behavior.
    while let Some(regex_match) = next_match {
        let processed = post_process_url_match(term, &regex_match);
        if processed.as_ref().is_some_and(|rm| rm.contains(&point)) {
            let bounds = processed.unwrap();
            let url = term.bounds_to_string(*bounds.start(), *bounds.end());
            if !plain_url_has_token_boundaries(term, &bounds) {
                return None;
            }
            return Some((url, bounds));
        }

        let next_start = processed
            .as_ref()
            .map_or_else(|| *regex_match.start(), |rm| *rm.end())
            .add(term, Boundary::Grid, 1);
        if next_start > raw_end {
            return None;
        }
        next_match = term.regex_search_right(regex, next_start, raw_end);
    }

    None
}

/// Finds the contiguous OSC 8 hyperlink under a grid point.
fn hyperlink_url_at<T: EventListener>(term: &Term<T>, point: Point) -> Option<(String, Match)> {
    let hyperlink = term.grid()[point].hyperlink()?;
    let grid = term.grid();

    let mut end = point;
    for cell in grid.iter_from(point) {
        if cell.hyperlink().as_ref() == Some(&hyperlink) {
            end = cell.point;
        } else {
            break;
        }
    }

    let mut start = point;
    let mut iter = grid.iter_from(point);
    while let Some(cell) = iter.prev() {
        if cell.hyperlink().as_ref() == Some(&hyperlink) {
            start = cell.point;
        } else {
            break;
        }
    }

    Some((hyperlink.uri().to_owned(), start..=end))
}

/// Returns the OSC 8 hyperlink or plain-text URL under a viewport cell.
///
/// # Safety
/// `handle` must be live; `range` must be null or valid; and `buffer` must be
/// null or valid for `capacity` bytes.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_url_at(
    handle: *mut ZshellTerminal,
    line: i32,
    column: usize,
    range: *mut ZshellURLRange,
    buffer: *mut u8,
    capacity: usize,
) -> usize {
    if handle.is_null() {
        return 0;
    }
    let terminal = &mut *handle;
    let term = terminal.term.lock();
    if line < 0 || line as usize >= term.screen_lines() || column >= term.columns() {
        return 0;
    }
    let offset = term.grid().display_offset();
    let point = Point::new(Line(line - offset as i32), Column(column));
    let Some((url, bounds)) = hyperlink_url_at(&term, point)
        .or_else(|| plain_url_at(&term, &mut terminal.url_regex, point))
    else {
        return 0;
    };
    if !range.is_null() {
        *range = ZshellURLRange {
            start_line: bounds.start().line.0 + offset as i32,
            start_column: bounds.start().column.0,
            end_line: bounds.end().line.0 + offset as i32,
            end_column: bounds.end().column.0,
        };
    }
    let bytes = url.as_bytes();
    if buffer.is_null() || capacity < bytes.len() {
        return bytes.len();
    }
    std::ptr::copy_nonoverlapping(bytes.as_ptr(), buffer, bytes.len());
    bytes.len()
}

/// Whether the primary screen has rows above the viewport — Zshell uses this to
/// tell a scrolled shell from a full-screen TUI.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_has_scrollback(handle: *mut ZshellTerminal) -> bool {
    if handle.is_null() {
        return false;
    }
    let term = (*handle).term.lock();
    !term.mode().contains(TermMode::ALT_SCREEN) && term.grid().history_size() > 0
}

/// Clears the screen and the scrollback.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_clear(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.matches.clear();
    terminal.match_index = None;
    {
        let mut term = terminal.term.lock();
        term.invalidate_command_locations();
        term.grid_mut().clear_viewport();
        term.grid_mut().clear_history();
        term.selection = None;
        terminal.grid_revision.fetch_add(1, Ordering::Release);
    }
    let mut graphics = terminal.kitty_graphics.lock();
    let primary = graphics.state.clear_screen(KittyGraphicsScreen::Primary);
    let alternate = graphics.state.clear_screen(KittyGraphicsScreen::Alternate);
    if primary || alternate {
        graphics.mark_changed();
    }
}

/// Whether Alacritty is buffering a DEC synchronized update.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_synchronized_update(handle: *mut ZshellTerminal) -> bool {
    if handle.is_null() {
        return false;
    }
    (*handle).shared.lock().synchronized_update
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::kitty_graphics_tracking::{advance_text, KittyGraphicsCursorTracker};
    use alacritty_terminal::event::VoidListener;
    use alacritty_terminal::vte::ansi::Processor;

    struct DamageTerminal(*mut ZshellTerminal);

    impl DamageTerminal {
        fn new() -> Self {
            extern "C" fn on_event(_: *mut c_void, _: u32, _: *const u8, _: usize) {}

            let shell = std::ffi::CString::new("/bin/cat").unwrap();
            let config = ZshellConfig {
                shell: shell.as_ptr(),
                args: std::ptr::null(),
                args_len: 0,
                working_directory: std::ptr::null(),
                env: std::ptr::null(),
                env_len: 0,
                columns: 8,
                rows: 4,
                cell_width: 8,
                cell_height: 16,
                scrollback_lines: 100,
                cursor_shape: 2,
                cursor_blinking: true,
            };
            let theme = ZshellTheme {
                palette: [0; 256],
                foreground: 0xffffff,
                background: 0,
                cursor: 0xffffff,
            };
            let handle =
                unsafe { zshell_alacritty_new(&config, &theme, on_event, std::ptr::null_mut()) };
            assert!(!handle.is_null());
            Self(handle)
        }

        fn feed(&mut self, bytes: &[u8]) {
            let mut parser: Processor = Processor::new();
            let terminal = unsafe { &*self.0 };
            parser.advance(&mut *terminal.term.lock(), bytes);
        }

        fn damage(&mut self) -> (u32, Vec<usize>) {
            let mut damage = ZshellDamage {
                kind: ZSHELL_DAMAGE_NONE,
                rows: std::ptr::null(),
                rows_len: 0,
            };
            unsafe { zshell_alacritty_take_damage(self.0, &mut damage) };
            let rows = unsafe { std::slice::from_raw_parts(damage.rows, damage.rows_len).to_vec() };
            (damage.kind, rows)
        }
    }

    impl Drop for DamageTerminal {
        fn drop(&mut self) {
            unsafe { zshell_alacritty_free(self.0) };
        }
    }

    #[test]
    fn damage_idle_cursor_frames_reuse_rows() {
        let mut terminal = DamageTerminal::new();
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
    }

    #[test]
    fn damage_idle_insert_mode_frames_reuse_rows() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        terminal.feed(b"\x1b[4h");
        terminal.damage();
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
    }

    #[test]
    fn damage_writes_and_cursor_moves_keep_changed_rows() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        terminal.feed(b"M");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![0]));
        terminal.feed(b"\x1b[2;3H");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![0, 1]));
        terminal.feed(b"\x1b[?7l\x1b[4;8H");
        terminal.damage();
        terminal.feed(b"X");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![3]));
        terminal.feed(b"Y");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![3]));
        terminal.feed("\u{301}".as_bytes());
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![3]));
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
    }

    #[test]
    fn damage_insert_writes_keep_full_invalidation() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        terminal.feed(b"abcdef\r\x1b[4h");
        terminal.damage();
        terminal.feed(b"X");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
        let term = unsafe { &*terminal.0 }.term.lock();
        assert_eq!(term.grid()[Line(0)][Column(0)].c, 'X');
        assert_eq!(term.grid()[Line(0)][Column(1)].c, 'a');
        drop(term);
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
    }

    #[test]
    fn damage_cursor_styles_visibility_and_color_keep_cursor_row() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        for bytes in [
            b"\x1b[1 q".as_slice(),
            b"\x1b[?25l",
            b"\x1b[?25h",
            b"\x1b[?12l",
            b"\x1b[?12h",
            b"\x1b]12;#ff0000\x07",
        ] {
            terminal.feed(bytes);
            assert_eq!(
                terminal.damage(),
                (ZSHELL_DAMAGE_PARTIAL, vec![0]),
                "{bytes:?}"
            );
            assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
        }
    }

    #[test]
    fn scroll_metrics_match_the_grid_without_consuming_damage() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        terminal.feed(b"a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\n");
        unsafe { zshell_alacritty_scroll(terminal.0, 2) };
        let metrics = unsafe { zshell_alacritty_scroll_metrics(terminal.0) };
        assert_eq!(metrics.history_lines, 4);
        assert_eq!(metrics.screen_lines, 4);
        assert_eq!(metrics.display_offset, 2);
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
        terminal.feed(b"\x1b[?1049h");
        let alternate = unsafe { zshell_alacritty_scroll_metrics(terminal.0) };
        assert_eq!(alternate.history_lines, 0);
        assert_eq!(alternate.display_offset, 0);
    }

    #[test]
    fn damage_resize_scroll_and_grid_mutations_keep_full_invalidation() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        unsafe { zshell_alacritty_resize(terminal.0, 9, 5, 8, 16) };
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
        terminal.feed(b"a\r\nb\r\nc\r\nd\r\ne\r\nf\r\ng\r\n");
        terminal.damage();
        unsafe { zshell_alacritty_scroll(terminal.0, 1) };
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
        unsafe { zshell_alacritty_clear(terminal.0) };
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_FULL, vec![]));
    }

    #[test]
    fn damage_semantic_prompt_flags_keep_current_row() {
        let mut terminal = DamageTerminal::new();
        terminal.damage();
        terminal.feed(b"\x1b]133;A\x07");
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_PARTIAL, vec![0]));
        assert_eq!(terminal.damage(), (ZSHELL_DAMAGE_NONE, vec![]));
    }

    fn intercept(interceptor: &mut OscInterceptor, input: &[u8]) -> (Vec<u8>, Vec<OscEvent>) {
        let (output, events) = interceptor.process(input);
        (output.into_owned(), events)
    }

    #[test]
    fn configured_cursor_style_maps_shape_and_blinking() {
        let block = configured_cursor_style(0, true);
        assert_eq!(block.shape, CursorShape::Block);
        assert!(block.blinking);

        let underline = configured_cursor_style(1, false);
        assert_eq!(underline.shape, CursorShape::Underline);
        assert!(!underline.blinking);

        let beam = configured_cursor_style(2, true);
        assert_eq!(beam.shape, CursorShape::Beam);
        assert!(beam.blinking);
    }

    #[test]
    fn terminal_options_update_the_default_cursor_live() {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        let mut config = Config::default();
        let mut term = Term::new(config.clone(), &size, VoidListener);

        config.default_cursor_style = configured_cursor_style(1, false);
        term.set_options(config);

        let cursor = term.cursor_style();
        assert_eq!(cursor.shape, CursorShape::Underline);
        assert!(!cursor.blinking);
    }

    #[test]
    fn stream_scanner_handles_every_chunk_boundary() {
        let input = b"\x1b[?2026hframe\x1b[?2026l\x1bc";
        let expected = vec![
            ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
            ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ScanEvent::MouseShape("text"),
        ];

        for split in 0..=input.len() {
            let mut scanner = StreamScanner::default();
            let mut events = scanner.process(&input[..split]);
            events.extend(scanner.process(&input[split..]));
            assert_eq!(events, expected, "split at {split}");
        }
    }

    #[test]
    fn stream_scanner_keeps_unicode_tui_frames_synchronized() {
        let input = "\x1b[?2026h❯ ▐▛█▜▌ 中文 😀\x1b[?2026l\x1b[?1002h".as_bytes();
        let expected = vec![
            ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
            ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ScanEvent::MouseShape("default"),
        ];

        for split in 0..=input.len() {
            let mut scanner = StreamScanner::default();
            let mut events = scanner.process(&input[..split]);
            events.extend(scanner.process(&input[split..]));
            assert_eq!(events, expected, "split at {split}");
        }
    }

    #[test]
    fn stream_scanner_keeps_unicode_inside_control_strings() {
        let input = "\x1b]0;✜\x1b[?2026h\x07\x1b[?2026hframe\x1b[?2026l".as_bytes();
        let expected = vec![
            ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
            ScanEvent::SyncUpdate(SyncUpdateEvent::End),
        ];

        for split in 0..=input.len() {
            let mut scanner = StreamScanner::default();
            let mut events = scanner.process(&input[..split]);
            events.extend(scanner.process(&input[split..]));
            assert_eq!(events, expected, "split at {split}");
        }
    }

    #[test]
    fn stream_scanner_recovers_from_incomplete_utf8() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\xe2\x1b[?2026h\xf0\x9f\x1b[?2026l"),
            vec![
                ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
                ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ],
        );
    }

    #[test]
    fn stream_scanner_ignores_sequences_inside_control_strings() {
        let mut scanner = StreamScanner::default();
        let events = scanner.process(b"\x1b]0;\x1b[?2026h\x07\x1bPpayload\x1b[?2026l\x1b\\");

        assert!(events.is_empty());
    }

    #[test]
    fn stream_scanner_accepts_c1_csi() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x9b?2026h\x9b?2026l"),
            vec![
                ScanEvent::SyncUpdate(SyncUpdateEvent::Start),
                ScanEvent::SyncUpdate(SyncUpdateEvent::End),
            ]
        );
    }

    #[test]
    fn stream_scanner_couples_mouse_reporting_to_pointer_shape() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x1b[?1002;1006h\x1b[?1000l"),
            vec![
                ScanEvent::MouseShape("default"),
                ScanEvent::MouseShape("text"),
            ]
        );
        // Non-private modes and unrelated DEC modes stay silent.
        assert!(scanner.process(b"\x1b[9h\x1b[?25l").is_empty());
    }

    #[test]
    fn stream_scanner_restores_text_shape_on_full_reset() {
        let mut scanner = StreamScanner::default();
        assert_eq!(
            scanner.process(b"\x1bc"),
            vec![ScanEvent::MouseShape("text")]
        );
        // A charset designation's final byte and a `c` inside a control
        // string must not read as RIS.
        assert!(scanner.process(b"\x1b(c").is_empty());
        assert!(scanner.process(b"\x1b]0;\x1bc\x07").is_empty());
    }

    fn theme() -> ZshellTheme {
        let mut palette = [0; 256];
        for (index, color) in palette.iter_mut().enumerate() {
            *color = index as u32 * 0x010101;
        }
        ZshellTheme {
            palette,
            foreground: 0xeeeeee,
            background: 0x111111,
            cursor: 0xffffff,
        }
    }

    fn parse(input: &[u8]) -> Term<VoidListener> {
        let size = TermSize {
            columns: 40,
            screen_lines: 3,
        };
        let mut term = Term::new(Config::default(), &size, VoidListener);
        let mut processor: Processor = Processor::new();
        processor.advance(&mut term, input);
        term
    }

    fn url_in(term: &Term<VoidListener>, point: Point) -> Option<String> {
        let mut regex = RegexSearch::new(LINK_REGEX).unwrap();
        plain_url_at(term, &mut regex, point).map(|(url, _)| url)
    }

    fn url_match_in(term: &Term<VoidListener>, point: Point) -> Option<(String, Match)> {
        let mut regex = RegexSearch::new(LINK_REGEX).unwrap();
        plain_url_at(term, &mut regex, point)
    }

    fn ascii_point(content: &str, needle: &str) -> Point {
        let offset = content.find(needle).unwrap();
        Point::new(Line((offset / 40) as i32), Column(offset % 40))
    }

    #[test]
    fn plain_url_lookup_preserves_query_fragment_and_case() {
        for content in [
            "HTTPS://EXAMPLE.COM",
            "EXAMPLE.COM",
            "example.com?q=hello",
            "example.com#section",
            "LOCALHOST:3000?q=test#result",
        ] {
            let term = parse(content.as_bytes());
            assert_eq!(
                url_in(&term, ascii_point(content, content)),
                Some(content.to_owned()),
                "{content}"
            );
        }
    }

    #[test]
    fn plain_url_lookup_rejects_partial_hosts_and_filenames() {
        for content in [
            "foo.completion",
            "foo.com.ts",
            "localhosted",
            "my-localhost",
            "www.example.completion",
        ] {
            let term = parse(content.as_bytes());
            for column in 0..content.len() {
                assert_eq!(
                    url_in(&term, Point::new(Line(0), Column(column))),
                    None,
                    "{content}:{column}"
                );
            }
        }
    }

    #[test]
    fn plain_url_lookup_checks_boundaries_across_soft_wraps() {
        for content in [
            format!("{}foo.completion", " ".repeat(33)),
            format!("{}foo.com.ts", " ".repeat(33)),
            format!("{}localhost", "a".repeat(40)),
        ] {
            let term = parse(content.as_bytes());
            let point = ascii_point(
                &content,
                if content.contains("foo") {
                    "foo"
                } else {
                    "localhost"
                },
            );
            assert_eq!(url_in(&term, point), None, "{content}");
        }
    }

    #[test]
    fn workspace_log_reveal_checks_count_and_duplicate_order() {
        let term = parse("first ERROR\r\nsecond error\r\nthird ERROR".as_bytes());
        let first = log_match(&term, "error", 0, 3).unwrap();
        let second = log_match(&term, "error", 1, 3).unwrap();
        let third = log_match(&term, "error", 2, 3).unwrap();
        assert!(first.0.line < second.0.line && second.0.line < third.0.line);
        assert!(log_match(&term, "error", 1, 2).is_none());
        assert!(log_match(&term, "error", 3, 3).is_none());
    }

    #[test]
    fn workspace_log_reveal_finds_combining_text() {
        let term = parse("中文 e\u{301} test".as_bytes());
        assert!(log_match(&term, "e\u{301}", 0, 1).is_some());
        let long = format!("{}Wide界e\u{301}nd", "x".repeat(34));
        let term = parse(long.as_bytes());
        let (start, end) = log_match(&term, "界e\u{301}n", 0, 1).unwrap();
        assert!(start.line < end.line);
        let term = parse("foo foo foo".as_bytes());
        let first = log_match(&term, "FOO", 0, 3).unwrap();
        let second = log_match(&term, "FOO", 1, 3).unwrap();
        let third = log_match(&term, "FOO", 2, 3).unwrap();
        assert_eq!(
            (first.0.column.0, second.0.column.0, third.0.column.0),
            (0, 4, 8)
        );
    }

    #[test]
    fn plain_url_lookup_keeps_sentence_punctuation_outside_hosts() {
        for content in [
            "example.com.",
            "example.com...",
            "(example.com).",
            "example.com, next",
        ] {
            let term = parse(content.as_bytes());
            assert_eq!(
                url_in(&term, ascii_point(content, "example")),
                Some("example.com".to_owned()),
                "{content}"
            );
        }
    }

    #[test]
    fn plain_url_lookup_uses_alacritty_hint_delimiters() {
        let content = "visit (https://example.com/docs). next";
        let term = parse(content.as_bytes());

        assert_eq!(
            url_in(&term, ascii_point(content, "example")),
            Some("https://example.com/docs".to_owned())
        );
        assert_eq!(url_in(&term, ascii_point(content, ").")), None);
    }

    #[test]
    fn plain_url_lookup_follows_soft_wrapped_lines() {
        let content = "prefix https://example.com/a/very/long/path/that/wraps suffix";
        let term = parse(content.as_bytes());

        let (url, bounds) = url_match_in(&term, ascii_point(content, "that")).unwrap();
        assert_eq!(url, "https://example.com/a/very/long/path/that/wraps");
        assert_eq!(*bounds.start(), ascii_point(content, "https"));
        assert_eq!(bounds.end().line, Line(1));
    }

    #[test]
    fn plain_url_lookup_keeps_balanced_parentheses() {
        let content = "https://example.com/a_(balanced)";
        let term = parse(content.as_bytes());

        assert_eq!(
            url_in(&term, ascii_point(content, "balanced")),
            Some(content.to_owned())
        );
    }

    #[test]
    fn plain_url_lookup_matches_local_file_paths() {
        for path in [
            "/tmp/zshell/main.swift",
            "~/Developer/zshell/main.swift",
            "./Sources/main.swift",
            "../Shared/main.swift",
            "Sources/Zshell/main.swift:42:8",
        ] {
            let term = parse(path.as_bytes());
            assert_eq!(
                url_in(&term, ascii_point(path, "main")),
                Some(path.to_owned())
            );
        }
    }

    #[test]
    fn plain_url_lookup_does_not_match_bare_file_names() {
        let path = "main.swift";
        let term = parse(path.as_bytes());

        assert_eq!(url_in(&term, ascii_point(path, "main")), None);
    }

    #[test]
    fn plain_url_lookup_matches_bare_web_addresses() {
        for (text, needle, expected) in [
            (
                "clone from www.baidu.com today",
                "www.baidu",
                "www.baidu.com",
            ),
            (
                "visit baidu.com/s?wd=zshell today",
                "baidu",
                "baidu.com/s?wd=zshell",
            ),
            (
                "dev server on localhost:3000/health",
                "localhost",
                "localhost:3000/health",
            ),
            (
                "mirror at mirror.example.com:8080 ok",
                "mirror.example",
                "mirror.example.com:8080",
            ),
        ] {
            let term = parse(text.as_bytes());
            assert_eq!(
                url_in(&term, ascii_point(text, needle)),
                Some(expected.to_owned()),
                "{text}"
            );
        }
    }

    #[test]
    fn plain_url_lookup_trims_cjk_sentence_punctuation() {
        // The URL starts the line so ASCII `ascii_point` math stays valid
        // despite the wide CJK cells that follow it.
        let text = "https://baidu.com。详情见下";
        let term = parse(text.as_bytes());

        assert_eq!(
            url_in(&term, ascii_point(text, "https")),
            Some("https://baidu.com".to_owned())
        );
    }

    #[test]
    fn plain_url_lookup_does_not_match_dotted_non_urls() {
        for (text, needle) in [
            ("config.yaml loads", "config"),
            ("version 1.2.3 released", "1"),
        ] {
            let term = parse(text.as_bytes());

            assert_eq!(url_in(&term, ascii_point(text, needle)), None, "{text}");
        }
    }

    #[test]
    fn history_tail_matches_full_export_across_soft_wraps() {
        let text = format!(
            "{}\x1b[1;32m{}\x1b[0m\r\n\x1b]8;;https://example.org\x07link\x1b]8;;\x07\r\nend",
            "older\r\n".repeat(20),
            "Cafe\u{301}中文".repeat(30)
        );
        let term = parse(text.as_bytes());
        let full = serialize_vt(&term, &theme(), false);
        let rows: Vec<_> = full.split_inclusive(|byte| *byte == b'\n').collect();
        for count in [1, 2, 3, 4, rows.len(), usize::MAX] {
            let (tail, truncated) = serialize_vt_tail(&term, &theme(), count);
            assert_eq!(tail, rows[rows.len().saturating_sub(count)..].concat());
            assert_eq!(truncated, count < rows.len());
        }
    }

    #[test]
    fn history_export_preserves_style_and_combining_marks() {
        let term = parse(b"\x1b[1;3;38;2;12;34;56mCafe\xcc\x81\x1b[0m");
        let output = serialize_vt(&term, &theme(), false);
        let text = String::from_utf8(output).unwrap();

        assert!(text.contains("\x1b[0;38;2;12;34;56;1;3m"));
        assert!(!text.contains("48;2;"));
        assert!(text.contains("Cafe\u{301}"));
        assert!(text.contains("\x1b[0m\r\n"));
    }

    #[test]
    fn history_export_keeps_default_and_palette_colors_theme_independent() {
        let dark = ZshellTheme {
            palette: [0; 256],
            foreground: 0xe6edf3,
            background: 0x0d1117,
            cursor: 0x2f81f7,
        };
        let input = b"\x1b[1;36mzshell\x1b[0m plain \x1b[91;44mbright\x1b[0m \x1b[38;5;208midx\x1b[0m \x1b[48;2;20;40;60mbg\x1b[0m";
        let term = parse(input);
        let output = serialize_vt(&term, &dark, false);
        let text = String::from_utf8(output.clone()).unwrap();

        assert!(!text.contains("48;2;13;17;23"), "{text:?}");
        assert!(!text.contains("38;2;230;237;243"), "{text:?}");
        assert!(text.contains("\x1b[0;36;1mzshell"), "{text:?}");
        assert!(text.contains("\x1b[0m plain "), "{text:?}");
        assert!(text.contains("\x1b[0;91;44mbright"), "{text:?}");
        assert!(text.contains("\x1b[0;38;5;208midx"), "{text:?}");
        assert!(text.contains("\x1b[0;48;2;20;40;60mbg"), "{text:?}");

        let replayed = parse(&output);
        let first_line = replayed.topmost_line();
        let cell_at = |col| &replayed.grid()[Point::new(first_line, Column(col))];
        assert_eq!(cell_at(0).fg, Color::Named(NamedColor::Cyan));
        assert_eq!(cell_at(0).bg, Color::Named(NamedColor::Background));
        assert_eq!(cell_at(7).fg, Color::Named(NamedColor::Foreground));
        assert_eq!(cell_at(7).bg, Color::Named(NamedColor::Background));
        assert_eq!(cell_at(20).fg, Color::Indexed(208));
        assert_eq!(cell_at(20).bg, Color::Named(NamedColor::Background));
        assert_eq!(
            cell_at(24).bg,
            Color::Spec(alacritty_terminal::vte::ansi::Rgb {
                r: 20,
                g: 40,
                b: 60
            })
        );
    }

    #[test]
    fn history_export_preserves_osc8_links() {
        let term = parse(b"\x1b]8;;https://zshell.sh\x1b\\Zshell\x1b]8;;\x1b\\");
        let output = serialize_vt(&term, &theme(), false);
        let text = String::from_utf8(output).unwrap();

        assert!(text.contains("\x1b]8;;https://zshell.sh\x1b\\"));
        assert!(text.contains("Zshell"));
        assert!(text.contains("\x1b]8;;\x1b\\"));
    }

    #[test]
    fn osc8_url_lookup_returns_visible_cell_bounds() {
        let term = parse(b"x\x1b]8;;https://zshell.sh\x1b\\Zshell\x1b]8;;\x1b\\ y");
        let (url, bounds) = hyperlink_url_at(&term, Point::new(Line(0), Column(2))).unwrap();

        assert_eq!(url, "https://zshell.sh");
        assert_eq!(
            bounds,
            Point::new(Line(0), Column(1))..=Point::new(Line(0), Column(6))
        );
    }

    #[test]
    fn osc_interceptor_extracts_host_integrations() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "before",
            "\x1b]7;file://host/Users/wzz6423/My%20Project\x07",
            "\x1b]9;4;1;150\x1b\\",
            "\x1b]9;Build complete\x07",
            "\x1b]777;notify;Grok;Turn complete\x1b\\",
            "\x1b]133;A\x07",
            "\x1b]133;B\x1b\\",
            "\x1b]133;C\x07",
            "\x1b]133;D;0\x1b\\",
            "after"
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert_eq!(
            output,
            concat!(
                "before\x1b]7;file://host/Users/wzz6423/My%20Project\x07",
                "\x1b]133;A\x07\x1b]133;B\x07\x1b]133;C\x07\x1b]133;D;0\x07after"
            )
            .as_bytes()
        );
        assert_eq!(
            events,
            vec![
                OscEvent::WorkingDirectory("/Users/wzz6423/My Project".to_owned()),
                OscEvent::Progress {
                    state: 1,
                    percent: Some(100),
                },
                OscEvent::Notification {
                    title: String::new(),
                    body: "Build complete".to_owned(),
                },
                OscEvent::Notification {
                    title: "Grok".to_owned(),
                    body: "Turn complete".to_owned(),
                },
                OscEvent::ShellPromptStart,
                OscEvent::ShellCommandStart,
                OscEvent::ShellCommandExecuting,
                OscEvent::ShellCommandFinished(Some(0)),
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_osc777_notification_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]777;notify;Grok;Approval required\x07",
            "\x1b]777;notify;Task complete\x1b\\",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert!(output.is_empty());
        assert_eq!(
            events,
            vec![
                OscEvent::Notification {
                    title: "Grok".to_owned(),
                    body: "Approval required".to_owned(),
                },
                OscEvent::Notification {
                    title: "Task complete".to_owned(),
                    body: String::new(),
                },
            ]
        );
    }

    #[test]
    fn command_notification_metadata_stays_paired_with_its_body_across_reads() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]777;notify;zshell-command:abc:1:0;first finished; with detail\x1b\\",
            "\x1b]777;notify;zshell-command:abc:2:7;second failed\x07",
        );
        let mut events = Vec::new();
        for byte in input.bytes() {
            let (output, current) = intercept(&mut interceptor, &[byte]);
            assert!(output.is_empty());
            events.extend(current);
        }
        assert_eq!(
            events,
            vec![
                OscEvent::Notification {
                    title: "zshell-command:abc:1:0".into(),
                    body: "first finished; with detail".into(),
                },
                OscEvent::Notification {
                    title: "zshell-command:abc:2:7".into(),
                    body: "second failed".into(),
                },
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_shell_completion_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]133;D\x07",
            "\x1b]133;D;\x07",
            "\x1b]133;D;17;aid=build\x07",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert_eq!(output, input.as_bytes());
        assert_eq!(
            events,
            vec![
                OscEvent::ShellCommandFinished(None),
                OscEvent::ShellCommandFinished(None),
                OscEvent::ShellCommandFinished(Some(17)),
            ]
        );
    }

    #[test]
    fn osc_interceptor_parses_mouse_shape_variants() {
        let mut interceptor = OscInterceptor::default();
        let input = concat!(
            "\x1b]22;pointer\x07",
            "\x1b]22;ns-resize\x1b\\",
            // Empty and control-laden names are dropped, but still consumed so
            // Alacritty never sees a sequence it cannot use.
            "\x1b]22;\x07",
            "\x1b]22;bad\nshape\x07",
        );
        let (output, events) = intercept(&mut interceptor, input.as_bytes());

        assert!(output.is_empty());
        assert_eq!(
            events,
            vec![
                OscEvent::MouseShape("pointer".to_owned()),
                OscEvent::MouseShape("ns-resize".to_owned()),
            ]
        );
    }

    #[test]
    fn osc_interceptor_preserves_sequences_owned_by_alacritty() {
        let mut interceptor = OscInterceptor::default();
        let input = b"\x1b]8;;https://zshell.sh\x1b\\Zshell\x1b]8;;\x1b\\";
        let (output, events) = intercept(&mut interceptor, input);

        assert_eq!(output, b"\x1b]8;;https://zshell.sh\x07Zshell\x1b]8;;\x07");
        assert!(events.is_empty());
    }

    #[test]
    fn osc_interceptor_handles_every_chunk_boundary() {
        let input = b"left\x1b]133;D;17\x1b\\right";
        let expected = (
            b"left\x1b]133;D;17\x07right".to_vec(),
            vec![OscEvent::ShellCommandFinished(Some(17))],
        );

        for split in 0..=input.len() {
            let mut interceptor = OscInterceptor::default();
            let (first_output, mut events) = intercept(&mut interceptor, &input[..split]);
            let (second_output, second_events) = intercept(&mut interceptor, &input[split..]);
            let mut output = first_output;
            output.extend(second_output);
            events.extend(second_events);
            assert_eq!((output, events), expected, "split at {split}");
        }
    }

    #[test]
    fn native_command_records_receive_intercepted_osc_in_grid_order() {
        let input = b"\x1b]7;file://host/tmp/original\x07\x1b]133;A\x07> \x1b]133;B\x07false\r\n\x1b]133;C;cmdline_url=false\x07result\r\n\x1b]133;D;7\x07";
        for split in 0..=input.len() {
            let size = TermSize {
                columns: 40,
                screen_lines: 4,
            };
            let mut term = Term::new(Config::default(), &size, VoidListener);
            let mut parser = Processor::new();
            let mut tracker = KittyGraphicsCursorTracker::default();
            let mut interceptor = OscInterceptor::default();
            for bytes in [&input[..split], &input[split..]] {
                let (output, _) = interceptor.process(bytes);
                advance_text(&mut tracker, &mut parser, &mut term, &output, false);
            }
            let record = &term.command_records()[0];
            assert_eq!(record.command, "false", "split={split}");
            assert_eq!(record.working_directory.as_deref(), Some("/tmp/original"));
            assert_eq!(record.exit_code, Some(7));
            assert_eq!(term.command_text(record.id, 1).as_deref(), Some("result"));
        }
    }

    #[test]
    fn osc_interceptor_rejects_control_characters_in_host_events() {
        let mut interceptor = OscInterceptor::default();
        let (output, events) = intercept(
            &mut interceptor,
            b"\x1b]7;file://host/tmp/project\nspoof\x07\x1b]9;bad\nmessage\x07",
        );

        assert!(output.is_empty());
        assert!(events.is_empty());
    }

    #[test]
    fn osc_interceptor_streams_large_osc52_and_long_oscs_without_truncation() {
        let payload = vec![b'A'; 100 * 1024];
        let mut input = Vec::with_capacity(payload.len() + 16);
        input.extend_from_slice(b"\x1b]52;c;");
        input.extend_from_slice(&payload);
        input.extend_from_slice(b"\x07after");

        for split in [input.len(), 1, 3, 4, 5, MAX_OSC_BYTES, MAX_OSC_BYTES + 3] {
            let mut interceptor = OscInterceptor::default();
            let (mut output, mut events) = intercept(&mut interceptor, &input[..split]);
            if split < input.len() {
                let (tail, tail_events) = intercept(&mut interceptor, &input[split..]);
                output.extend(tail);
                events.extend(tail_events);
            }
            assert!(events.is_empty(), "split={split}");
            assert_eq!(output.len(), input.len(), "split={split}");
            assert_eq!(output, input, "split={split}");
            let term = parse(&output);
            let row0: String = (0..5)
                .map(|col| term.grid()[Line(0)][Column(col)].c)
                .collect();
            assert_eq!(row0, "after", "split={split}");
        }

        // ST-terminated >100 KiB OSC 52 keeps its terminator intact.
        let mut st_input = Vec::with_capacity(payload.len() + 16);
        st_input.extend_from_slice(b"\x1b]52;c;");
        st_input.extend_from_slice(&payload);
        st_input.extend_from_slice(b"\x1b\\after");
        let mut interceptor = OscInterceptor::default();
        let (st_output, st_events) = intercept(&mut interceptor, &st_input);
        assert!(st_events.is_empty());
        assert_eq!(st_output, st_input);
        let term = parse(&st_output);
        let row0: String = (0..5)
            .map(|col| term.grid()[Line(0)][Column(col)].c)
            .collect();
        assert_eq!(row0, "after");

        // Non-52 OSC exceeding MAX_OSC_BYTES also streams intact without a fake BEL.
        let mut other_input = Vec::with_capacity(payload.len() + 16);
        other_input.extend_from_slice(b"\x1b]999;");
        other_input.extend_from_slice(&payload);
        other_input.extend_from_slice(b"\x07after");
        let mut interceptor = OscInterceptor::default();
        let (other_output, other_events) = intercept(&mut interceptor, &other_input);
        assert!(other_events.is_empty());
        assert_eq!(other_output, other_input);
        let term = parse(&other_output);
        let row0: String = (0..5)
            .map(|col| term.grid()[Line(0)][Column(col)].c)
            .collect();
        assert_eq!(row0, "after");

        // Non-ST escape right at MAX_OSC_BYTES preserves both ESC and payload byte.
        let mut esc_edge = Vec::with_capacity(MAX_OSC_BYTES + 16);
        esc_edge.extend_from_slice(b"\x1b]");
        esc_edge.extend(std::iter::repeat_n(b'Z', MAX_OSC_BYTES - 1));
        esc_edge.extend_from_slice(b"\x1bXtail\x07after");
        let mut interceptor = OscInterceptor::default();
        let (esc_output, esc_events) = intercept(&mut interceptor, &esc_edge);
        assert!(esc_events.is_empty());
        assert_eq!(esc_output, esc_edge);
    }

    #[test]
    fn osc_interceptor_handles_empty_osc() {
        for (input, expected) in [
            (b"\x1b]\x07hello".as_slice(), b"\x1b]\x07hello".as_slice()),
            (b"\x1b]\x1b\\hello".as_slice(), b"\x1b]\x07hello".as_slice()),
        ] {
            for split in 0..=input.len() {
                let mut interceptor = OscInterceptor::default();
                let (mut output, mut events) = intercept(&mut interceptor, &input[..split]);
                let (tail, tail_events) = intercept(&mut interceptor, &input[split..]);
                output.extend(tail);
                events.extend(tail_events);
                assert!(events.is_empty(), "input={input:?} split={split}");
                assert_eq!(output, expected, "input={input:?} split={split}");
                let term = parse(&output);
                let row0: String = (0..5)
                    .map(|col| term.grid()[Line(0)][Column(col)].c)
                    .collect();
                assert_eq!(row0, "hello", "input={input:?} split={split}");
            }
        }
    }

    #[test]
    fn foreground_pid_does_not_query_reused_fd_after_pty_exit() {
        use std::sync::atomic::{AtomicBool, Ordering};

        extern "C" fn on_event(context: *mut c_void, kind: u32, _: *const u8, _: usize) {
            if kind == ZSHELL_EVENT_EXIT && !context.is_null() {
                let exited = unsafe { &*(context as *const AtomicBool) };
                exited.store(true, Ordering::Release);
            }
        }
        extern "C" {
            fn fcntl(fd: RawFd, cmd: i32, ...) -> i32;
        }
        const F_GETFD: i32 = 1;

        let exited = Box::new(AtomicBool::new(false));
        let shell = std::ffi::CString::new("/usr/bin/true").unwrap();
        let config = ZshellConfig {
            shell: shell.as_ptr(),
            args: std::ptr::null(),
            args_len: 0,
            working_directory: std::ptr::null(),
            env: std::ptr::null(),
            env_len: 0,
            columns: 8,
            rows: 4,
            cell_width: 8,
            cell_height: 16,
            scrollback_lines: 100,
            cursor_shape: 2,
            cursor_blinking: true,
        };
        let theme = theme();
        let handle = unsafe {
            zshell_alacritty_new(
                &config,
                &theme,
                on_event,
                (&*exited as *const AtomicBool).cast_mut().cast(),
            )
        };
        assert!(!handle.is_null());
        let old_fd = unsafe {
            (*handle)
                .master_fd
                .lock()
                .unwrap_or_else(|poisoned| poisoned.into_inner())
                .expect("live terminal should hold master fd")
        };

        let deadline = Instant::now() + Duration::from_secs(3);
        while (!exited.load(Ordering::Acquire)
            || unsafe {
                (*handle)
                    .master_fd
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
                    .is_some()
            }
            || unsafe { fcntl(old_fd, F_GETFD) } != -1)
            && Instant::now() < deadline
        {
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(exited.load(Ordering::Acquire), "child PTY should exit");
        assert_eq!(
            unsafe {
                *(*handle)
                    .master_fd
                    .lock()
                    .unwrap_or_else(|poisoned| poisoned.into_inner())
            },
            None,
            "OscPty::drop should clear master_fd before closing it"
        );

        let options = tty::Options {
            shell: Some(tty::Shell::new("/bin/cat".into(), Vec::new())),
            drain_on_exit: false,
            ..Default::default()
        };
        let window_size = WindowSize {
            num_lines: 4,
            num_cols: 8,
            cell_width: 8,
            cell_height: 16,
        };
        let mut kept = Vec::new();
        let mut reused_pid = None;
        for _ in 0..32 {
            let pty = tty::new(&options, window_size, 0).unwrap();
            let fd = pty.file().as_raw_fd();
            let pid = pty.child().id() as i32;
            kept.push(pty);
            if fd == old_fd {
                reused_pid = Some(pid);
                break;
            }
        }
        let fg = unsafe { zshell_alacritty_foreground_pid(handle) };
        if let Some(new_pid) = reused_pid {
            assert_ne!(
                fg, new_pid,
                "exited terminal queried reused fd {old_fd} belonging to pid {new_pid}"
            );
        }
        assert_eq!(fg, 0, "exited terminal should not report a foreground pid");
        unsafe { zshell_alacritty_mark_exited(handle) };
        assert_eq!(unsafe { zshell_alacritty_foreground_pid(handle) }, 0);
        drop(kept);
        unsafe { zshell_alacritty_free(handle) };
    }

    #[test]
    fn osc_reader_reports_pending_bytes_until_drained() {
        use std::io::Write;
        use std::os::fd::OwnedFd;
        use std::os::unix::net::UnixStream;

        extern "C" fn on_event(_: *mut c_void, _: u32, _: *const u8, _: usize) {}

        let (read_stream, mut write_stream) = UnixStream::pair().unwrap();
        let read_file = File::from(OwnedFd::from(read_stream));
        let shared = Arc::new(FairMutex::new(Shared {
            theme: theme(),
            window_size: WindowSize {
                num_lines: 4,
                num_cols: 8,
                cell_width: 8,
                cell_height: 16,
            },
            synchronized_update: false,
            synchronized_update_ending: false,
            synchronized_update_deadline: None,
            pending_clipboard: VecDeque::new(),
            next_clipboard_id: 1,
        }));
        let proxy = Proxy {
            callback: on_event,
            context: SwiftContext(std::ptr::null_mut()),
            sender: Arc::new(OnceLock::new()),
            shared,
            grid_revision: Arc::new(AtomicU64::new(0)),
        };
        let mut reader = OscReader {
            inner: read_file,
            interceptor: OscInterceptor::default(),
            scanner: StreamScanner::default(),
            pending: VecDeque::new(),
            proxy,
        };

        assert!(!reader.has_pending());
        write_stream.write_all(b"\x1b]8;;abc").unwrap();
        let mut buf = [0u8; 8];
        assert_eq!(reader.read(&mut buf).unwrap(), 0);
        assert!(!reader.has_pending());

        write_stream.write_all(b"\x07after").unwrap();
        let mut small = [0u8; 6];
        let mut collected = Vec::new();
        let first = reader.read(&mut small).unwrap();
        assert_eq!(first, 6);
        collected.extend_from_slice(&small[..first]);
        assert!(reader.has_pending());

        while reader.has_pending() {
            let count = reader.read(&mut small).unwrap();
            assert!(count > 0);
            collected.extend_from_slice(&small[..count]);
        }
        assert!(!reader.has_pending());
        assert_eq!(collected, b"\x1b]8;;abc\x07after");

        let options = tty::Options {
            shell: Some(tty::Shell::new("/bin/cat".into(), Vec::new())),
            drain_on_exit: false,
            ..Default::default()
        };
        let window_size = WindowSize {
            num_lines: 4,
            num_cols: 8,
            cell_width: 8,
            cell_height: 16,
        };
        let pty = tty::new(&options, window_size, 0).unwrap();
        let master_fd = Arc::new(Mutex::new(Some(pty.file().as_raw_fd())));
        let mut osc_pty = OscPty::new(
            pty,
            Proxy {
                callback: on_event,
                context: SwiftContext(std::ptr::null_mut()),
                sender: Arc::new(OnceLock::new()),
                shared: Arc::new(FairMutex::new(Shared {
                    theme: theme(),
                    window_size,
                    synchronized_update: false,
                    synchronized_update_ending: false,
                    synchronized_update_deadline: None,
                    pending_clipboard: VecDeque::new(),
                    next_clipboard_id: 1,
                })),
                grid_revision: Arc::new(AtomicU64::new(0)),
            },
            master_fd.clone(),
        )
        .unwrap();
        assert!(!osc_pty.has_pending_read());
        osc_pty.reader.pending.extend(b"hi");
        assert!(osc_pty.has_pending_read());
        let mut out = [0u8; 4];
        assert_eq!(osc_pty.reader().read(&mut out).unwrap(), 2);
        assert_eq!(&out[..2], b"hi");
        assert!(!osc_pty.has_pending_read());
        drop(osc_pty);
        assert_eq!(*master_fd.lock().unwrap(), None);
    }

    #[test]
    fn non_drawable_cursor_keeps_ime_anchor() {
        let draw_point = Point::new(Line(1), Column(7));
        let ime_point = Point::new(Line(2), Column(11));
        for (shape, show_cursor, display_offset) in [
            (CursorShape::Hidden, true, 0),
            (CursorShape::Block, false, 0),
            (CursorShape::Block, true, 3),
        ] {
            let positions = snapshot_cursor_positions(
                draw_point,
                ime_point,
                shape,
                show_cursor,
                display_offset,
            );
            assert_eq!(positions.draw, (-1, -1));
            assert_eq!(positions.ime, (2, 11));
        }
    }

    #[test]
    fn find_starts_at_first_or_last_match_and_wraps() {
        let mut terminal = DamageTerminal::new();
        terminal.feed(b"hit\r\nhit\r\nhit\r\n");
        let needle = std::ffi::CString::new("hit").unwrap();

        let count = unsafe { zshell_alacritty_find(terminal.0, needle.as_ptr()) };
        assert_eq!(count, 3);
        assert_eq!(unsafe { zshell_alacritty_find_count(terminal.0) }, 3);

        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 0);
        let selected = unsafe { &*terminal.0 }.term.lock().selection_to_string();
        assert_eq!(selected.as_deref(), Some("hit"));
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 1);
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 2);
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 0);

        let count = unsafe { zshell_alacritty_find(terminal.0, needle.as_ptr()) };
        assert_eq!(count, 3);
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, false) }, 2);
        let selected = unsafe { &*terminal.0 }.term.lock().selection_to_string();
        assert_eq!(selected.as_deref(), Some("hit"));
    }

    #[test]
    fn find_recomputes_after_scroll_resize_and_clear() {
        let mut terminal = DamageTerminal::new();
        terminal.feed(b"hit\r\nhit\r\nhit\r\n");
        let needle = std::ffi::CString::new("hit").unwrap();
        assert_eq!(
            unsafe { zshell_alacritty_find(terminal.0, needle.as_ptr()) },
            3
        );

        // Push the original matches into scrollback and simulate Event::Wakeup.
        terminal.feed(b"1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n7\r\n8\r\n9\r\n10\r\n");
        unsafe { &*terminal.0 }
            .grid_revision
            .fetch_add(1, Ordering::Release);
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 0);
        assert_eq!(
            unsafe { &*terminal.0 }
                .term
                .lock()
                .selection_to_string()
                .as_deref(),
            Some("hit")
        );

        unsafe { zshell_alacritty_resize(terminal.0, 12, 6, 8, 16) };
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, 1);
        assert_eq!(
            unsafe { &*terminal.0 }
                .term
                .lock()
                .selection_to_string()
                .as_deref(),
            Some("hit")
        );

        unsafe { zshell_alacritty_clear(terminal.0) };
        assert_eq!(unsafe { zshell_alacritty_find_step(terminal.0, true) }, -1);
        assert_eq!(unsafe { zshell_alacritty_find_count(terminal.0) }, 0);
        assert!(unsafe { &*terminal.0 }.term.lock().selection.is_none());
    }
}

/// Which viewport rows changed since the last call, resetting the emulator's
/// damage as it goes.
///
/// A wakeup only means bytes arrived, not that the grid moved: a heartbeat, a
/// cursor-position query all wake the host for nothing. And when something
/// *has* changed it is usually one row, so rebuilding every cell's draw instance
/// is almost all waste. Host cursor blink and IME visibility are tracked by Swift.
///
/// Rows rather than the full spans: the renderer caches per row and columns
/// would not let it skip any more work, so carrying them would only widen the
/// FFI. The row list belongs to the handle and is valid until the next call.
///
/// # Safety
/// `handle` must be live and `out` a valid `ZshellDamage`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_take_damage(
    handle: *mut ZshellTerminal,
    out: *mut ZshellDamage,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    terminal.dirty_rows.clear();

    let mut term = terminal.term.lock();
    let cursor = damage_cursor_state(&term);
    let previous_cursor = std::mem::replace(&mut terminal.last_damage_cursor, cursor);
    let mut kind = match term.damage_without_cursor() {
        TermDamage::Full => ZSHELL_DAMAGE_FULL,
        TermDamage::Partial(iter) => {
            for bounds in iter {
                terminal.dirty_rows.push(bounds.line);
            }
            if terminal.dirty_rows.is_empty() {
                ZSHELL_DAMAGE_NONE
            } else {
                ZSHELL_DAMAGE_PARTIAL
            }
        }
    };
    // Cursor style/visibility/color setters do not damage cells in Alacritty.
    // Keep their old and new rows while leaving stationary host blinks clean.
    if kind != ZSHELL_DAMAGE_FULL && previous_cursor != cursor {
        for state in [previous_cursor, cursor].into_iter().flatten() {
            let row = state.point.line.0;
            if row >= 0
                && (row as usize) < term.screen_lines()
                && !terminal.dirty_rows.contains(&(row as usize))
            {
                terminal.dirty_rows.push(row as usize);
            }
        }
        if !terminal.dirty_rows.is_empty() {
            terminal.dirty_rows.sort_unstable();
            kind = ZSHELL_DAMAGE_PARTIAL;
        }
    }
    term.reset_damage();
    drop(term);
    let graphics_revision = terminal.kitty_graphics.lock().revision;
    if graphics_revision != terminal.last_kitty_damage_revision {
        terminal.last_kitty_damage_revision = graphics_revision;
        kind = ZSHELL_DAMAGE_FULL;
        terminal.dirty_rows.clear();
    }

    *out = ZshellDamage {
        kind,
        rows: terminal.dirty_rows.as_ptr(),
        rows_len: terminal.dirty_rows.len(),
    };
}

/// Fills `out` with the visible grid.
///
/// The cell array belongs to the handle and stays valid only until the next
/// call on it, which keeps a redraw from allocating.
///
/// # Safety
/// `handle` must be live and `out` must be a valid `ZshellSnapshot`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_snapshot(
    handle: *mut ZshellTerminal,
    out: *mut ZshellSnapshot,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let theme = terminal.shared.lock().theme;
    let term = terminal.term.lock();

    let columns = term.columns();
    let screen_lines = term.screen_lines();
    let background = term.colors()[NamedColor::Background as usize]
        .map(pack)
        .unwrap_or(theme.background);

    terminal.cells.clear();
    terminal.cell_text.clear();
    terminal.cells.resize(
        columns * screen_lines,
        ZshellCell {
            ch: u32::from(' '),
            fg: theme.foreground,
            bg: background,
            text_offset: 0,
            text_len: 0,
            flags: 0,
        },
    );

    let content = term.renderable_content();
    let selection = content.selection;
    let colors = content.colors;

    for item in content.display_iter {
        // `display_iter` numbers lines relative to the *display*, not the
        // viewport: scrolled back by N, it yields -N..screen_lines-N. Adding
        // the offset maps that onto viewport rows 0..screen_lines. Dropping
        // the negative half instead would blank exactly the N rows the user
        // just scrolled to.
        let line = item.point.line.0 + content.display_offset as i32;
        let column = item.point.column.0;
        if line < 0 || line as usize >= screen_lines || column >= columns {
            continue;
        }
        let cell = item.cell;
        let mut flags = 0u16;
        let source = cell.flags;
        if source.contains(Flags::INVERSE) {
            flags |= ZSHELL_CELL_INVERSE;
        }
        if source.contains(Flags::BOLD) {
            flags |= ZSHELL_CELL_BOLD;
        }
        if source.contains(Flags::ITALIC) {
            flags |= ZSHELL_CELL_ITALIC;
        }
        if source.intersects(Flags::ALL_UNDERLINES) {
            flags |= ZSHELL_CELL_UNDERLINE;
        }
        if source.contains(Flags::STRIKEOUT) {
            flags |= ZSHELL_CELL_STRIKEOUT;
        }
        if source.contains(Flags::DIM) {
            flags |= ZSHELL_CELL_DIM;
        }
        if source.contains(Flags::HIDDEN) {
            flags |= ZSHELL_CELL_HIDDEN;
        }
        if source.contains(Flags::WIDE_CHAR) {
            flags |= ZSHELL_CELL_WIDE;
        }
        if source.contains(Flags::WRAPLINE) {
            flags |= ZSHELL_CELL_WRAPPED;
        }
        if source.intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER) {
            flags |= ZSHELL_CELL_WIDE_SPACER;
        }
        if selection.is_some_and(|range| range.contains(item.point)) {
            flags |= ZSHELL_CELL_SELECTED;
        }
        if cell.bg != Color::Named(NamedColor::Background) {
            flags |= ZSHELL_CELL_EXPLICIT_BACKGROUND;
        }
        if cell.semantic_zone().is_some_and(|(_, kind)| kind == 0)
            || cell.semantic_anchors().iter().any(|&(_, kind)| kind == 4)
        {
            flags |= ZSHELL_CELL_SEMANTIC_PROMPT;
        }

        let (text_offset, text_len) =
            if let Some(marks) = cell.zerowidth().filter(|marks| !marks.is_empty()) {
                let offset = terminal.cell_text.len();
                let mut encoded = [0; 4];
                terminal
                    .cell_text
                    .extend_from_slice(cell.c.encode_utf8(&mut encoded).as_bytes());
                for mark in marks {
                    terminal
                        .cell_text
                        .extend_from_slice(mark.encode_utf8(&mut encoded).as_bytes());
                }
                let len = terminal.cell_text.len() - offset;
                if offset <= u32::MAX as usize && len <= u16::MAX as usize {
                    (offset as u32, len as u16)
                } else {
                    terminal.cell_text.truncate(offset);
                    (0, 0)
                }
            } else {
                (0, 0)
            };

        terminal.cells[line as usize * columns + column] = ZshellCell {
            ch: u32::from(cell.c),
            fg: resolve(cell.fg, colors, &theme),
            bg: resolve(cell.bg, colors, &theme),
            text_offset,
            text_len,
            flags,
        };
    }

    let cursor = content.cursor;
    let cursor_positions = snapshot_cursor_positions(
        cursor.point,
        term.grid().cursor.point,
        cursor.shape,
        term.mode().contains(TermMode::SHOW_CURSOR),
        content.display_offset,
    );

    *out = ZshellSnapshot {
        cells: terminal.cells.as_ptr(),
        columns,
        rows: screen_lines,
        cursor_line: cursor_positions.draw.0,
        cursor_column: cursor_positions.draw.1,
        ime_cursor_line: cursor_positions.ime.0,
        ime_cursor_column: cursor_positions.ime.1,
        cursor_shape: match cursor.shape {
            CursorShape::Block => 0,
            CursorShape::Underline => 1,
            CursorShape::Beam => 2,
            CursorShape::HollowBlock => 3,
            _ => 0,
        },
        cursor_color: colors[NamedColor::Cursor as usize]
            .map(pack)
            .unwrap_or(theme.cursor),
        background,
        cursor_blinking: term.cursor_style().blinking,
        text: terminal.cell_text.as_ptr(),
        text_len: terminal.cell_text.len(),
        display_offset: content.display_offset,
        total_lines: term.total_lines(),
        screen_lines,
    };
}

/// Fills `out` with visible Kitty image placements. PNG pointers belong to the
/// handle and remain valid until its next FFI call.
///
/// # Safety
/// `handle` must be live and `out` must be a valid `ZshellKittySnapshot`.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_kitty_snapshot(
    handle: *mut ZshellTerminal,
    out: *mut ZshellKittySnapshot,
) {
    if handle.is_null() || out.is_null() {
        return;
    }
    let terminal = &mut *handle;
    let (history_size, display_offset, rows, columns, screen) = {
        let term = terminal.term.lock();
        (
            term.grid().history_size(),
            term.grid().display_offset(),
            term.grid().screen_lines(),
            term.grid().columns(),
            KittyGraphicsScreen::from_alternate_screen(term.mode().contains(TermMode::ALT_SCREEN)),
        )
    };
    let (revision, mut placements) = {
        let graphics = terminal.kitty_graphics.lock();
        (
            graphics.revision,
            graphics
                .state
                .render_placements(history_size, display_offset, rows, columns, screen),
        )
    };
    placements.sort_by(|left, right| {
        left.z_index
            .cmp(&right.z_index)
            .then(left.image_id.cmp(&right.image_id))
            .then(left.placement_id.cmp(&right.placement_id))
            .then(left.placement_serial.cmp(&right.placement_serial))
    });

    terminal.kitty_placements.clear();
    terminal.kitty_images.clear();
    terminal.kitty_placements.reserve(placements.len());
    terminal.kitty_images.reserve(placements.len());
    for placement in placements {
        terminal.kitty_images.push(placement.png);
        let png = terminal
            .kitty_images
            .last()
            .expect("image was retained for the placement");
        terminal.kitty_placements.push(ZshellKittyPlacement {
            placement_serial: placement.placement_serial,
            image_id: placement.image_id,
            placement_id: placement.placement_id,
            png: png.as_ptr(),
            png_len: png.len(),
            image_width: placement.image_width,
            image_height: placement.image_height,
            image_generation: placement.image_generation,
            viewport_row: placement.viewport_row,
            column: placement.column,
            source_x: placement.source_x,
            source_y: placement.source_y,
            source_width: placement.source_width,
            source_height: placement.source_height,
            display_columns: placement.display_columns,
            display_rows: placement.display_rows,
            occupied_columns: placement.occupied_columns,
            occupied_rows: placement.occupied_rows,
            x_offset: placement.x_offset,
            y_offset: placement.y_offset,
            z_index: placement.z_index,
        });
    }

    *out = ZshellKittySnapshot {
        revision,
        placements: terminal.kitty_placements.as_ptr(),
        placements_len: terminal.kitty_placements.len(),
    };
}

/// Whether the terminal is in an application/alt-screen mode where arrow keys
/// and the keypad take their application forms.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_mode(handle: *mut ZshellTerminal) -> u32 {
    if handle.is_null() {
        return 0;
    }
    let term = (*handle).term.lock();
    let mode = term.mode();
    let mut result = 0u32;
    if mode.contains(TermMode::APP_CURSOR) {
        result |= 1 << 0;
    }
    if mode.contains(TermMode::APP_KEYPAD) {
        result |= 1 << 1;
    }
    if mode.contains(TermMode::ALT_SCREEN) {
        result |= 1 << 2;
    }
    if mode.contains(TermMode::BRACKETED_PASTE) {
        result |= 1 << 3;
    }
    if mode.intersects(TermMode::MOUSE_MODE) {
        result |= 1 << 4;
    }
    if mode.contains(TermMode::FOCUS_IN_OUT) {
        result |= 1 << 5;
    }
    if mode.contains(TermMode::MOUSE_REPORT_CLICK) {
        result |= 1 << 6;
    }
    if mode.contains(TermMode::MOUSE_DRAG) {
        result |= 1 << 7;
    }
    if mode.contains(TermMode::MOUSE_MOTION) {
        result |= 1 << 8;
    }
    if mode.contains(TermMode::SGR_MOUSE) {
        result |= 1 << 9;
    }
    if mode.contains(TermMode::ALTERNATE_SCROLL) {
        result |= 1 << 10;
    }
    result
}

/// Marks the shell as gone so teardown does not wait on a stopped loop.
///
/// # Safety
/// `handle` must be live.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_mark_exited(handle: *mut ZshellTerminal) {
    if handle.is_null() {
        return;
    }
    (*handle).exited = true;
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ZshellCommandPosition {
    pub row: u64,
    pub column: u32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct ZshellCommandRegion {
    pub prompt: ZshellCommandPosition,
    pub input: ZshellCommandPosition,
    pub output: ZshellCommandPosition,
    pub end: ZshellCommandPosition,
}

fn command_position(point: Point, history: usize) -> ZshellCommandPosition {
    ZshellCommandPosition {
        row: (point.line.0 as i64 + history as i64).max(0) as u64,
        column: point.column.0 as u32,
    }
}

/// Copies an owned, bounded JSON snapshot; callers free it with zshell_alacritty_string_free.
/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_records(
    handle: *mut ZshellTerminal,
) -> *mut c_char {
    let Some(handle) = handle.as_ref() else {
        return std::ptr::null_mut();
    };
    let term = handle.term.lock();
    let records: Vec<_> = term.command_records().iter().map(|record| serde_json::json!({
        "blockID": record.id, "command": record.command, "workingDirectory": record.working_directory,
        "startedAtMilliseconds": record.started_at_ms, "finishedAtMilliseconds": record.finished_at_ms,
        "durationNanos": record.duration_ns, "exitCode": record.exit_code,
        "hasLocation": record.location_valid,
    })).collect();
    std::ffi::CString::new(serde_json::to_string(&records).unwrap_or_default())
        .map_or(std::ptr::null_mut(), std::ffi::CString::into_raw)
}

/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_revision(handle: *mut ZshellTerminal) -> u64 {
    handle
        .as_ref()
        .map_or(0, |handle| handle.term.lock().command_revision())
}

/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_region(
    handle: *mut ZshellTerminal,
    id: u64,
    result: *mut ZshellCommandRegion,
) -> bool {
    let (Some(handle), Some(result)) = (handle.as_ref(), result.as_mut()) else {
        return false;
    };
    let term = handle.term.lock();
    let Some(region) = term.command_region(id) else {
        return false;
    };
    let history = term.grid().history_size();
    *result = ZshellCommandRegion {
        prompt: command_position(region.prompt, history),
        input: command_position(region.input, history),
        output: command_position(region.output, history),
        end: command_position(region.end, history),
    };
    true
}

/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_text(
    handle: *mut ZshellTerminal,
    id: u64,
    part: u8,
) -> *mut c_char {
    let Some(handle) = handle.as_ref() else {
        return std::ptr::null_mut();
    };
    if part > 2 {
        return std::ptr::null_mut();
    }
    handle
        .term
        .lock()
        .command_text(id, part)
        .and_then(|text| std::ffi::CString::new(text).ok())
        .map_or(std::ptr::null_mut(), std::ffi::CString::into_raw)
}

/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_reveal(
    handle: *mut ZshellTerminal,
    id: u64,
    select: bool,
) -> bool {
    let Some(handle) = handle.as_ref() else {
        return false;
    };
    let mut term = handle.term.lock();
    let Some(region) = term.command_region(id) else {
        return false;
    };
    let offset = (-region.output.line.0)
        .max(0)
        .min(term.grid().history_size() as i32);
    let current = term.grid().display_offset() as i32;
    term.scroll_display(Scroll::Delta(offset - current));
    if select && region.output != region.end {
        let mut selection = Selection::new(SelectionType::Simple, region.output, Side::Left);
        if region.end.column == Column(term.columns()) {
            selection.update(Point::new(region.end.line, term.last_column()), Side::Right);
        } else {
            selection.update(region.end, Side::Left);
        }
        term.selection = Some(selection);
    }
    true
}

/// # Safety
/// `handle` must be live; any result pointer must be valid for this call.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_command_at(
    handle: *mut ZshellTerminal,
    line: i32,
    column: u32,
) -> u64 {
    let Some(handle) = handle.as_ref() else {
        return 0;
    };
    let term = handle.term.lock();
    let point = Point::new(
        Line(line - term.grid().display_offset() as i32),
        Column(column as usize),
    );
    term.command_records()
        .iter()
        .rev()
        .find_map(|record| {
            let region = term.command_region(record.id)?;
            ((region.prompt.line, region.prompt.column) <= (point.line, point.column)
                && (point.line, point.column) < (region.end.line, region.end.column))
                .then_some(record.id)
        })
        .unwrap_or(0)
}

/// # Safety
/// `text` must be an owned pointer returned by this bridge, freed exactly once.
#[no_mangle]
pub unsafe extern "C" fn zshell_alacritty_string_free(text: *mut c_char) {
    if !text.is_null() {
        drop(std::ffi::CString::from_raw(text));
    }
}
