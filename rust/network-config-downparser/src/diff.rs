/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

//! Deterministic line-anchored unified diff with inline word-level spans and
//! stanza-level drift computed over `(stanza_kind, parent_stanza_key, stanza_key)`.

use crate::stanzas::ConfigStanza;
use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashMap};

/// Inline token diff span for paired modified lines.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WordSpan {
    pub kind: String,
    pub text: String,
}

/// One line inside a unified/side-by-side diff hunk.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffLine {
    pub kind: String,
    pub old_line: Option<u32>,
    pub new_line: Option<u32>,
    pub text: String,
    pub word_spans: Vec<WordSpan>,
}

/// One contiguous hunk of changes plus surrounding context.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffHunk {
    pub old_start: u32,
    pub old_count: u32,
    pub new_start: u32,
    pub new_count: u32,
    pub lines: Vec<DiffLine>,
}

/// Full structured diff result suitable for side-by-side UI and patch copy.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DiffResult {
    pub lines_added: u32,
    pub lines_removed: u32,
    pub unified_patch: String,
    pub hunks: Vec<DiffHunk>,
}

/// Stanza-level drift across two revisions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StanzaDrift {
    pub stanza_kind: String,
    pub parent_stanza_key: Option<String>,
    pub stanza_key: String,
    pub change_type: String,
    pub changed: bool,
    pub body_hash: Option<String>,
    pub previous_body_hash: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
struct SourceLine<'a> {
    text: &'a str,
    has_newline: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum EditOp<'a> {
    Equal(usize, usize, SourceLine<'a>),
    Delete(usize, SourceLine<'a>),
    Insert(usize, SourceLine<'a>),
}

/// Compute a deterministic line-anchored diff with inline word-level spans.
#[must_use]
pub fn diff_configs(from_body: &str, to_body: &str, context_lines: usize) -> DiffResult {
    let old_lines = split_lines(from_body);
    let new_lines = split_lines(to_body);
    let ops = compute_line_ops(&old_lines, &new_lines);

    let mut lines_added = 0u32;
    let mut lines_removed = 0u32;
    for op in &ops {
        match op {
            EditOp::Insert(_, _) => lines_added += 1,
            EditOp::Delete(_, _) => lines_removed += 1,
            EditOp::Equal(_, _, _) => {}
        }
    }

    let (hunks, patch_hunks) = build_hunks(&ops, context_lines);
    let unified_patch = render_unified_patch(&hunks, &patch_hunks);

    DiffResult {
        lines_added,
        lines_removed,
        unified_patch,
        hunks,
    }
}

/// Compute stanza drift over the union of `(stanza_kind, parent_stanza_key, stanza_key)`.
#[must_use]
pub fn diff_stanzas(prev: &[ConfigStanza], next: &[ConfigStanza]) -> Vec<StanzaDrift> {
    type Key<'a> = (&'a str, Option<&'a str>, &'a str);

    let prev_map: BTreeMap<Key<'_>, &ConfigStanza> = prev
        .iter()
        .map(|s| {
            (
                (
                    s.stanza_kind.as_str(),
                    s.parent_stanza_key.as_deref(),
                    s.stanza_key.as_str(),
                ),
                s,
            )
        })
        .collect();
    let next_map: BTreeMap<Key<'_>, &ConfigStanza> = next
        .iter()
        .map(|s| {
            (
                (
                    s.stanza_kind.as_str(),
                    s.parent_stanza_key.as_deref(),
                    s.stanza_key.as_str(),
                ),
                s,
            )
        })
        .collect();

    let mut keys: BTreeSet<Key<'_>> = BTreeSet::new();
    keys.extend(prev_map.keys().copied());
    keys.extend(next_map.keys().copied());

    let mut out = Vec::with_capacity(keys.len());
    for key in keys {
        let (kind, parent, stanza_key) = key;
        match (prev_map.get(&key), next_map.get(&key)) {
            (None, Some(curr)) => out.push(StanzaDrift {
                stanza_kind: kind.to_string(),
                parent_stanza_key: parent.map(str::to_string),
                stanza_key: stanza_key.to_string(),
                change_type: "added".to_string(),
                changed: true,
                body_hash: Some(curr.body_hash.clone()),
                previous_body_hash: None,
            }),
            (Some(old), None) => out.push(StanzaDrift {
                stanza_kind: kind.to_string(),
                parent_stanza_key: parent.map(str::to_string),
                stanza_key: stanza_key.to_string(),
                change_type: "removed".to_string(),
                changed: true,
                body_hash: None,
                previous_body_hash: Some(old.body_hash.clone()),
            }),
            (Some(old), Some(curr)) if old.body_hash != curr.body_hash => out.push(StanzaDrift {
                stanza_kind: kind.to_string(),
                parent_stanza_key: parent.map(str::to_string),
                stanza_key: stanza_key.to_string(),
                change_type: "modified".to_string(),
                changed: true,
                body_hash: Some(curr.body_hash.clone()),
                previous_body_hash: Some(old.body_hash.clone()),
            }),
            (Some(old), Some(curr)) => out.push(StanzaDrift {
                stanza_kind: kind.to_string(),
                parent_stanza_key: parent.map(str::to_string),
                stanza_key: stanza_key.to_string(),
                change_type: "unchanged".to_string(),
                changed: false,
                body_hash: Some(curr.body_hash.clone()),
                previous_body_hash: Some(old.body_hash.clone()),
            }),
            (None, None) => {}
        }
    }
    out
}

fn split_lines(text: &str) -> Vec<SourceLine<'_>> {
    if text.is_empty() {
        return Vec::new();
    }
    let mut lines = Vec::new();
    let mut start = 0usize;
    for (idx, ch) in text.char_indices() {
        if ch == '\n' {
            lines.push(SourceLine {
                text: &text[start..idx],
                has_newline: true,
            });
            start = idx + 1;
        }
    }
    if start < text.len() {
        lines.push(SourceLine {
            text: &text[start..],
            has_newline: false,
        });
    }
    lines
}

/// Myers O((N+M)D) line diff with prefix/suffix trimming and patience-style
/// unique-line anchor splitting when a slice exceeds the Myers edit bound.
fn compute_line_ops<'a>(old: &[SourceLine<'a>], new: &[SourceLine<'a>]) -> Vec<EditOp<'a>> {
    const MAX_D: usize = 4096;

    enum Work {
        Range(usize, usize, usize, usize),
        EqualRange(usize, usize, usize),
    }

    let mut ops = Vec::with_capacity(old.len().max(new.len()));
    let mut stack = vec![Work::Range(0, old.len(), 0, new.len())];

    while let Some(item) = stack.pop() {
        match item {
            Work::EqualRange(o0, n0, len) => {
                for k in 0..len {
                    ops.push(EditOp::Equal(o0 + k + 1, n0 + k + 1, old[o0 + k]));
                }
            }
            Work::Range(mut o0, o1, mut n0, n1) => {
                while o0 < o1 && n0 < n1 && old[o0] == new[n0] {
                    ops.push(EditOp::Equal(o0 + 1, n0 + 1, old[o0]));
                    o0 += 1;
                    n0 += 1;
                }
                let mut om1 = o1;
                let mut nm1 = n1;
                while om1 > o0 && nm1 > n0 && old[om1 - 1] == new[nm1 - 1] {
                    om1 -= 1;
                    nm1 -= 1;
                }
                let suffix_len = o1 - om1;
                if suffix_len > 0 {
                    stack.push(Work::EqualRange(om1, nm1, suffix_len));
                }

                let old_mid = &old[o0..om1];
                let new_mid = &new[n0..nm1];
                if old_mid.is_empty() {
                    for (j, line) in new_mid.iter().enumerate() {
                        ops.push(EditOp::Insert(n0 + j + 1, *line));
                    }
                    continue;
                }
                if new_mid.is_empty() {
                    for (i, line) in old_mid.iter().enumerate() {
                        ops.push(EditOp::Delete(o0 + i + 1, *line));
                    }
                    continue;
                }

                if old_mid.len() + new_mid.len() <= MAX_D
                    && myers_diff(old_mid, new_mid, o0, n0, &mut ops, MAX_D)
                {
                    continue;
                }

                let anchors = patience_anchors(old_mid, new_mid);
                if !anchors.is_empty() {
                    // Coalesce consecutive anchors and push gaps/anchors in reverse order.
                    let mut segs: Vec<Work> = Vec::with_capacity(anchors.len() * 2 + 1);
                    let mut cur_o = 0usize;
                    let mut cur_n = 0usize;
                    let mut idx = 0usize;
                    while idx < anchors.len() {
                        let (a_o, a_n) = anchors[idx];
                        if cur_o < a_o || cur_n < a_n {
                            segs.push(Work::Range(o0 + cur_o, o0 + a_o, n0 + cur_n, n0 + a_n));
                        }
                        let mut run_len = 1usize;
                        while idx + run_len < anchors.len()
                            && anchors[idx + run_len] == (a_o + run_len, a_n + run_len)
                        {
                            run_len += 1;
                        }
                        segs.push(Work::EqualRange(o0 + a_o, n0 + a_n, run_len));
                        cur_o = a_o + run_len;
                        cur_n = a_n + run_len;
                        idx += run_len;
                    }
                    if cur_o < old_mid.len() || cur_n < new_mid.len() {
                        segs.push(Work::Range(o0 + cur_o, om1, n0 + cur_n, nm1));
                    }
                    for seg in segs.into_iter().rev() {
                        stack.push(seg);
                    }
                    continue;
                }

                if myers_diff(old_mid, new_mid, o0, n0, &mut ops, MAX_D) {
                    continue;
                }

                if let Some((best_o, best_n, best_len)) = find_longest_common_block(old_mid, new_mid)
                {
                    let mut segs: Vec<Work> = Vec::with_capacity(3);
                    if best_o > 0 || best_n > 0 {
                        segs.push(Work::Range(o0, o0 + best_o, n0, n0 + best_n));
                    }
                    segs.push(Work::EqualRange(o0 + best_o, n0 + best_n, best_len));
                    if best_o + best_len < old_mid.len() || best_n + best_len < new_mid.len() {
                        segs.push(Work::Range(
                            o0 + best_o + best_len,
                            om1,
                            n0 + best_n + best_len,
                            nm1,
                        ));
                    }
                    for seg in segs.into_iter().rev() {
                        stack.push(seg);
                    }
                    continue;
                }

                for (i, line) in old_mid.iter().enumerate() {
                    ops.push(EditOp::Delete(o0 + i + 1, *line));
                }
                for (j, line) in new_mid.iter().enumerate() {
                    ops.push(EditOp::Insert(n0 + j + 1, *line));
                }
            }
        }
    }

    ops
}

fn find_longest_common_block<'a>(
    old: &[SourceLine<'a>],
    new: &[SourceLine<'a>],
) -> Option<(usize, usize, usize)> {
    const MAX_OCCURRENCES_PER_LINE: usize = 64;

    let mut new_positions: HashMap<SourceLine<'a>, Vec<usize>> = HashMap::with_capacity(new.len());
    for (j, line) in new.iter().enumerate() {
        let entry = new_positions.entry(*line).or_default();
        if entry.len() < MAX_OCCURRENCES_PER_LINE {
            entry.push(j);
        }
    }

    let mut best: Option<(usize, usize, usize)> = None;
    let mut best_freq = usize::MAX;
    let mut i = 0usize;

    while i < old.len() {
        let Some(positions) = new_positions.get(&old[i]) else {
            i += 1;
            continue;
        };

        let mut max_advance = 1usize;
        for &j in positions {
            let mut k = 0usize;
            while i + k < old.len() && j + k < new.len() && old[i + k] == new[j + k] {
                k += 1;
            }
            if k > max_advance {
                max_advance = k;
            }
            let freq = positions.len();
            let better = match best {
                None => k > 0,
                Some((_, _, best_len)) => k > best_len || (k == best_len && freq < best_freq),
            };
            if better {
                best = Some((i, j, k));
                best_freq = freq;
            }
        }
        i += max_advance;
    }

    best
}

fn patience_anchors<'a>(old: &[SourceLine<'a>], new: &[SourceLine<'a>]) -> Vec<(usize, usize)> {
    let mut old_counts: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(old.len());
    for line in old {
        *old_counts.entry(*line).or_insert(0) += 1;
    }

    let mut new_counts: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(new.len());
    let mut new_pos: HashMap<SourceLine<'a>, usize> = HashMap::with_capacity(new.len());
    for (j, line) in new.iter().enumerate() {
        *new_counts.entry(*line).or_insert(0) += 1;
        new_pos.insert(*line, j);
    }

    let mut pairs: Vec<(usize, usize)> = Vec::new();
    for (i, line) in old.iter().enumerate() {
        if old_counts.get(line) == Some(&1)
            && new_counts.get(line) == Some(&1)
            && let Some(&j) = new_pos.get(line)
        {
            pairs.push((i, j));
        }
    }
    if pairs.is_empty() {
        return pairs;
    }

    let mut tails: Vec<usize> = Vec::new();
    let mut prev: Vec<Option<usize>> = vec![None; pairs.len()];
    for idx in 0..pairs.len() {
        let target = pairs[idx].1;
        let pos = tails.partition_point(|&ti| pairs[ti].1 < target);
        if pos > 0 {
            prev[idx] = Some(tails[pos - 1]);
        }
        if pos == tails.len() {
            tails.push(idx);
        } else {
            tails[pos] = idx;
        }
    }

    let mut anchors = Vec::with_capacity(tails.len());
    let mut cur = tails.last().copied();
    while let Some(idx) = cur {
        anchors.push(pairs[idx]);
        cur = prev[idx];
    }
    anchors.reverse();
    anchors
}

fn myers_diff<'a>(
    old: &[SourceLine<'a>],
    new: &[SourceLine<'a>],
    old_offset: usize,
    new_offset: usize,
    out: &mut Vec<EditOp<'a>>,
    max_bound: usize,
) -> bool {
    let n = old.len();
    let m = new.len();
    if n == 0 {
        for (j, line) in new.iter().enumerate() {
            out.push(EditOp::Insert(new_offset + j + 1, *line));
        }
        return true;
    }
    if m == 0 {
        for (i, line) in old.iter().enumerate() {
            out.push(EditOp::Delete(old_offset + i + 1, *line));
        }
        return true;
    }

    let max_d = (n + m).min(max_bound);
    let v_offset = max_d as isize;
    let mut v = vec![0usize; 2 * max_d + 1];
    let mut trace: Vec<Vec<usize>> = Vec::new();
    let mut found_d: Option<usize> = None;

    'outer: for d in 0..=max_d {
        let mut x_d = vec![0usize; 2 * d + 1];
        let d_isize = d as isize;
        let mut k = -d_isize;
        while k <= d_isize {
            let idx = (k + v_offset) as usize;
            let mut x = if k == -d_isize || (k != d_isize && v[idx - 1] < v[idx + 1]) {
                v[idx + 1]
            } else {
                v[idx - 1] + 1
            };
            let mut y = (x as isize - k) as usize;
            while x < n && y < m && old[x] == new[y] {
                x += 1;
                y += 1;
            }
            v[idx] = x;
            x_d[(k + d_isize) as usize] = x;
            if x >= n && y >= m {
                trace.push(x_d);
                found_d = Some(d);
                break 'outer;
            }
            k += 2;
        }
        trace.push(x_d);
    }

    let Some(final_d) = found_d else {
        return false;
    };

    let mut rev_ops: Vec<EditOp<'a>> = Vec::new();
    let mut x = n;
    let mut y = m;

    for d in (1..=final_d).rev() {
        let prev = &trace[d - 1];
        let prev_d = (d - 1) as isize;
        let k = x as isize - y as isize;

        let prev_k = if k == -(d as isize)
            || (k != d as isize
                && prev[(k - 1 + prev_d) as usize] < prev[(k + 1 + prev_d) as usize])
        {
            k + 1
        } else {
            k - 1
        };

        let prev_x = prev[(prev_k + prev_d) as usize];
        let prev_y = (prev_x as isize - prev_k) as usize;

        while x > prev_x && y > prev_y {
            x -= 1;
            y -= 1;
            rev_ops.push(EditOp::Equal(
                old_offset + x + 1,
                new_offset + y + 1,
                old[x],
            ));
        }

        if x == prev_x {
            y -= 1;
            rev_ops.push(EditOp::Insert(new_offset + y + 1, new[y]));
        } else {
            x -= 1;
            rev_ops.push(EditOp::Delete(old_offset + x + 1, old[x]));
        }
    }

    while x > 0 && y > 0 {
        x -= 1;
        y -= 1;
        rev_ops.push(EditOp::Equal(
            old_offset + x + 1,
            new_offset + y + 1,
            old[x],
        ));
    }

    rev_ops.reverse();
    out.extend(rev_ops);
    true
}

fn build_hunks(ops: &[EditOp<'_>], context_lines: usize) -> (Vec<DiffHunk>, Vec<Vec<bool>>) {
    let mut cursors_before: Vec<(u32, u32)> = Vec::with_capacity(ops.len());
    let mut old_cur = 0u32;
    let mut new_cur = 0u32;
    for op in ops {
        cursors_before.push((old_cur, new_cur));
        match op {
            EditOp::Equal(o, n, _) => {
                old_cur = *o as u32;
                new_cur = *n as u32;
            }
            EditOp::Delete(o, _) => {
                old_cur = *o as u32;
            }
            EditOp::Insert(n, _) => {
                new_cur = *n as u32;
            }
        }
    }

    let change_indices: Vec<usize> = ops
        .iter()
        .enumerate()
        .filter_map(|(idx, op)| match op {
            EditOp::Equal(_, _, _) => None,
            _ => Some(idx),
        })
        .collect();

    if change_indices.is_empty() {
        return (Vec::new(), Vec::new());
    }

    let mut ranges: Vec<(usize, usize)> = Vec::new();
    for idx in change_indices {
        let start = idx.saturating_sub(context_lines);
        let end = (idx + context_lines + 1).min(ops.len());
        if let Some(last) = ranges.last_mut()
            && start <= last.1
        {
            last.1 = last.1.max(end);
        } else {
            ranges.push((start, end));
        }
    }

    let mut hunks = Vec::with_capacity(ranges.len());
    let mut newline_flags = Vec::with_capacity(ranges.len());

    for (start, end) in ranges {
        let slice = &ops[start..end];
        let (old_before, new_before) = cursors_before[start];

        let old_start = slice
            .iter()
            .find_map(|op| match op {
                EditOp::Equal(o, _, _) | EditOp::Delete(o, _) => Some(*o as u32),
                EditOp::Insert(_, _) => None,
            })
            .unwrap_or(old_before);
        let new_start = slice
            .iter()
            .find_map(|op| match op {
                EditOp::Equal(_, n, _) | EditOp::Insert(n, _) => Some(*n as u32),
                EditOp::Delete(_, _) => None,
            })
            .unwrap_or(new_before);

        let mut old_count = 0u32;
        let mut new_count = 0u32;
        let mut lines: Vec<DiffLine> = Vec::with_capacity(slice.len());
        let mut has_nl: Vec<bool> = Vec::with_capacity(slice.len());

        for op in slice {
            match op {
                EditOp::Equal(o, n, src) => {
                    old_count += 1;
                    new_count += 1;
                    has_nl.push(src.has_newline);
                    lines.push(DiffLine {
                        kind: "context".to_string(),
                        old_line: Some(*o as u32),
                        new_line: Some(*n as u32),
                        text: src.text.to_string(),
                        word_spans: Vec::new(),
                    });
                }
                EditOp::Delete(o, src) => {
                    old_count += 1;
                    has_nl.push(src.has_newline);
                    lines.push(DiffLine {
                        kind: "removed".to_string(),
                        old_line: Some(*o as u32),
                        new_line: None,
                        text: src.text.to_string(),
                        word_spans: Vec::new(),
                    });
                }
                EditOp::Insert(n, src) => {
                    new_count += 1;
                    has_nl.push(src.has_newline);
                    lines.push(DiffLine {
                        kind: "added".to_string(),
                        old_line: None,
                        new_line: Some(*n as u32),
                        text: src.text.to_string(),
                        word_spans: Vec::new(),
                    });
                }
            }
        }

        annotate_inline_word_spans(&mut lines);
        hunks.push(DiffHunk {
            old_start,
            old_count,
            new_start,
            new_count,
            lines,
        });
        newline_flags.push(has_nl);
    }

    (hunks, newline_flags)
}

fn annotate_inline_word_spans(lines: &mut [DiffLine]) {
    let mut i = 0usize;
    while i < lines.len() {
        let del_start = i;
        while i < lines.len() && lines[i].kind == "removed" {
            i += 1;
        }
        let del_end = i;
        let add_start = i;
        while i < lines.len() && lines[i].kind == "added" {
            i += 1;
        }
        let add_end = i;

        let pairs = (del_end - del_start).min(add_end - add_start);
        for p in 0..pairs {
            let (old_spans, new_spans) =
                diff_words(&lines[del_start + p].text, &lines[add_start + p].text);
            lines[del_start + p].word_spans = old_spans;
            lines[add_start + p].word_spans = new_spans;
        }

        if del_start == add_end {
            i += 1;
        }
    }
}

fn diff_words(old_line: &str, new_line: &str) -> (Vec<WordSpan>, Vec<WordSpan>) {
    let old_tokens = tokenize(old_line);
    let new_tokens = tokenize(new_line);

    let mut prefix = 0usize;
    while prefix < old_tokens.len()
        && prefix < new_tokens.len()
        && old_tokens[prefix] == new_tokens[prefix]
    {
        prefix += 1;
    }
    let mut old_end = old_tokens.len();
    let mut new_end = new_tokens.len();
    while old_end > prefix && new_end > prefix && old_tokens[old_end - 1] == new_tokens[new_end - 1]
    {
        old_end -= 1;
        new_end -= 1;
    }

    let old_spans = build_spans(&old_tokens, prefix, old_end, "removed");
    let new_spans = build_spans(&new_tokens, prefix, new_end, "added");
    (old_spans, new_spans)
}

fn build_spans(tokens: &[&str], prefix: usize, mid_end: usize, change_kind: &str) -> Vec<WordSpan> {
    let mut spans = Vec::new();
    if prefix > 0 {
        spans.push(WordSpan {
            kind: "equal".to_string(),
            text: tokens[..prefix].concat(),
        });
    }
    if mid_end > prefix {
        spans.push(WordSpan {
            kind: change_kind.to_string(),
            text: tokens[prefix..mid_end].concat(),
        });
    }
    if mid_end < tokens.len() {
        spans.push(WordSpan {
            kind: "equal".to_string(),
            text: tokens[mid_end..].concat(),
        });
    }
    spans
}

fn tokenize(s: &str) -> Vec<&str> {
    let mut tokens = Vec::new();
    let mut start = 0usize;
    let mut prev_ws: Option<bool> = None;

    for (idx, ch) in s.char_indices() {
        let is_ws = ch.is_whitespace();
        if let Some(pw) = prev_ws
            && pw != is_ws
        {
            tokens.push(&s[start..idx]);
            start = idx;
        }
        prev_ws = Some(is_ws);
    }
    if start < s.len() {
        tokens.push(&s[start..]);
    }
    tokens
}

fn render_unified_patch(hunks: &[DiffHunk], newline_flags: &[Vec<bool>]) -> String {
    if hunks.is_empty() {
        return String::new();
    }
    let mut out = String::from("--- a/config\n+++ b/config\n");
    for (hunk, has_nl_list) in hunks.iter().zip(newline_flags.iter()) {
        out.push_str(&format!(
            "@@ -{},{} +{},{} @@\n",
            hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count
        ));
        for (line, has_nl) in hunk.lines.iter().zip(has_nl_list.iter()) {
            let prefix = match line.kind.as_str() {
                "added" => '+',
                "removed" => '-',
                _ => ' ',
            };
            out.push(prefix);
            out.push_str(&line.text);
            out.push('\n');
            if !has_nl {
                out.push_str("\\ No newline at end of file\n");
            }
        }
    }
    out
}
