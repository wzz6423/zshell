use alacritty_terminal::event::EventListener;
use alacritty_terminal::grid::Dimensions;
use alacritty_terminal::index::{Column, Line};
use alacritty_terminal::term::cell::{Cell, Flags};
use alacritty_terminal::term::color::Colors;
use alacritty_terminal::term::Term;
use alacritty_terminal::vte::ansi::{Color, NamedColor, Rgb};

/// Per-cell attributes handed to the renderer. A subset of
/// `alacritty_terminal`'s `Flags` plus Zshell's own `SELECTED`.
pub const ZSHELL_CELL_INVERSE: u16 = 1 << 0;
pub const ZSHELL_CELL_BOLD: u16 = 1 << 1;
pub const ZSHELL_CELL_ITALIC: u16 = 1 << 2;
pub const ZSHELL_CELL_UNDERLINE: u16 = 1 << 3;
pub const ZSHELL_CELL_STRIKEOUT: u16 = 1 << 4;
pub const ZSHELL_CELL_DIM: u16 = 1 << 5;
pub const ZSHELL_CELL_HIDDEN: u16 = 1 << 6;
pub const ZSHELL_CELL_WIDE: u16 = 1 << 7;
pub const ZSHELL_CELL_WIDE_SPACER: u16 = 1 << 8;
pub const ZSHELL_CELL_SELECTED: u16 = 1 << 9;
#[cfg(feature = "renderer")]
pub const ZSHELL_CELL_WRAPPED: u16 = 1 << 10;
pub const ZSHELL_CELL_EXPLICIT_BACKGROUND: u16 = 1 << 11;
pub const ZSHELL_CELL_SEMANTIC_PROMPT: u16 = 1 << 12;

/// A theme in the form the bridge resolves colors against. Zshell owns the
/// palette so Alacritty panes match Ghostty panes exactly.
#[repr(C)]
#[derive(Clone, Copy)]
pub struct ZshellTheme {
    pub palette: [u32; 256],
    pub foreground: u32,
    pub background: u32,
    pub cursor: u32,
}

pub(crate) struct TermSize {
    pub(crate) columns: usize,
    pub(crate) screen_lines: usize,
}

impl Dimensions for TermSize {
    fn total_lines(&self) -> usize {
        self.screen_lines
    }

    fn screen_lines(&self) -> usize {
        self.screen_lines
    }

    fn columns(&self) -> usize {
        self.columns
    }
}

pub(crate) fn pack(rgb: Rgb) -> u32 {
    ((rgb.r as u32) << 16) | ((rgb.g as u32) << 8) | rgb.b as u32
}

pub(crate) fn unpack(value: u32) -> Rgb {
    Rgb {
        r: (value >> 16) as u8,
        g: (value >> 8) as u8,
        b: value as u8,
    }
}

/// Two thirds brightness, matching how terminals conventionally render SGR 2.
pub(crate) fn dim(value: u32) -> u32 {
    let scale = |channel: u32| (channel * 2 / 3) & 0xff;
    (scale((value >> 16) & 0xff) << 16) | (scale((value >> 8) & 0xff) << 8) | scale(value & 0xff)
}

/// Resolves a `Colors` index — which is `NamedColor as usize` — to the theme.
pub(crate) fn color_for_index(index: usize, theme: &ZshellTheme) -> u32 {
    match index {
        0..=255 => theme.palette[index],
        i if i == NamedColor::Foreground as usize => theme.foreground,
        i if i == NamedColor::Background as usize => theme.background,
        i if i == NamedColor::Cursor as usize => theme.cursor,
        i if i == NamedColor::BrightForeground as usize => theme.foreground,
        i if i == NamedColor::DimForeground as usize => dim(theme.foreground),
        i if i >= NamedColor::DimBlack as usize && i <= NamedColor::DimWhite as usize => {
            dim(theme.palette[i - NamedColor::DimBlack as usize])
        }
        _ => theme.foreground,
    }
}

/// OSC 4 / OSC 10-11 overrides win over the theme, exactly as they do in
/// Zshell's Ghostty panes.
pub(crate) fn resolve(color: Color, colors: &Colors, theme: &ZshellTheme) -> u32 {
    match color {
        Color::Spec(rgb) => pack(rgb),
        Color::Indexed(index) => colors[index as usize]
            .map(pack)
            .unwrap_or_else(|| theme.palette[index as usize]),
        Color::Named(named) => {
            let index = named as usize;
            colors[index]
                .map(pack)
                .unwrap_or_else(|| color_for_index(index, theme))
        }
    }
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(crate) enum VtColor {
    #[default]
    Default,
    Ansi(u8),
    Indexed(u8),
    Rgb(Rgb),
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub(crate) struct VtStyle {
    pub(crate) foreground: VtColor,
    pub(crate) background: VtColor,
    pub(crate) flags: u16,
    pub(crate) hyperlink: Option<String>,
}

impl VtStyle {
    pub(crate) fn has_sgr(&self) -> bool {
        self.foreground != VtColor::Default
            || self.background != VtColor::Default
            || self.flags != 0
    }
}

fn vt_color_for(
    color: Color,
    is_foreground: bool,
    flags: &mut u16,
    colors: &Colors,
    theme: &ZshellTheme,
) -> VtColor {
    match color {
        Color::Spec(rgb) => VtColor::Rgb(rgb),
        // Preserve indexed colors unless OSC 4 explicitly overrode the slot.
        Color::Indexed(index) => colors[index as usize]
            .map(VtColor::Rgb)
            .unwrap_or(VtColor::Indexed(index)),
        Color::Named(NamedColor::Foreground | NamedColor::BrightForeground) if is_foreground => {
            VtColor::Default
        }
        Color::Named(NamedColor::DimForeground) if is_foreground => {
            *flags |= ZSHELL_CELL_DIM;
            VtColor::Default
        }
        Color::Named(NamedColor::Background) if !is_foreground => VtColor::Default,
        Color::Named(named) if (named as usize) <= (NamedColor::BrightWhite as usize) => {
            let index = named as u8;
            colors[index as usize]
                .map(VtColor::Rgb)
                .unwrap_or(VtColor::Ansi(index))
        }
        Color::Named(named)
            if is_foreground
                && (NamedColor::DimBlack as usize..=NamedColor::DimWhite as usize)
                    .contains(&(named as usize)) =>
        {
            let index = (named as usize - NamedColor::DimBlack as usize) as u8;
            *flags |= ZSHELL_CELL_DIM;
            colors[index as usize]
                .map(VtColor::Rgb)
                .unwrap_or(VtColor::Ansi(index))
        }
        _ => VtColor::Rgb(unpack(resolve(color, colors, theme))),
    }
}

pub(crate) fn style_for(cell: &Cell, colors: &Colors, theme: &ZshellTheme) -> VtStyle {
    let mut flags = 0;
    for (source, target) in [
        (Flags::BOLD, ZSHELL_CELL_BOLD),
        (Flags::ITALIC, ZSHELL_CELL_ITALIC),
        (Flags::STRIKEOUT, ZSHELL_CELL_STRIKEOUT),
        (Flags::DIM, ZSHELL_CELL_DIM),
        (Flags::HIDDEN, ZSHELL_CELL_HIDDEN),
        (Flags::INVERSE, ZSHELL_CELL_INVERSE),
    ] {
        if cell.flags.contains(source) {
            flags |= target;
        }
    }
    if cell.flags.intersects(Flags::ALL_UNDERLINES) {
        flags |= ZSHELL_CELL_UNDERLINE;
    }
    let foreground = vt_color_for(cell.fg, true, &mut flags, colors, theme);
    let background = vt_color_for(cell.bg, false, &mut flags, colors, theme);
    VtStyle {
        foreground,
        background,
        flags,
        hyperlink: cell.hyperlink().map(|link| link.uri().to_owned()),
    }
}

pub(crate) fn push_sgr(output: &mut Vec<u8>, style: &VtStyle) {
    let mut codes = vec!["0".to_owned()];
    match style.foreground {
        VtColor::Default => {}
        VtColor::Ansi(index @ 0..=7) => codes.push(format!("{}", 30 + index)),
        VtColor::Ansi(index) => codes.push(format!("{}", 90 + (index - 8))),
        VtColor::Indexed(index) => codes.push(format!("38;5;{index}")),
        VtColor::Rgb(rgb) => codes.push(format!("38;2;{};{};{}", rgb.r, rgb.g, rgb.b)),
    }
    match style.background {
        VtColor::Default => {}
        VtColor::Ansi(index @ 0..=7) => codes.push(format!("{}", 40 + index)),
        VtColor::Ansi(index) => codes.push(format!("{}", 100 + (index - 8))),
        VtColor::Indexed(index) => codes.push(format!("48;5;{index}")),
        VtColor::Rgb(rgb) => codes.push(format!("48;2;{};{};{}", rgb.r, rgb.g, rgb.b)),
    }
    for (flag, code) in [
        (ZSHELL_CELL_BOLD, "1"),
        (ZSHELL_CELL_DIM, "2"),
        (ZSHELL_CELL_ITALIC, "3"),
        (ZSHELL_CELL_UNDERLINE, "4"),
        (ZSHELL_CELL_INVERSE, "7"),
        (ZSHELL_CELL_HIDDEN, "8"),
        (ZSHELL_CELL_STRIKEOUT, "9"),
    ] {
        if style.flags & flag != 0 {
            codes.push(code.to_owned());
        }
    }
    output.extend_from_slice(b"\x1b[");
    output.extend_from_slice(codes.join(";").as_bytes());
    output.push(b'm');
}

pub(crate) fn push_hyperlink(output: &mut Vec<u8>, uri: Option<&str>) {
    output.extend_from_slice(b"\x1b]8;;");
    if let Some(uri) = uri {
        output.extend_from_slice(uri.as_bytes());
    }
    output.extend_from_slice(b"\x1b\\");
}

pub(crate) fn cell_has_visible_content(cell: &Cell) -> bool {
    cell.c != ' '
        || cell.zerowidth().is_some_and(|marks| !marks.is_empty())
        || cell.fg != Color::Named(NamedColor::Foreground)
        || cell.bg != Color::Named(NamedColor::Background)
        || cell.flags.intersects(
            Flags::BOLD
                | Flags::ITALIC
                | Flags::ALL_UNDERLINES
                | Flags::STRIKEOUT
                | Flags::DIM
                | Flags::HIDDEN
                | Flags::INVERSE,
        )
        || cell.hyperlink().is_some()
}

/// Serializes screen contents with enough VT state to replay their appearance
/// into either backend. Soft-wrapped rows stay joined so the new terminal can
/// reflow them at its current width.
#[cfg(any(feature = "renderer", test))]
pub(crate) fn serialize_vt<T: EventListener>(
    term: &Term<T>,
    theme: &ZshellTheme,
    scrollback_only: bool,
) -> Vec<u8> {
    let first_line = term.topmost_line();
    let last_line = if scrollback_only {
        Line(-1)
    } else {
        term.bottommost_line()
    };
    serialize_vt_range(term, theme, first_line, last_line, 0, usize::MAX).unwrap()
}

/// Start at a logical line boundary so the first cell never loses its
/// preceding soft-wrapped text, SGR state or hyperlink.
#[cfg(feature = "renderer")]
pub(crate) fn serialize_vt_tail<T: EventListener>(
    term: &Term<T>,
    theme: &ZshellTheme,
    lines: usize,
) -> (Vec<u8>, bool) {
    let top = term.topmost_line();
    let bottom = term.bottommost_line();
    let mut first = bottom;
    let mut remaining = lines;
    while first > top {
        let previous = Line(first.0 - 1);
        if !term.grid()[previous][Column(term.columns() - 1)]
            .flags
            .contains(Flags::WRAPLINE)
        {
            if remaining <= 1 {
                break;
            }
            remaining -= 1;
        }
        first = previous;
    }
    let bytes = serialize_vt_range(term, theme, first, bottom, 0, usize::MAX).unwrap();
    (bytes, first > top)
}

pub(crate) fn serialize_vt_bounded<T: EventListener>(
    term: &Term<T>,
    theme: &ZshellTheme,
    budget: usize,
) -> Vec<u8> {
    // Reserve cursor positioning, then keep newest rows without splitting VT cells.
    let mut remaining = budget.saturating_sub(32);
    if remaining == 0 {
        return Vec::new();
    }
    let mut rows = Vec::new();
    let mut position = Vec::new();
    for line in (term.topmost_line().0..=term.bottommost_line().0)
        .rev()
        .map(Line)
    {
        let serialize = |column| serialize_vt_range(term, theme, line, line, column, remaining);
        let bytes = match serialize(0) {
            Some(bytes) => bytes,
            None if line.0 < 0 => break,
            None => {
                let mut first = 0;
                let mut end = term.columns();
                while first < end {
                    let middle = first + (end - first) / 2;
                    if serialize(middle).is_some() {
                        end = middle;
                    } else {
                        first = middle + 1;
                    }
                }
                while first < term.columns()
                    && term.grid()[line][Column(first)]
                        .flags
                        .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
                {
                    first += 1;
                }
                if first < term.columns() {
                    if let Some(bytes) = serialize(first) {
                        rows.push(bytes);
                        position = format!("\x1b[{};{}H", line.0 + 1, first + 1).into_bytes();
                        break;
                    }
                }
                position = format!("\x1b[{};1H", line.0 + 2).into_bytes();
                break;
            }
        };
        remaining -= bytes.len();
        rows.push(bytes);
    }
    let mut output = position;
    for row in rows.into_iter().rev() {
        output.extend_from_slice(&row);
    }
    if output.ends_with(b"\r\n") {
        output.truncate(output.len() - 2);
    }
    output
}

fn serialize_vt_range<T: EventListener>(
    term: &Term<T>,
    theme: &ZshellTheme,
    first_line: Line,
    last_line: Line,
    first_column: usize,
    budget: usize,
) -> Option<Vec<u8>> {
    if last_line < first_line {
        return Some(Vec::new());
    }

    let colors = term.colors();
    let columns = term.columns();
    let mut output = Vec::new();
    let mut active_style = VtStyle::default();
    let mut active_link: Option<String> = None;

    for line in (first_line.0..=last_line.0).map(Line::from) {
        let row = &term.grid()[line];
        let wrapped = row[Column(columns - 1)].flags.contains(Flags::WRAPLINE);
        let length = if wrapped {
            columns
        } else {
            row[..]
                .iter()
                .rposition(cell_has_visible_content)
                .map_or(0, |column| column + 1)
        };

        for column in first_column..length {
            let cell = &row[Column(column)];
            if cell
                .flags
                .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
            {
                continue;
            }

            let style = style_for(cell, colors, theme);
            if active_link.as_deref() != style.hyperlink.as_deref() {
                if active_link.is_some() {
                    push_hyperlink(&mut output, None);
                }
                if let Some(uri) = style.hyperlink.as_deref() {
                    push_hyperlink(&mut output, Some(uri));
                }
                active_link = style.hyperlink.clone();
            }
            if (
                active_style.foreground,
                active_style.background,
                active_style.flags,
            ) != (style.foreground, style.background, style.flags)
            {
                push_sgr(&mut output, &style);
            }
            active_style = style;

            let mut encoded = [0; 4];
            output.extend_from_slice(cell.c.encode_utf8(&mut encoded).as_bytes());
            for mark in cell.zerowidth().into_iter().flatten() {
                output.extend_from_slice(mark.encode_utf8(&mut encoded).as_bytes());
            }
            if output.len() > budget {
                return None;
            }
        }

        if !wrapped {
            if active_link.take().is_some() {
                push_hyperlink(&mut output, None);
            }
            if active_style.has_sgr() {
                output.extend_from_slice(b"\x1b[0m");
            }
            active_style = VtStyle::default();
            output.extend_from_slice(b"\r\n");
        }
    }
    if active_link.is_some() {
        push_hyperlink(&mut output, None);
    }
    if active_style.has_sgr() {
        output.extend_from_slice(b"\x1b[0m");
    }
    (output.len() <= budget).then_some(output)
}
