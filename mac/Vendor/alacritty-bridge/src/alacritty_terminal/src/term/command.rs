use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::ops::Range;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use super::{Cell, Flags, Term, TermMode};
use crate::event::{Event, EventListener};
use crate::grid::Dimensions;
use crate::index::{Column, Line, Point};

const MAX_RECORDS: usize = 2_000;
const MAX_COMMAND_BYTES: usize = 16_384;

#[derive(Clone, Debug)]
pub struct CommandRecord {
    pub id: u64,
    pub command: String,
    pub working_directory: Option<String>,
    pub started_at_ms: u64,
    pub finished_at_ms: Option<u64>,
    pub duration_ns: Option<u64>,
    pub exit_code: Option<i32>,
    pub location_valid: bool,
    end_inclusive: bool,
    started: Instant,
}

#[derive(Clone, Copy, Debug)]
pub struct CommandRegion {
    pub prompt: Point,
    pub input: Point,
    pub output: Point,
    pub end: Point,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
enum CompletedEndBound {
    #[default]
    Empty,
    Known(Point),
    Unknown,
}

#[derive(Default)]
pub(super) struct CommandBlocks {
    pub zone: Option<(u64, u8)>,
    next_id: u64,
    pending: Option<u64>,
    active: Option<u64>,
    records: VecDeque<CommandRecord>,
    directory: Option<String>,
    revision: u64,
    pub grid_revision: u64,
    completed_end_bound: CompletedEndBound,
    anchors: RefCell<(u64, HashMap<u64, [Option<Point>; 4]>)>,
}

impl CommandBlocks {
    pub(super) fn invalidate_completed_end_bound(&mut self) {
        if matches!(self.completed_end_bound, CompletedEndBound::Known(_)) {
            self.completed_end_bound = CompletedEndBound::Unknown;
        }
    }

    pub(super) fn invalidate_completed_end_bound_for_raw_grid(&mut self) {
        if self
            .records
            .iter()
            .any(|record| record.finished_at_ms.is_some() && record.location_valid)
        {
            self.completed_end_bound = CompletedEndBound::Unknown;
        }
    }

    pub(super) fn invalidate_completed_end_bound_from(&mut self, start: Point) {
        if let CompletedEndBound::Known(max_end) = self.completed_end_bound {
            if (start.line, start.column) <= (max_end.line, max_end.column) {
                self.completed_end_bound = CompletedEndBound::Unknown;
            }
        }
    }

    pub(super) fn scroll_down(&mut self, region: &Range<Line>, lines: usize) {
        if let CompletedEndBound::Known(mut point) = self.completed_end_bound {
            if region.contains(&point.line) {
                point.line += lines;
                if point.line >= region.end {
                    self.completed_end_bound = CompletedEndBound::Unknown;
                } else {
                    self.completed_end_bound = CompletedEndBound::Known(point);
                }
            }
        }
    }

    pub(super) fn scroll_up(&mut self, region: &Range<Line>, lines: usize, topmost_line: Line) {
        if let CompletedEndBound::Known(mut point) = self.completed_end_bound {
            if point.line < region.end && (region.start == 0 || point.line >= region.start) {
                point.line -= lines;
                if region.start != 0 {
                    if point.line < region.start {
                        self.completed_end_bound = CompletedEndBound::Unknown;
                    } else {
                        self.completed_end_bound = CompletedEndBound::Known(point);
                    }
                } else if point.line < topmost_line {
                    self.completed_end_bound = CompletedEndBound::Empty;
                } else {
                    self.completed_end_bound = CompletedEndBound::Known(point);
                }
            }
        }
    }
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis()
        .min(u64::MAX as u128) as u64
}

pub(super) fn decode_percent(value: &str, max_bytes: usize) -> Option<String> {
    if value.len() > max_bytes * 3 {
        return None;
    }
    let mut bytes = Vec::with_capacity(value.len().min(max_bytes));
    let mut input = value.as_bytes().iter().copied();
    while let Some(byte) = input.next() {
        let byte = if byte == b'%' {
            let high = char::from(input.next()?).to_digit(16)?;
            let low = char::from(input.next()?).to_digit(16)?;
            (high * 16 + low) as u8
        } else {
            byte
        };
        if bytes.len() == max_bytes {
            break;
        }
        bytes.push(byte);
    }
    // Truncate only a partial final scalar, never replace invalid command bytes.
    while std::str::from_utf8(&bytes).is_err() && !bytes.is_empty() {
        if let Err(error) = std::str::from_utf8(&bytes) {
            if error.error_len().is_some() {
                return None;
            }
        }
        bytes.pop();
    }
    String::from_utf8(bytes).ok()
}

impl<T> Term<T> {
    pub fn command_records(&self) -> &VecDeque<CommandRecord> {
        &self.command_blocks.records
    }
    pub fn command_revision(&self) -> u64 {
        self.command_blocks.revision
    }

    pub fn invalidate_command_locations(&mut self) {
        for record in &mut self.command_blocks.records {
            record.location_valid = false;
        }
        self.command_blocks.pending = None;
        self.command_blocks.zone = None;
        self.command_blocks.completed_end_bound = CompletedEndBound::Empty;
        self.command_blocks.revision = self.command_blocks.revision.wrapping_add(1);
    }

    fn resolve_max_completed_end(&mut self) -> Option<Point> {
        match self.command_blocks.completed_end_bound {
            CompletedEndBound::Empty => None,
            CompletedEndBound::Known(max_end) => Some(max_end),
            CompletedEndBound::Unknown => {
                let max_end = self
                    .command_blocks
                    .records
                    .iter()
                    .filter(|record| record.finished_at_ms.is_some() && record.location_valid)
                    .filter_map(|record| {
                        self.find_command_anchors(record.id)[3].map(|mut end| {
                            if record.end_inclusive {
                                end.column += 1;
                            }
                            end
                        })
                    })
                    .max_by_key(|point| (point.line, point.column));
                self.command_blocks.completed_end_bound = match max_end {
                    Some(point) => CompletedEndBound::Known(point),
                    None => CompletedEndBound::Empty,
                };
                max_end
            }
        }
    }

    pub(super) fn invalidate_command_range(&mut self, start: Point, end: Point) {
        if self.mode.contains(TermMode::ALT_SCREEN) {
            return;
        }
        let key = |point: Point| (point.line, point.column);
        // Completed command regions are half-open [prompt, end). Any edit
        // starting at or after the highest completed end cannot overlap them.
        let Some(max_end) = self.resolve_max_completed_end() else {
            return;
        };
        if key(start) >= key(max_end) {
            return;
        }
        let mut invalidated = Vec::new();
        let mut remaining_max_end: Option<Point> = None;
        for (index, record) in self.command_blocks.records.iter().enumerate() {
            if record.finished_at_ms.is_none() || !record.location_valid {
                continue;
            }
            // An out-of-order intermediate anchor can make the region temporarily
            // unresolvable. The end still bounds future writes if the region recovers.
            let [prompt, _, _, Some(mut region_end)] = self.find_command_anchors(record.id) else {
                continue;
            };
            if record.end_inclusive {
                region_end.column += 1;
            }
            if key(start) < key(region_end) && prompt.is_some_and(|prompt| key(end) >= key(prompt))
            {
                invalidated.push(index);
            } else {
                remaining_max_end = Some(match remaining_max_end {
                    Some(current) if key(current) >= key(region_end) => current,
                    _ => region_end,
                });
            }
        }
        self.command_blocks.completed_end_bound = match remaining_max_end {
            Some(point) => CompletedEndBound::Known(point),
            None => CompletedEndBound::Empty,
        };
        if invalidated.is_empty() {
            return;
        }
        for index in invalidated {
            self.command_blocks.records[index].location_valid = false;
        }
        self.command_blocks.revision = self.command_blocks.revision.wrapping_add(1);
    }

    fn command_anchor(&mut self, id: u64, kind: u8) {
        // Blank boundary cells count as occupied so native reflow retains them.
        self.grid.cursor_cell().add_semantic_anchor((id, kind));
        self.command_blocks.grid_revision = self.command_blocks.grid_revision.wrapping_add(1);
    }

    pub(super) fn mark_prompt_continuation(&mut self) {
        if self.mode.contains(TermMode::ALT_SCREEN) {
            if self.alt_prompt {
                self.grid.cursor_cell().add_semantic_anchor((0, 4));
            }
            return;
        }
        if let Some((id, kind)) = self.command_blocks.zone {
            if kind <= 1 {
                self.command_anchor(id, 4);
            }
        }
    }

    fn find_command_anchors(&self, id: u64) -> [Option<Point>; 4] {
        if self.mode.contains(TermMode::ALT_SCREEN) {
            return [None; 4];
        }
        let mut cache = self.command_blocks.anchors.borrow_mut();
        if cache.0 != self.command_blocks.grid_revision {
            cache.1.clear();
            for line in
                (-(self.grid.history_size() as i32)..self.grid.screen_lines() as i32).map(Line)
            {
                for column in (0..self.grid.columns()).map(Column) {
                    for &(block, kind) in self.grid[line][column].semantic_anchors() {
                        if kind < 4 {
                            cache.1.entry(block).or_insert([None; 4])[kind as usize] =
                                Some(Point::new(line, column));
                        }
                    }
                }
            }
            cache.0 = self.command_blocks.grid_revision;
        }
        cache.1.get(&id).copied().unwrap_or([None; 4])
    }

    pub fn command_region(&self, id: u64) -> Option<CommandRegion> {
        let record = self
            .command_blocks
            .records
            .iter()
            .find(|record| record.id == id && record.location_valid)?;
        let [prompt, input, output, end] = self.find_command_anchors(id);
        let end = if record.finished_at_ms.is_some() {
            let mut end = end?;
            if record.end_inclusive {
                end.column += 1;
            }
            end
        } else {
            self.grid.cursor.point
        };
        let region = CommandRegion {
            prompt: prompt?,
            input: input?,
            output: output?,
            end,
        };
        let key = |point: Point| (point.line, point.column);
        (key(region.prompt) <= key(region.input)
            && key(region.input) <= key(region.output)
            && key(region.output) <= key(region.end))
        .then_some(region)
    }

    pub fn command_text(&self, id: u64, part: u8) -> Option<String> {
        let region = self.command_region(id)?;
        if part == 0 {
            return self
                .command_blocks
                .records
                .iter()
                .find(|record| record.id == id)
                .map(|record| record.command.clone());
        }
        let start = if part == 1 {
            region.output
        } else {
            region.prompt
        };
        let end = region.end;
        if start == end {
            return Some(String::new());
        }
        let end = if end.column.0 > 0 {
            Point::new(end.line, end.column - 1)
        } else if end.line > start.line {
            Point::new(end.line - 1, Column(self.grid.columns() - 1))
        } else {
            return Some(String::new());
        };
        Some(self.bounds_to_string(start, end))
    }

    fn input_text(&self, id: u64) -> String {
        let mut text = String::new();
        let mut previous_line: Option<Line> = None;
        for line in (-(self.grid.history_size() as i32)..self.grid.screen_lines() as i32).map(Line)
        {
            for column in (0..self.grid.columns()).map(Column) {
                let cell: &Cell = &self.grid[line][column];
                if cell.semantic_zone() != Some((id, 1)) {
                    continue;
                }
                if let Some(previous) = previous_line {
                    if previous != line
                        && !self.grid[previous][Column(self.grid.columns() - 1)]
                            .flags
                            .contains(Flags::WRAPLINE)
                    {
                        text.push('\n');
                    }
                }
                previous_line = Some(line);
                if !cell
                    .flags
                    .intersects(Flags::WIDE_CHAR_SPACER | Flags::LEADING_WIDE_CHAR_SPACER)
                {
                    text.push(cell.c);
                    for character in cell.zerowidth().into_iter().flatten() {
                        text.push(*character);
                    }
                }
                if text.len() >= MAX_COMMAND_BYTES {
                    return text;
                }
            }
        }
        text.trim_end_matches(['\r', '\n']).to_owned()
    }
}

impl<T: EventListener> Term<T> {
    pub(super) fn record_working_directory(&mut self, uri: &str) {
        let path = uri
            .strip_prefix("file://")
            .and_then(|value| value.find('/').map(|index| &value[index..]))
            .unwrap_or(uri);
        self.command_blocks.directory = decode_percent(path, 4_096)
            .filter(|path| path.starts_with('/') && !path.chars().any(char::is_control));
    }

    pub(super) fn record_semantic_prompt(&mut self, params: &[&[u8]]) {
        let Some(action) = params
            .first()
            .filter(|value| value.len() == 1)
            .map(|value| value[0])
        else {
            return;
        };
        // Semantic prompt flags affect rendering even without any adjacent text.
        self.damage_cursor();
        if self.mode.contains(TermMode::ALT_SCREEN) {
            // Alternate-screen prompt styling must not create shell-history records.
            match action {
                b'A' | b'N' | b'P' => {
                    self.alt_prompt = true;
                    self.grid.cursor_cell().add_semantic_anchor((0, 4));
                }
                b'C' | b'D' => {
                    self.alt_prompt = false;
                    if action == b'C' && self.grid.cursor.point.column == Column(0) {
                        let line = self.grid.cursor.point.line;
                        for column in (0..self.grid.columns()).map(Column) {
                            let cell = &mut self.grid[line][column];
                            let anchors = cell
                                .semantic_anchors()
                                .iter()
                                .copied()
                                .filter(|&(_, kind)| kind != 4)
                                .collect();
                            cell.set_semantic_anchors(anchors);
                        }
                    }
                }
                _ => {}
            }
            return;
        }
        let exit_code = if action == b'D' {
            params
                .get(1)
                .and_then(|value| std::str::from_utf8(value).ok())
                .and_then(|value| value.parse().ok())
        } else {
            None
        };
        match action {
            b'A' | b'N' => {
                let id = self.command_blocks.pending.unwrap_or_else(|| {
                    self.command_blocks.next_id =
                        self.command_blocks.next_id.wrapping_add(1).max(1);
                    self.command_blocks.next_id
                });
                self.command_blocks.pending = Some(id);
                self.command_blocks.zone = Some((id, 0));
                self.command_anchor(id, 0);
                self.command_anchor(id, 4);
            }
            b'P' => {
                let id = self.command_blocks.pending.unwrap_or(0);
                self.command_blocks.zone = Some((id, 0));
                // Kind 4 marks continuation prompts without replacing the
                // command's initial prompt anchor used by history navigation.
                self.command_anchor(id, 4);
            }
            b'B' | b'I' => {
                if let Some(id) = self.command_blocks.pending {
                    self.command_anchor(id, 1);
                    self.command_blocks.zone = Some((id, 1));
                } else {
                    self.command_blocks.zone = None;
                }
            }
            b'C' => {
                // Fish ends its prompt after moving to column zero on the
                // next row. Preserve history anchors, but unmark that output row.
                if self.grid.cursor.point.column == Column(0) {
                    let line = self.grid.cursor.point.line;
                    for column in (0..self.grid.columns()).map(Column) {
                        let cell = &mut self.grid[line][column];
                        if cell.semantic_zone().is_some_and(|(_, kind)| kind == 0) {
                            cell.set_semantic_zone(None);
                        }
                        let anchors = cell
                            .semantic_anchors()
                            .iter()
                            .copied()
                            .filter(|&(_, kind)| kind != 4)
                            .collect();
                        cell.set_semantic_anchors(anchors);
                    }
                }
                if self.command_blocks.active.is_some() {
                    return;
                }
                if let Some(id) = self.command_blocks.pending.take() {
                    let command = params
                        .iter()
                        .find_map(|value| {
                            std::str::from_utf8(value)
                                .ok()?
                                .strip_prefix("cmdline_url=")
                        })
                        .and_then(|value| decode_percent(value, MAX_COMMAND_BYTES))
                        .unwrap_or_else(|| self.input_text(id));
                    self.command_anchor(id, 2);
                    self.command_blocks.zone = None;
                    self.command_blocks.active = Some(id);
                    self.command_blocks.records.push_back(CommandRecord {
                        id,
                        command,
                        working_directory: self.command_blocks.directory.clone(),
                        started_at_ms: now_ms(),
                        finished_at_ms: None,
                        duration_ns: None,
                        exit_code: None,
                        location_valid: true,
                        end_inclusive: false,
                        started: Instant::now(),
                    });
                    while self.command_blocks.records.len() > MAX_RECORDS {
                        self.command_blocks.records.pop_front();
                    }
                    self.command_blocks.revision = self.command_blocks.revision.wrapping_add(1);
                    self.event_proxy.send_event(Event::CommandRecordsChanged);
                }
            }
            b'D' => {
                if let Some(id) = self.command_blocks.active.take() {
                    let mut end = self.grid.cursor.point;
                    let end_inclusive = self.grid.cursor.input_needs_wrap;
                    if end_inclusive {
                        end.column += 1;
                    }
                    self.command_anchor(id, 3);
                    let mut location_valid = false;
                    if let Some(record) = self
                        .command_blocks
                        .records
                        .iter_mut()
                        .find(|record| record.id == id)
                    {
                        record.finished_at_ms = Some(now_ms());
                        record.duration_ns =
                            Some(record.started.elapsed().as_nanos().min(u64::MAX as u128) as u64);
                        record.exit_code = exit_code;
                        record.end_inclusive = end_inclusive;
                        location_valid = record.location_valid;
                    }
                    if location_valid {
                        match self.command_blocks.completed_end_bound {
                            CompletedEndBound::Empty => {
                                self.command_blocks.completed_end_bound =
                                    CompletedEndBound::Known(end);
                            }
                            CompletedEndBound::Known(current) => {
                                if (end.line, end.column) > (current.line, current.column) {
                                    self.command_blocks.completed_end_bound =
                                        CompletedEndBound::Known(end);
                                }
                            }
                            CompletedEndBound::Unknown => {}
                        }
                    }
                    self.command_blocks.zone = None;
                    self.command_blocks.revision = self.command_blocks.revision.wrapping_add(1);
                    self.event_proxy.send_event(Event::CommandRecordsChanged);
                }
            }
            _ => return,
        }
        if matches!(action, b'A' | b'B' | b'C' | b'D') {
            self.event_proxy
                .send_event(Event::SemanticPrompt { action, exit_code });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::event::VoidListener;
    use crate::term::{test::TermSize, Config};
    use crate::vte::ansi::Processor;

    fn terminal() -> (Term<VoidListener>, Processor) {
        (
            Term::new(Config::default(), &TermSize::new(24, 4), VoidListener),
            Processor::new(),
        )
    }

    #[test]
    fn completed_output_includes_the_pending_wrap_cell_after_reflow() {
        for length in [23, 24, 25, 48] {
            let (mut term, mut parser) = terminal();
            parser.advance(
                &mut term,
                b"\x1b]133;A\x07> \x1b]133;B\x07printf width\r\n\x1b]133;C\x07",
            );
            let expected = "Z".repeat(length);
            parser.advance(&mut term, expected.as_bytes());
            parser.advance(&mut term, b"\x1b]133;D;0\x07");
            let id = term.command_records()[0].id;
            assert_eq!(term.command_text(id, 1).as_deref(), Some(expected.as_str()));
            parser.advance(&mut term, b"\x1b[1m\x1b[7m%\x1b[27m\x1b[0m                       \r \r\x1b]133;A\x07\x1b[J> \x1b]133;B\x07");
            assert_eq!(term.command_text(id, 1).as_deref(), Some(expected.as_str()));
            for columns in [16, 32, 24] {
                term.resize(TermSize::new(columns, 8));
                assert_eq!(term.command_text(id, 1).as_deref(), Some(expected.as_str()));
            }
        }
    }

    #[test]
    fn metadata_uses_native_osc_boundaries_and_execution_directory() {
        let (mut term, mut parser) = terminal();
        parser.advance(&mut term, b"\x1b]7;file://localhost/tmp/first%20directory\x07\x1b]133;A\x07PROMPT> \x1b]133;B\x07echo actual\r\n\x1b]133;C;cmdline_url=printf%20%27hello%3B%E4%BD%A0%E5%A5%BD%27%0Afalse\x07result\r\n\x1b]7;file://localhost/tmp/new\x07\x1b]133;D;7\x07");
        let record = &term.command_records()[0];
        assert_eq!(record.command, "printf 'hello;你好'\nfalse");
        assert_eq!(
            record.working_directory.as_deref(),
            Some("/tmp/first directory")
        );
        assert_eq!(record.exit_code, Some(7));
        assert!(record.finished_at_ms.unwrap() >= record.started_at_ms);
        assert!(record.duration_ns.is_some());
        assert_eq!(term.command_text(record.id, 1).as_deref(), Some("result"));
    }

    #[test]
    fn location_survives_scroll_and_reflow_and_erasure_invalidates_it() {
        let (mut term, mut parser) = terminal();
        parser.advance(&mut term, b"\x1b]133;A\x07> \x1b]133;B\x07echo abcdefghijklmnop\r\n\x1b]133;C\x07abcdefghijklmnop\r\n\x1b]133;D;0\x07");
        let id = term.command_records()[0].id;
        let before = term.command_text(id, 1).unwrap();
        parser.advance(&mut term, b"one\r\ntwo\r\nthree\r\nfour\r\nfive\r\n");
        assert_eq!(term.command_text(id, 1).unwrap(), before);
        for columns in [8, 40, 12, 24] {
            term.resize(TermSize::new(columns, 4));
            assert_eq!(
                term.command_text(id, 1).unwrap(),
                before,
                "columns={columns}"
            );
        }
        term.invalidate_command_locations();
        term.grid_mut().clear_history();
        assert!(term.command_region(id).is_none());
    }

    #[test]
    fn streaming_output_does_not_scan_completed_command_anchors() {
        let mut term = Term::new(Config::default(), &TermSize::new(100, 24), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(&mut term, b"\x1b]133;A\x07> \x1b]133;B\x07echo previous\r\n\x1b]133;C;cmdline_url=echo%20previous\x07previous\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07make update\r\n\x1b]133;C;cmdline_url=make%20update\x07");
        let anchor_revision = term.command_blocks.anchors.borrow().0;
        let line = format!(
            "SwiftCompile normal arm64 /tmp/Source.swift {}\r\n",
            "-I /tmp/Products/Debug/include ".repeat(6)
        );
        parser.advance(&mut term, line.repeat(256).as_bytes());
        assert_eq!(
            term.command_blocks.anchors.borrow().0,
            anchor_revision,
            "fresh output must not scan scrollback to resolve completed command locations"
        );
        assert!(term.command_records()[0].location_valid);
    }

    #[test]
    fn scrolling_then_overwriting_completed_output_invalidates_location() {
        let (mut term, mut parser) = terminal();
        parser.advance(&mut term, b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C;cmdline_url=echo%20one\x07result\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07make update\r\n\x1b]133;C;cmdline_url=make%20update\x07one\r\n");
        let id = term.command_records()[0].id;
        assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));
        parser.advance(&mut term, b"\x1b[1;1Hreplacement");
        assert!(term.command_region(id).is_none());
    }

    #[test]
    fn alternate_screen_scroll_keeps_primary_command_bound() {
        let (mut term, mut parser) = terminal();
        parser.advance(&mut term, b"\x1b]133;A\x07> \x1b]133;B\x07make update\r\n\x1b]133;C;cmdline_url=make%20update\x07output\r\n\x1b]133;D;0\x07");
        let id = term.command_records()[0].id;
        let previous = term.command_blocks.completed_end_bound;
        parser.advance(&mut term, b"\x1b[?1049h");
        parser.advance(&mut term, b"tui\r\n".repeat(10).as_slice());
        parser.advance(&mut term, b"\x1b[2T\x1b[?1049l");
        assert_eq!(term.command_blocks.completed_end_bound, previous);
        assert_eq!(term.command_text(id, 1).as_deref(), Some("output"));
    }

    #[test]
    fn zle_prompt_redraw_keeps_pending_and_completed_boundary_cells() {
        let (mut term, mut parser) = terminal();
        parser.advance(&mut term, b"\x1b]133;A\x07\x1b[J> \x1b[K\x1b]133;B\x07echo one\r\n\x1b]133;C;cmdline_url=echo%20one\x07result\r\n\x1b]133;D;0\x07\x1b]133;A\x07\x1b[J> \x1b[K\x1b]133;B\x07");
        let id = term.command_records()[0].id;
        assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));
        parser.advance(&mut term, b"echo two\r\n\x1b]133;C;cmdline_url=echo%20two\x07second\r\n\x1b]133;D;0\x07\x1b]133;A\x07\x1b[J> \x1b[K\x1b]133;B\x07");
        assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));
        let second = term.command_records()[1].id;
        assert_eq!(term.command_text(second, 1).as_deref(), Some("second"));
    }

    #[test]
    fn overwritten_and_erased_output_cannot_keep_a_live_token() {
        for rewrite in [
            b"\x1b[2;1Hreplacement".as_slice(),
            b"\x1b[2;1H\x1b[2K".as_slice(),
            b"\x1b[2;1H\x1b[J".as_slice(),
            b"\x1b[2;6H\x1b[1J".as_slice(),
            b"\x1b[2;3H\x1b[2P".as_slice(),
            b"\x1b[2;3H\x1b[2@".as_slice(),
            b"\x1b[2;1H\x1b[M".as_slice(),
            b"\x1b[2;1H\x1b[L".as_slice(),
        ] {
            let (mut term, mut parser) = terminal();
            parser.advance(&mut term, b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07");
            let id = term.command_records()[0].id;
            assert!(term.command_region(id).is_some());
            parser.advance(&mut term, rewrite);
            assert!(term.command_region(id).is_none());
            assert_eq!(term.command_records()[0].command, "echo one");
        }
    }

    #[test]
    fn synchronized_updates_commit_command_boundaries_with_grid() {
        let (mut term, mut parser) = terminal();
        parser.advance(
            &mut term,
            b"\x1b[?2026h\x1b]133;A\x07> \x1b]133;B\x07false\r\n\x1b]133;C\x07\x1b]133;D;17\x07",
        );
        assert!(term.command_records().is_empty());
        parser.advance(&mut term, b"\x1b[?2026l");
        assert_eq!(term.command_records()[0].exit_code, Some(17));
    }

    #[test]
    fn in_place_progress_updates_and_zle_redraws_do_not_scan_anchors() {
        let mut term = Term::new(Config::default(), &TermSize::new(80, 12), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo previous\r\n\x1b]133;C;cmdline_url=echo%20previous\x07previous\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07cargo build\r\n\x1b]133;C;cmdline_url=cargo%20build\x07Building 0%",
        );
        let first_id = term.command_records()[0].id;
        let anchor_revision = term.command_blocks.anchors.borrow().0;
        let grid_revision = term.command_blocks.grid_revision;

        for percent in 1..=20 {
            let tick = format!("\rBuilding {percent}%   \r\x1b[KBuilding {percent}%");
            parser.advance(&mut term, tick.as_bytes());
        }
        // Cursor moves, anchor-preserving cell writes, and erase_chars must not bump grid_revision.
        parser.advance(&mut term, b"\x1b[3D\x1b[2Xok");
        assert_eq!(term.command_blocks.grid_revision, grid_revision);
        assert_eq!(
            term.command_blocks.anchors.borrow().0,
            anchor_revision,
            "in-place progress updates must not scan scrollback anchors"
        );

        // Finish the running command and exercise ZLE prompt redraws (\x1b[J, \x1b[K, \r, ICH/DCH).
        parser.advance(
            &mut term,
            b"\r\n\x1b]133;D;0\x07\x1b]133;A\x07\x1b[J> \x1b[K\x1b]133;B\x07echo draft\r\x1b[J> \x1b[Kecho final\x1b[3D\x1b[1P\x1b[1@x",
        );
        assert_eq!(
            term.command_blocks.anchors.borrow().0,
            anchor_revision,
            "ZLE prompt redraws after completed commands must not scan scrollback anchors"
        );
        assert!(term.command_records()[0].location_valid);
        assert_eq!(term.command_text(first_id, 1).as_deref(), Some("previous"));
    }

    #[test]
    fn scrolled_output_interleaved_with_in_place_edits_does_not_scan_anchors() {
        // Case 1: completed command remains in scrollback while scrolling + \r\x1b[K run.
        let mut term = Term::new(Config::default(), &TermSize::new(80, 8), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo first\r\n\x1b]133;C;cmdline_url=echo%20first\x07first\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07make\r\n\x1b]133;C;cmdline_url=make\x07",
        );
        let first_id = term.command_records()[0].id;
        let anchor_revision = term.command_blocks.anchors.borrow().0;
        for step in 0..64 {
            let chunk = format!("line {step}\r\n\rprogress {step}\r\x1b[Kdone {step}\r\n");
            parser.advance(&mut term, chunk.as_bytes());
        }
        assert_eq!(
            term.command_blocks.anchors.borrow().0,
            anchor_revision,
            "scrolled output interleaved with \\r\\x1b[K must not scan anchors"
        );
        assert!(term.command_records()[0].location_valid);
        assert_eq!(term.command_text(first_id, 1).as_deref(), Some("first"));

        // Case 2: completed command scrolls completely past history limit.
        let config = Config {
            scrolling_history: 4,
            ..Config::default()
        };
        let mut small = Term::new(config, &TermSize::new(40, 4), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut small,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo old\r\n\x1b]133;C;cmdline_url=echo%20old\x07old\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07run\r\n\x1b]133;C;cmdline_url=run\x07",
        );
        let small_anchor_revision = small.command_blocks.anchors.borrow().0;
        for step in 0..20 {
            let chunk = format!("scroll {step}\r\n\r\x1b[Ktick {step}\r\n");
            parser.advance(&mut small, chunk.as_bytes());
        }
        assert_eq!(
            small.command_blocks.anchors.borrow().0,
            small_anchor_revision,
            "evicted completed commands must not trigger rescans on subsequent \\r\\x1b[K"
        );
        assert!(small
            .command_region(small.command_records()[0].id)
            .is_none());
    }

    #[test]
    fn write_before_prompt_on_the_same_row_keeps_location() {
        let (mut term, mut parser) = terminal();
        parser.advance(
            &mut term,
            b"\x1b[2;8H\x1b]133;A\x07> \x1b]133;B\x07:\x1b]133;C;cmdline_url=:\x07ok\x1b]133;D;0\x07",
        );
        let id = term.command_records()[0].id;
        parser.advance(&mut term, b"\x1b[2;1H\x1b[7X\x1b]133;P\x07x");
        assert_eq!(term.command_text(id, 1).as_deref(), Some("ok"));
        parser.advance(&mut term, b"\x1b[2;11H!");
        assert!(term.command_region(id).is_none());
    }

    #[test]
    fn clearing_duplicate_input_anchor_keeps_completed_end_bound() {
        let (mut term, mut parser) = terminal();
        parser.advance(
            &mut term,
            b"\x1b[1;8H\x1b]133;A\x07> \x1b]133;B\x07:\x1b[4;1H\x1b]133;B\x07\x1b[2;1H\x1b]133;C;cmdline_url=:\x07ok\r\n\x1b]133;D;0\x07",
        );
        let id = term.command_records()[0].id;
        assert!(term.command_region(id).is_none());
        parser.advance(&mut term, b"\x1b[1;1H!\x1b[3;1H\x1b[J");
        assert_eq!(term.command_text(id, 1).as_deref(), Some("ok"));
        parser.advance(&mut term, b"\x1b[2;1H!");
        assert!(term.command_region(id).is_none());
    }

    #[test]
    fn editing_completed_command_boundaries_invalidates_accurately() {
        // Output with trailing newline: end anchor is at (Line(2), Column(0)).
        for invalidating in [
            b"\x1b[2;6H!".as_slice(),
            b"\x1b[2;6H\x1b[K".as_slice(),
            b"\x1b[2;6H\x1b[1X".as_slice(),
        ] {
            let (mut term, mut parser) = terminal();
            parser.advance(
                &mut term,
                b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07",
            );
            let id = term.command_records()[0].id;
            let anchor_revision = term.command_blocks.anchors.borrow().0;
            // Editing at exact exclusive end (Line(2), Column(0)) keeps the command valid without scanning.
            parser.advance(&mut term, b"\x1b[3;1H\x1b[K\x1b[1Xnext");
            assert_eq!(term.command_blocks.anchors.borrow().0, anchor_revision);
            assert!(term.command_records()[0].location_valid);
            assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));

            // Editing the last output cell just before end invalidates the command.
            parser.advance(&mut term, invalidating);
            assert!(!term.command_records()[0].location_valid);
            assert!(term.command_region(id).is_none());
        }

        // Output without trailing newline: "ok" occupies (1, 0..2), end anchor is at (1, 2).
        for invalidating in [
            b"\x1b[2;2H!".as_slice(),
            b"\x1b[2;2H\x1b[K".as_slice(),
            b"\x1b[2;2H\x1b[1X".as_slice(),
            b"\x1b[2;3H\x1b[1K".as_slice(),
            b"\x1b[2;3H\xcc\x81".as_slice(),
        ] {
            let (mut term, mut parser) = terminal();
            parser.advance(
                &mut term,
                b"\x1b]133;A\x07> \x1b]133;B\x07printf ok\r\n\x1b]133;C\x07ok\x1b]133;D;0\x07",
            );
            let id = term.command_records()[0].id;
            let anchor_revision = term.command_blocks.anchors.borrow().0;
            // Writing/clearing at exact exclusive end (1, 2) keeps "ok" intact without scanning.
            parser.advance(&mut term, b"\x1b[2;3H\x1b[K\x1b[1X>");
            assert_eq!(term.command_blocks.anchors.borrow().0, anchor_revision);
            assert!(term.command_records()[0].location_valid);
            assert_eq!(term.command_text(id, 1).as_deref(), Some("ok"));

            // Overwriting or clearing into (1, 1) (inside [prompt, end)) invalidates the command.
            parser.advance(&mut term, invalidating);
            assert!(!term.command_records()[0].location_valid);
            assert!(term.command_region(id).is_none());
        }
    }

    #[test]
    fn resize_recomputes_bound_and_preserves_invalidation_accuracy() {
        // After resize, one scan re-establishes the bound and subsequent \r\x1b[K edits are O(1).
        let mut term = Term::new(Config::default(), &TermSize::new(24, 6), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo abcdefghijklmnop\r\n\x1b]133;C\x07abcdefghijklmnop\r\n\x1b]133;D;0\x07\x1b]133;A\x07> \x1b]133;B\x07run\r\n\x1b]133;C\x07",
        );
        let id = term.command_records()[0].id;
        term.resize(TermSize::new(8, 6));
        parser.advance(&mut term, b"\r\x1b[Ktick 0");
        let after_recompute = term.command_blocks.anchors.borrow().0;
        for step in 1..=10 {
            let chunk = format!("\r\x1b[Ktick {step}");
            parser.advance(&mut term, chunk.as_bytes());
        }
        assert_eq!(term.command_blocks.anchors.borrow().0, after_recompute);
        assert_eq!(
            term.command_text(id, 1).as_deref(),
            Some("abcdefghijklmnop")
        );

        // Moving the cursor into a completed region before resize, then writing after resize,
        // still invalidates the reflowed command.
        let mut term = Term::new(Config::default(), &TermSize::new(24, 6), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07",
        );
        let id = term.command_records()[0].id;
        parser.advance(&mut term, b"\x1b[2;1H");
        term.resize(TermSize::new(12, 8));
        parser.advance(&mut term, b"X");
        assert!(!term.command_records()[0].location_valid);
        assert!(term.command_region(id).is_none());

        // Growing lines pulls a scrolled command back into the viewport; overwriting it invalidates it.
        let mut term = Term::new(Config::default(), &TermSize::new(24, 4), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07a\r\nb\r\nc\r\n",
        );
        let id = term.command_records()[0].id;
        term.resize(TermSize::new(24, 8));
        let output_line = term.command_region(id).unwrap().output.line.0 as usize + 1;
        parser.advance(&mut term, format!("\x1b[{output_line};1Hedit").as_bytes());
        assert!(!term.command_records()[0].location_valid);
        assert!(term.command_region(id).is_none());
    }

    #[test]
    fn scroll_down_partial_scroll_regions_and_char_shifts_keep_bounds_accurate() {
        // Non-clipped scroll_down shifts the bound without scanning and invalidates on overwrite.
        let mut term = Term::new(Config::default(), &TermSize::new(24, 6), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07",
        );
        let id = term.command_records()[0].id;
        parser.advance(&mut term, b"\x1b[1T");
        let anchor_revision = term.command_blocks.anchors.borrow().0;
        // Command shifted from rows 0..2 to rows 1..3; row 3 col 0 is the new exclusive end.
        parser.advance(&mut term, b"\x1b[4;1H\x1b[Kafter");
        assert_eq!(term.command_blocks.anchors.borrow().0, anchor_revision);
        assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));
        // Overwriting row 2 (the shifted output row) must invalidate command 1.
        parser.advance(&mut term, b"\x1b[3;1Hoverwrite");
        assert!(!term.command_records()[0].location_valid);
        assert!(term.command_region(id).is_none());

        // Clipped scroll_down in a partial scroll region keeps earlier commands trackable.
        let mut term = Term::new(Config::default(), &TermSize::new(24, 8), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07first\r\n\x1b]133;D;0\x07\r\n\r\n\x1b]133;A\x07> \x1b]133;B\x07echo two\r\n\x1b]133;C\x07second\r\n\x1b]133;D;0\x07",
        );
        let id1 = term.command_records()[0].id;
        // Scroll region rows 4..7 (0-indexed 3..7); scroll down 2 clips command 2's end anchor.
        parser.advance(&mut term, b"\x1b[4;7r\x1b[2T\x1b[2;1Hoverwrite");
        assert!(!term.command_records()[0].location_valid);
        assert!(term.command_region(id1).is_none());

        // Clipped scroll_up in a partial scroll region (region.start > 0) keeps earlier commands trackable.
        let mut term = Term::new(Config::default(), &TermSize::new(24, 8), VoidListener);
        let mut parser: Processor = Processor::new();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07first\r\n\x1b]133;D;0\x07\r\n\x1b]133;A\x07> \x1b]133;B\x07echo two\r\n\x1b]133;C\x07second\r\n\x1b]133;D;0\x07",
        );
        let id1 = term.command_records()[0].id;
        // Scroll region rows 4..7 (0-indexed 3..7); scroll up 3 clips command 2 at top of region.
        parser.advance(&mut term, b"\x1b[4;7r\x1b[3S\x1b[2;1Hoverwrite");
        assert!(!term.command_records()[0].location_valid);
        assert!(term.command_region(id1).is_none());

        // delete_chars strictly after end does not scan; delete_chars at exact end drops the anchor.
        let (mut term, mut parser) = terminal();
        parser.advance(
            &mut term,
            b"\x1b]133;A\x07> \x1b]133;B\x07echo one\r\n\x1b]133;C\x07result\r\n\x1b]133;D;0\x07> abc",
        );
        let id = term.command_records()[0].id;
        let anchor_revision = term.command_blocks.anchors.borrow().0;
        parser.advance(&mut term, b"\x1b[3;3H\x1b[1@\x1b[1P");
        assert_eq!(term.command_blocks.anchors.borrow().0, anchor_revision);
        assert_eq!(term.command_text(id, 1).as_deref(), Some("result"));
        parser.advance(&mut term, b"\x1b[3;1H\x1b[1P");
        assert!(term.command_region(id).is_none());
    }
}
