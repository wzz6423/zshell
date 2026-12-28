// Adapted from egoist/kero internal/daemon/osc.go at
// 580bdfa8f6a43d71d145958ab76c1bbb45c465f0 (MIT). See mac/zshell/ThirdPartyNotices/Kero.txt.
use base64::{
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
    Engine,
};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::time::{Duration, Instant};

const MAX_OSC: usize = 4096;
const MAX_RECORDS: usize = 64;
pub const MAX_STATUS_RECORDS_BYTES: usize = 32 * 1024;
pub const QUERY_REPLY: &[u8] = b"\x1b]7501;?\x1b\\";

#[derive(Default)]
pub struct Scanner {
    state: u8,
    buffer: Vec<u8>,
    utf8_continuations: u8,
}

#[derive(Debug, PartialEq)]
pub enum Osc {
    Body(Vec<u8>),
    Reset,
    Title(Vec<u8>),
}

impl Scanner {
    pub fn scan(&mut self, bytes: &[u8]) -> Vec<Osc> {
        let mut output = Vec::new();
        for &byte in bytes {
            // UTF-8 continuation bytes (0x80..=0xBF) overlap C1 controls such as
            // ST (0x9C) and OSC (0x9D). Keep them as data so multibyte glyphs
            // (e.g. ✳, ✓, 在, ❯) never split or swallow OSC sequences.
            if self.utf8_continuations > 0 && (0x80..=0xbf).contains(&byte) {
                self.utf8_continuations -= 1;
                if self.state == 2 {
                    self.push_osc_byte(byte);
                }
                continue;
            }
            self.utf8_continuations = match byte {
                0xc2..=0xdf => 1,
                0xe0..=0xef => 2,
                0xf0..=0xf4 => 3,
                _ => 0,
            };

            match self.state {
                0 => match byte {
                    0x1b => self.state = 1,
                    0x9d => self.begin(),
                    _ => {}
                },
                1 => {
                    if byte == b']' {
                        self.begin();
                    } else if byte != 0x1b {
                        self.state = 0;
                        if byte == b'c' {
                            output.push(Osc::Reset);
                        }
                    }
                }
                2 | 3 => match byte {
                    0x07 | 0x9c => self.end(&mut output),
                    0x1b => self.state = 4,
                    _ if self.state == 2 => self.push_osc_byte(byte),
                    _ => {}
                },
                4 => {
                    if byte == b'\\' {
                        self.end(&mut output);
                    } else {
                        self.state = 1;
                        self.buffer.clear();
                        if byte == b']' {
                            self.begin();
                        } else if byte != 0x1b {
                            self.state = 0;
                            if byte == b'c' {
                                output.push(Osc::Reset);
                            }
                        }
                    }
                }
                _ => unreachable!(),
            }
        }
        output
    }

    fn push_osc_byte(&mut self, byte: u8) {
        self.buffer.push(byte);
        if !self.wanted() || self.buffer.len() > MAX_OSC {
            self.state = 3;
            self.buffer.clear();
        }
    }

    fn begin(&mut self) {
        self.state = 2;
        self.buffer.clear();
    }
    fn end(&mut self, output: &mut Vec<Osc>) {
        if (self.state == 2 || self.state == 4) && !self.buffer.is_empty() && self.wanted() {
            if self.buffer.starts_with(b"0;") || self.buffer.starts_with(b"2;") {
                output.push(Osc::Title(self.buffer[2..].to_vec()));
            } else {
                output.push(Osc::Body(self.buffer.clone()));
            }
        }
        self.state = 0;
        self.buffer.clear();
    }
    fn wanted(&self) -> bool {
        [b"7501;".as_slice(), b"133;", b"9;4;", b"0;", b"2;"]
            .iter()
            .any(|prefix| {
                let count = self.buffer.len().min(prefix.len());
                self.buffer[..count] == prefix[..count]
            })
    }
}

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Record {
    pub id: String,
    pub state: String,
    pub app: String,
    pub message: String,
    pub title: String,
    pub kind: String,
    pub progress: Option<u8>,
    pub updated_at: u64,
}

pub enum Report {
    Query,
    Record(Record),
}

pub fn parse_status(body: &str, at: u64) -> Option<Report> {
    let body = body.trim();
    if body == "?" || body.starts_with("?:") {
        return Some(Report::Query);
    }
    let mut fields = BTreeMap::new();
    for pair in body.split(':') {
        let Some((key, value)) = pair.split_once('=') else {
            continue;
        };
        let (key, value) = (key.trim(), value.trim());
        if !(1..=16).contains(&key.len())
            || !key.bytes().all(|b| b.is_ascii_lowercase())
            || !value
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"_.,+/=-".contains(&b))
        {
            continue;
        }
        fields.insert(key, value);
    }
    let state = *fields.get("state")?;
    if !["idle", "working", "done", "blocked", "error", "clear"].contains(&state) {
        return None;
    }
    let id = fields.get("id").copied().unwrap_or("");
    if fields.contains_key("id")
        && (id.len() > 128
            || id.split('/').count() > 8
            || !id.split('/').all(|segment| ascii_name(segment, 32)))
    {
        return None;
    }
    let text = |key: &str, encoded: usize, decoded: usize| -> Option<String> {
        let Some(value) = fields.get(key) else {
            return Some(String::new());
        };
        if value.len() > encoded {
            return None;
        }
        let bytes = STANDARD
            .decode(value)
            .or_else(|_| STANDARD_NO_PAD.decode(value))
            .ok()?;
        if bytes.len() > decoded {
            return None;
        }
        let text = std::str::from_utf8(&bytes).ok()?;
        if !valid_text(text, decoded) {
            return None;
        }
        Some(neutralize(text))
    };
    let app = fields
        .get("app")
        .copied()
        .filter(|name| ascii_name(name, 32))
        .unwrap_or("");
    let kind = fields
        .get("kind")
        .copied()
        .filter(|kind| state == "blocked" && ["permission", "question", "auth"].contains(kind))
        .unwrap_or("");
    let progress = fields
        .get("progress")
        .and_then(|value| value.parse::<u8>().ok())
        .filter(|value| *value <= 100 && ["working", "blocked"].contains(&state));
    Some(Report::Record(Record {
        id: id.into(),
        state: state.into(),
        app: app.into(),
        kind: kind.into(),
        progress,
        message: text("msg", 2732, 2048)?,
        title: text("title", 256, 192)?,
        updated_at: at,
    }))
}

fn ascii_name(value: &str, limit: usize) -> bool {
    (1..=limit).contains(&value.len())
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_.+-".contains(&b))
}

pub fn valid_text(text: &str, limit: usize) -> bool {
    text.len() <= limit
        && text
            .chars()
            .all(|c| c >= ' ' && !('\u{7f}'..='\u{9f}').contains(&c))
}

pub fn neutralize(text: &str) -> String {
    text.chars()
        .filter(|c| {
            !matches!(*c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'
        | '\u{200b}'..='\u{200f}' | '\u{061c}' | '\u{feff}')
        })
        .collect()
}

#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub phase: String,
    pub app: String,
    pub message: String,
    pub attention: Option<String>,
    pub progress: Option<u8>,
    pub records: Vec<Record>,
    pub generation: u64,
}

#[derive(Default)]
pub struct Records {
    records: BTreeMap<String, Record>,
    generation: u64,
    native_generation: u64,
}

impl Records {
    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn native_generation(&self) -> u64 {
        self.native_generation
    }

    pub fn has_working_native(&self, provider: &str) -> bool {
        self.records
            .get("native")
            .is_some_and(|record| record.app == provider && record.state == "working")
    }

    pub fn interrupt_native(&mut self, provider: &str, generation: u64) -> bool {
        if generation != self.native_generation || !self.has_working_native(provider) {
            return false;
        }
        let record = self.records.get_mut("native").unwrap();
        record.state = "idle".into();
        record.message = format!("{provider}: user interrupt confirmed in terminal");
        record.kind.clear();
        record.progress = None;
        self.generation = self.generation.wrapping_add(1);
        self.native_generation = self.native_generation.wrapping_add(1);
        true
    }

    pub fn replace(&mut self, records: &Records) {
        self.records = records.records.clone();
        self.generation = self.generation.wrapping_add(1);
        self.native_generation = self.native_generation.wrapping_add(1);
    }
    pub fn apply(&mut self, record: Record) {
        if record.id == "native"
            || record.id.starts_with("native/")
            || record.state == "clear" && record.id.is_empty()
        {
            self.native_generation = self.native_generation.wrapping_add(1);
        }
        if record.state == "clear" {
            self.records.retain(|id, _| {
                !record.id.is_empty()
                    && id != &record.id
                    && !id.starts_with(&format!("{}/", record.id))
            });
        } else {
            if !self.records.contains_key(&record.id) && self.records.len() >= MAX_RECORDS {
                if let Some(oldest) = self
                    .records
                    .iter()
                    .min_by_key(|(_, value)| value.updated_at)
                    .map(|(id, _)| id.clone())
                {
                    self.records.remove(&oldest);
                }
            }
            self.records.insert(record.id.clone(), record);
        }
        self.generation = self.generation.wrapping_add(1);
    }
    pub fn reset(&mut self) {
        self.records.clear();
        self.generation = self.generation.wrapping_add(1);
        self.native_generation = self.native_generation.wrapping_add(1);
    }
    pub fn drop_live(&mut self) {
        let count = self.records.len();
        self.records
            .retain(|_, record| !["idle", "working", "blocked"].contains(&record.state.as_str()));
        if count != self.records.len() {
            self.generation = self.generation.wrapping_add(1);
        }
    }
    pub fn dismiss_finished(&mut self) {
        let count = self.records.len();
        self.records
            .retain(|_, record| !["done", "error"].contains(&record.state.as_str()));
        if count != self.records.len() {
            self.generation = self.generation.wrapping_add(1);
        }
    }
    pub fn status(&self) -> Status {
        let mut records: Vec<_> = self.records.values().cloned().collect();
        for record in &mut records {
            let mut id = record.id.as_str();
            while record.app.is_empty() && !id.is_empty() {
                id = id.rsplit_once('/').map_or("", |(parent, _)| parent);
                record.app = self
                    .records
                    .get(id)
                    .map(|parent| parent.app.clone())
                    .unwrap_or_default();
            }
        }
        let selected_index = ["blocked", "working", "error", "done", "idle"]
            .iter()
            .find_map(|phase| records.iter().position(|record| record.state == *phase));
        let mut status = Status {
            phase: "idle".into(),
            generation: self.generation,
            ..Status::default()
        };
        if let Some(record) = selected_index.map(|index| &records[index]) {
            status.phase = if record.state == "error" {
                "blocked"
            } else {
                &record.state
            }
            .into();
            status.app = record.app.clone();
            status.message = record.message.clone();
            status.progress = record.progress;
            status.attention = match record.kind.as_str() {
                "permission" => Some("approval".into()),
                "question" => Some("input".into()),
                "auth" => Some("login".into()),
                "error" => Some("error".into()),
                _ if record.state == "error" => Some("error".into()),
                _ => None,
            };
        }
        bound_records(&mut records, selected_index, MAX_STATUS_RECORDS_BYTES);
        status.records = records;
        status
    }
}

fn bound_records(records: &mut Vec<Record>, selected_index: Option<usize>, budget: usize) {
    let mut lengths: Vec<usize> = records
        .iter()
        .map(|record| crate::protocol::json_len(record).unwrap_or(0))
        .collect();
    let mut total = if records.is_empty() {
        2
    } else {
        1 + lengths.iter().map(|len| len + 1).sum::<usize>()
    };
    if total <= budget {
        return;
    }
    // Keep the selected record intact (status.message mirrors it) and trim
    // secondary messages oldest-first so task rows stay visible when possible.
    let mut order: Vec<usize> = (0..records.len())
        .filter(|&index| Some(index) != selected_index)
        .collect();
    order.sort_by(|&a, &b| {
        records[a]
            .updated_at
            .cmp(&records[b].updated_at)
            .then_with(|| records[a].id.cmp(&records[b].id))
    });
    for &index in &order {
        if total <= budget {
            break;
        }
        if records[index].message.is_empty() {
            continue;
        }
        let old_len = crate::protocol::json_len(&records[index].message).unwrap_or(2);
        records[index].message.clear();
        let saved = old_len.saturating_sub(2);
        lengths[index] = lengths[index].saturating_sub(saved);
        total = total.saturating_sub(saved);
    }
    if total <= budget {
        debug_assert!(crate::protocol::json_len(records).unwrap_or(0) <= budget);
        return;
    }
    let mut drop_flags = vec![false; records.len()];
    for &index in &order {
        if total <= budget {
            break;
        }
        drop_flags[index] = true;
        total = total.saturating_sub(lengths[index] + 1);
    }
    let mut index = 0;
    records.retain(|_| {
        let keep = !drop_flags[index];
        index += 1;
        keep
    });
    debug_assert!(crate::protocol::json_len(records).unwrap_or(0) <= budget);
}

#[derive(Default)]
pub struct InterruptEvidence {
    previous_input: Option<String>,
    samples: u8,
    last_sample: Option<Instant>,
}

impl InterruptEvidence {
    pub fn is_interrupt_input(bytes: &[u8]) -> bool {
        matches!(bytes, [0x1b] | [0x03])
            || [
                b"\x1b[27u".as_slice(),
                b"\x1b[27;1u",
                b"\x1b[99;5u",
                b"\x1b[27;5;99~",
            ]
            .contains(&bytes)
    }

    pub fn claude_working(text: &str) -> bool {
        text.len() <= 32_768
            && text
                .lines()
                .rev()
                .take(16)
                .any(|line| line.to_ascii_lowercase().contains("esc to interrupt"))
    }

    pub fn confirms_claude_idle(&mut self, text: &str, now: Instant) -> bool {
        let input = Self::claude_input(text);
        let Some(input) = input else {
            self.previous_input = None;
            self.samples = 0;
            self.last_sample = None;
            return false;
        };
        if self.previous_input.as_ref() == Some(&input)
            && self
                .last_sample
                .is_some_and(|previous| now.duration_since(previous) < Duration::from_millis(250))
        {
            return false;
        }
        self.samples = if self.previous_input.as_ref() == Some(&input) {
            self.samples.saturating_add(1)
        } else {
            1
        };
        self.previous_input = Some(input);
        self.last_sample = Some(now);
        self.samples >= 2
    }

    fn claude_input(text: &str) -> Option<String> {
        if text.len() > 32_768 || Self::claude_working(text) {
            return None;
        }
        let lines: Vec<_> = text
            .lines()
            .rev()
            .take(16)
            .collect::<Vec<_>>()
            .into_iter()
            .rev()
            .map(|line| line.trim_end_matches([' ', '\t', '\r', '\u{a0}']))
            .collect();
        if lines.iter().any(|line| {
            let line = line.to_ascii_lowercase();
            line.contains("esc to cancel") || line.contains("press enter to confirm")
        }) {
            return None;
        }
        let prompt = lines
            .iter()
            .rposition(|line| line.trim_start().starts_with('❯'))?;
        let rule =
            |line: &str| line.trim().chars().count() >= 10 && line.trim().chars().all(|c| c == '─');
        if prompt == 0 || !rule(lines[prompt - 1]) {
            return None;
        }
        let bottom = (prompt + 1..lines.len()).find(|&index| rule(lines[index]))?;
        if !lines[prompt + 1..bottom]
            .iter()
            .all(|line| line.is_empty() || line.starts_with("  "))
        {
            return None;
        }
        Some(lines[prompt..bottom].join("\n"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn record(body: &str, at: u64) -> Record {
        match parse_status(body, at).unwrap() {
            Report::Record(record) => record,
            _ => panic!("not a record"),
        }
    }
    #[test]
    fn scanner_matches_kero_across_reads_and_bounds() {
        let mut scanner = Scanner::default();
        let mut output = Vec::new();
        for byte in
            b"text\x1b]0;ignore\x07\x1b]7501;state=working\x1b\\\x1b]133;A\x07\x1bc\x9d9;4;1;50\x9c"
        {
            output.extend(scanner.scan(&[*byte]));
        }
        assert_eq!(
            output,
            vec![
                Osc::Title(b"ignore".to_vec()),
                Osc::Body(b"7501;state=working".to_vec()),
                Osc::Body(b"133;A".to_vec()),
                Osc::Reset,
                Osc::Body(b"9;4;1;50".to_vec())
            ]
        );
        let truncated: Vec<_> =
            b"\x1b]7501;state=working\x1bc\x1b]7501;state=blocked\x1b\x1b]133;A\x07"
                .iter()
                .flat_map(|byte| scanner.scan(&[*byte]))
                .collect();
        assert_eq!(truncated, vec![Osc::Reset, Osc::Body(b"133;A".to_vec())]);
        let oversized = format!("\x1b]7501;{}\x07", "a".repeat(MAX_OSC + 1));
        assert!(scanner.scan(oversized.as_bytes()).is_empty());
        assert!(scanner.buffer.len() <= MAX_OSC);
    }

    fn scan_with_chunk_size(bytes: &[u8], chunk_size: usize) -> Vec<Osc> {
        let mut scanner = Scanner::default();
        bytes
            .chunks(chunk_size)
            .flat_map(|chunk| scanner.scan(chunk))
            .collect()
    }

    #[test]
    fn scanner_preserves_utf8_titles_with_c1_continuation_bytes() {
        let claude = "\x1b]0;✳ Claude Code\x07";
        for chunk_size in [claude.len(), 2, 1] {
            assert_eq!(
                scan_with_chunk_size(claude.as_bytes(), chunk_size),
                vec![Osc::Title("✳ Claude Code".as_bytes().to_vec())]
            );
        }

        let codex_uuid = "550e8400-e29b-41d4-a716-446655440000";
        let codex_title = format!("在项目修复 ✓ | {codex_uuid}");
        let codex_osc = format!("\x1b]2;{codex_title}\x1b\\");
        for chunk_size in [codex_osc.len(), 2, 1] {
            let events = scan_with_chunk_size(codex_osc.as_bytes(), chunk_size);
            assert_eq!(events, vec![Osc::Title(codex_title.as_bytes().to_vec())]);
            let Osc::Title(bytes) = &events[0] else {
                unreachable!();
            };
            let decoded = std::str::from_utf8(bytes).unwrap();
            let evidence = crate::codex_binding::TitleEvidence::parse(decoded).unwrap();
            assert_eq!(evidence.prefix, codex_uuid);
            assert!(evidence.matches(codex_uuid));
        }

        // Genuine C1 delimiters (0x9D / 0x9C) still work both standalone and
        // when wrapping 2-, 3-, and 4-byte UTF-8 glyphs containing 0x9C.
        let standalone = b"\x9d0;title\x9c";
        for chunk_size in [standalone.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(standalone, chunk_size),
                vec![Osc::Title(b"title".to_vec())]
            );
        }

        let mut c1_utf8 = vec![0x9d];
        c1_utf8.extend_from_slice("0;Ü ✳ 😜".as_bytes());
        c1_utf8.push(0x9c);
        for chunk_size in [c1_utf8.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(&c1_utf8, chunk_size),
                vec![Osc::Title("Ü ✳ 😜".as_bytes().to_vec())]
            );
        }
    }

    #[test]
    fn scanner_ignores_utf8_c1_bytes_in_ground_and_discarded_osc_states() {
        let mut ground = "❯".as_bytes().to_vec();
        ground.push(0x9d);
        ground.extend_from_slice(b"7501;state=working");
        ground.push(0x9c);
        for chunk_size in [ground.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(&ground, chunk_size),
                vec![Osc::Body(b"7501;state=working".to_vec())]
            );
        }

        // 2-byte (Ý = C3 9D) and 4-byte (😝 = F0 9F 98 9D) sequences in ground
        // state must not enter OSC either.
        let mut ground_2_4 = "Ý😝".as_bytes().to_vec();
        ground_2_4.push(0x9d);
        ground_2_4.extend_from_slice(b"0;after");
        ground_2_4.push(0x9c);
        for chunk_size in [ground_2_4.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(&ground_2_4, chunk_size),
                vec![Osc::Title(b"after".to_vec())]
            );
        }

        // Unwanted OSC (state 3) containing ✳ (E2 9C B3) must stay in state 3
        // and discard trailing payload instead of letting 0x9C exit OSC early.
        let mut unwanted = b"\x1b]8;;https://example.com/".to_vec();
        unwanted.extend_from_slice("✳".as_bytes());
        unwanted.push(0x9d);
        unwanted.extend_from_slice(b"0;spoof\x07\x1b]7501;state=idle\x07");
        for chunk_size in [unwanted.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(&unwanted, chunk_size),
                vec![Osc::Body(b"7501;state=idle".to_vec())]
            );
        }

        // Oversized OSC crossing MAX_OSC mid-UTF-8 enters state 3 cleanly and
        // stays there across subsequent ✳ glyphs until the real terminator.
        let mut oversized = b"\x1b]0;".to_vec();
        oversized.extend(std::iter::repeat_n(b'a', MAX_OSC - 3));
        oversized.extend_from_slice("✳✳".as_bytes());
        oversized.push(0x9d);
        oversized.extend_from_slice(b"0;spoof\x07\x1b]7501;state=done\x07");
        for chunk_size in [oversized.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(&oversized, chunk_size),
                vec![Osc::Body(b"7501;state=done".to_vec())]
            );
        }
    }

    #[test]
    fn scanner_recovers_from_truncated_and_invalid_utf8_leads() {
        // Truncated UTF-8 lead bytes followed immediately by BEL or ESC \ must
        // reset continuation tracking and terminate the OSC normally.
        let truncated_bel = b"\x1b]0;ok\xe2\x07\x1b]0;next\x07";
        for chunk_size in [truncated_bel.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(truncated_bel, chunk_size),
                vec![Osc::Title(b"ok\xe2".to_vec()), Osc::Title(b"next".to_vec())]
            );
        }

        let truncated_st = b"\x1b]0;ok\xe2\x1b\\\x1b]0;next\x07";
        for chunk_size in [truncated_st.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(truncated_st, chunk_size),
                vec![Osc::Title(b"ok\xe2".to_vec()), Osc::Title(b"next".to_vec())]
            );
        }

        let truncated_ground = b"\xe2\x1b]0;after\x07";
        for chunk_size in [truncated_ground.len(), 1] {
            assert_eq!(
                scan_with_chunk_size(truncated_ground, chunk_size),
                vec![Osc::Title(b"after".to_vec())]
            );
        }

        // Overlong / out-of-range RFC 3629 leads (0xC0, 0xC1, 0xF5..=0xFF) are
        // not valid UTF-8 starts and must not mask genuine C1 controls.
        for lead in [0xc0u8, 0xc1, 0xf5, 0xff] {
            let input = [lead, 0x9d, b'0', b';', b'o', b'k', 0x9c];
            assert_eq!(
                scan_with_chunk_size(&input, 1),
                vec![Osc::Title(b"ok".to_vec())]
            );
            let inside = [0x1b, b']', b'0', b';', b'a', lead, 0x9c];
            assert_eq!(
                scan_with_chunk_size(&inside, 1),
                vec![Osc::Title(vec![b'a', lead])]
            );
        }
    }
    #[test]
    fn parser_reuses_kero_grammar_and_text_limits() {
        assert!(parse_status("?:anything", 1).is_some());
        assert!(parse_status("state=invalid", 1).is_none());
        assert!(parse_status("state=working:id=a//b", 1).is_none());
        assert!(parse_status("state=working:msg=bad=", 1).is_none());
        assert!(parse_status("state=working:msg=AA==", 1).is_none());
        let parsed = record(&format!("state=working:bad pair:state=blocked:id=a/b:app=codex:kind=question:progress=95:msg={}", STANDARD.encode("safe\u{202e}text")), 42);
        assert_eq!(
            (
                parsed.state.as_str(),
                parsed.message.as_str(),
                parsed.progress
            ),
            ("blocked", "safetext", Some(95))
        );
        assert_eq!(record("state=done:progress=95", 1).progress, None);
    }
    #[test]
    fn record_priority_subtrees_cap_and_acknowledgement() {
        let mut records = Records::default();
        for (body, at) in [
            ("state=done:id=root:app=codex", 1),
            ("state=working:id=root/child", 2),
            ("state=error:id=error", 3),
            ("state=blocked:id=blocked:kind=permission", 4),
        ] {
            records.apply(record(body, at));
        }
        let status = records.status();
        assert_eq!(status.phase, "blocked");
        assert_eq!(status.attention.as_deref(), Some("approval"));
        assert_eq!(
            status
                .records
                .iter()
                .find(|r| r.id == "root/child")
                .unwrap()
                .app,
            "codex"
        );
        records.apply(record("state=clear:id=blocked", 5));
        assert_eq!(records.status().phase, "working");
        records.drop_live();
        assert_eq!(records.status().attention.as_deref(), Some("error"));
        records.dismiss_finished();
        assert!(records.status().records.is_empty());
        for index in 0..70 {
            records.apply(record(&format!("state=working:id=task{index}"), index));
        }
        assert_eq!(records.status().records.len(), MAX_RECORDS);
        records.apply(record("state=clear", 100));
        assert_eq!(records.status().phase, "idle");
    }

    #[test]
    fn status_records_enforce_serialized_json_budget_and_preserve_selected() {
        let mut records = Records::default();
        let heavy_msg = STANDARD.encode("\"".repeat(2048));
        records.apply(record(
            &format!("state=blocked:id=task00:app=codex:kind=permission:msg={heavy_msg}"),
            1,
        ));
        for index in 1..MAX_RECORDS {
            records.apply(record(
                &format!("state=working:id=task{index:02}:app=codex:msg={heavy_msg}"),
                (index + 1) as u64,
            ));
        }
        let status = records.status();
        let records_json = serde_json::to_vec(&status.records).unwrap();
        assert!(
            records_json.len() <= 32 * 1024,
            "status.records exceeded 32 KiB: {} bytes",
            records_json.len()
        );
        assert_eq!(status.phase, "blocked");
        assert_eq!(status.message.len(), 2048);
        assert_eq!(status.records.len(), MAX_RECORDS);
        assert_eq!(
            status
                .records
                .iter()
                .find(|entry| entry.id == "task00")
                .unwrap()
                .message
                .len(),
            2048
        );

        // Even when titles and IDs alone exceed 32 KiB after trimming secondary
        // messages, oldest non-selected records are evicted while keeping selected.
        let mut titled = Records::default();
        let heavy_title = STANDARD.encode("\"".repeat(192));
        let make_id = |index: usize| {
            format!(
                "{index:02}{}/b{}/c{}/d{}",
                "a".repeat(28),
                "x".repeat(31),
                "y".repeat(31),
                "z".repeat(28)
            )
        };
        titled.apply(record(
            &format!(
                "state=blocked:id={}:app=codex:title={heavy_title}:msg={heavy_msg}",
                make_id(0)
            ),
            1,
        ));
        for index in 1..MAX_RECORDS {
            titled.apply(record(
                &format!(
                    "state=working:id={}:app=codex:title={heavy_title}:msg={heavy_msg}",
                    make_id(index)
                ),
                (index + 1) as u64,
            ));
        }
        let titled_status = titled.status();
        let titled_json = serde_json::to_vec(&titled_status.records).unwrap();
        assert!(
            titled_json.len() <= 32 * 1024,
            "titled status.records exceeded 32 KiB: {} bytes",
            titled_json.len()
        );
        assert_eq!(titled_status.phase, "blocked");
        assert!(titled_status
            .records
            .iter()
            .any(|entry| entry.id == make_id(0)));
        assert!(titled_status.records.len() < MAX_RECORDS);
    }

    #[test]
    fn interrupt_requires_stable_claude_input_and_current_native_generation() {
        let idle = "────────────────────────\n❯ restored prompt\n────────────────────────\n  ⏵⏵ bypass permissions on";
        let busy = format!("{idle}\n  esc to interrupt");
        assert!(InterruptEvidence::claude_working(&busy));
        let mut evidence = InterruptEvidence::default();
        let now = Instant::now();
        assert!(!evidence.confirms_claude_idle(&busy, now));
        assert!(!evidence.confirms_claude_idle(idle, now));
        assert!(!evidence.confirms_claude_idle(idle, now + Duration::from_millis(1)));
        assert!(evidence.confirms_claude_idle(idle, now + Duration::from_millis(250)));
        assert!(!evidence.confirms_claude_idle(&format!("{idle}\nEsc to cancel"), now));
        assert!(!evidence.confirms_claude_idle("❯ quoted prompt", now));
        assert!(!evidence.confirms_claude_idle(idle, now));
        assert!(!evidence.confirms_claude_idle(&idle.replace("restored", "changed"), now));
        for bytes in [b"\x1b".as_slice(), b"\x03", b"\x1b[27u", b"\x1b[99;5u"] {
            assert!(InterruptEvidence::is_interrupt_input(bytes));
        }
        for bytes in [
            b"\x1b[A".as_slice(),
            b"\x1b[27;1:3u",
            b"\x1btext",
            b"\x1b[200~\x03\x1b[201~",
        ] {
            assert!(!InterruptEvidence::is_interrupt_input(bytes));
        }
        let mut records = Records::default();
        records.apply(record("state=working:id=native:app=claude", 1));
        records.apply(record("state=done:id=finished:app=claude", 2));
        let generation = records.native_generation();
        assert!(!records.interrupt_native("codex", generation));
        assert!(records.interrupt_native("claude", generation));
        assert_eq!(
            records
                .status()
                .records
                .iter()
                .find(|r| r.id == "finished")
                .unwrap()
                .state,
            "done"
        );
        records.apply(record("state=working:id=native:app=claude", 3));
        assert!(!records.interrupt_native("claude", generation));
        let generation = records.native_generation();
        records.apply(record("state=idle:app=claude-code", 4));
        assert_eq!(records.native_generation(), generation);
        assert!(records.interrupt_native("claude", generation));
        records.apply(record("state=working:id=native:app=claude", 5));
        records.apply(record("state=working:id=native/child:app=claude", 4));
        assert!(records.interrupt_native("claude", records.native_generation()));
        assert_eq!(records.status().phase, "working");
    }
}
