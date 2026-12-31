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
use std::collections::{BTreeMap, BTreeSet};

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

#[derive(Debug, Clone, PartialEq, Eq)]
enum EditOp<'a> {
    Equal(usize, usize, &'a str),
    Delete(usize, &'a str),
    Insert(usize, &'a str),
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

    let hunks = build_hunks(&ops, context_lines);
    let unified_patch = render_unified_patch(&hunks);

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

fn split_lines(text: &str) -> Vec<&str> {
    if text.is_empty() {
        return Vec::new();
    }
    let lines: Vec<&str> = text.split('\n').collect();
    if text.ends_with('\n') && lines.last() == Some(&"") {
        lines[..lines.len() - 1].to_vec()
    } else {
        lines
    }
}

/// LCS diff with prefix/suffix trimming and a size guard so pathological
/// multi-megabyte configs stay bounded.
fn compute_line_ops<'a>(old: &[&'a str], new: &[&'a str]) -> Vec<EditOp<'a>> {
    let mut prefix = 0usize;
    while prefix < old.len() && prefix < new.len() && old[prefix] == new[prefix] {
        prefix += 1;
    }
    let mut old_end = old.len();
    let mut new_end = new.len();
    while old_end > prefix && new_end > prefix && old[old_end - 1] == new[new_end - 1] {
        old_end -= 1;
        new_end -= 1;
    }

    let mut ops = Vec::new();
    for (i, line) in old[..prefix].iter().enumerate() {
        ops.push(EditOp::Equal(i + 1, i + 1, line));
    }

    let old_mid = &old[prefix..old_end];
    let new_mid = &new[prefix..new_end];

    if old_mid.len().saturating_mul(new_mid.len()) <= 4_000_000 {
        let m = old_mid.len();
        let n = new_mid.len();
        let mut dp = vec![vec![0u32; n + 1]; m + 1];
        for i in (0..m).rev() {
            for j in (0..n).rev() {
                if old_mid[i] == new_mid[j] {
                    dp[i][j] = dp[i + 1][j + 1] + 1;
                } else {
                    dp[i][j] = dp[i + 1][j].max(dp[i][j + 1]);
                }
            }
        }
        let mut i = 0usize;
        let mut j = 0usize;
        while i < m && j < n {
            if old_mid[i] == new_mid[j] {
                ops.push(EditOp::Equal(prefix + i + 1, prefix + j + 1, old_mid[i]));
                i += 1;
                j += 1;
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                ops.push(EditOp::Delete(prefix + i + 1, old_mid[i]));
                i += 1;
            } else {
                ops.push(EditOp::Insert(prefix + j + 1, new_mid[j]));
                j += 1;
            }
        }
        while i < m {
            ops.push(EditOp::Delete(prefix + i + 1, old_mid[i]));
            i += 1;
        }
        while j < n {
            ops.push(EditOp::Insert(prefix + j + 1, new_mid[j]));
            j += 1;
        }
    } else {
        for (i, line) in old_mid.iter().enumerate() {
            ops.push(EditOp::Delete(prefix + i + 1, line));
        }
        for (j, line) in new_mid.iter().enumerate() {
            ops.push(EditOp::Insert(prefix + j + 1, line));
        }
    }

    for k in 0..(old.len() - old_end) {
        ops.push(EditOp::Equal(
            old_end + k + 1,
            new_end + k + 1,
            old[old_end + k],
        ));
    }

    ops
}

fn build_hunks(ops: &[EditOp<'_>], context_lines: usize) -> Vec<DiffHunk> {
    let change_indices: Vec<usize> = ops
        .iter()
        .enumerate()
        .filter_map(|(idx, op)| match op {
            EditOp::Equal(_, _, _) => None,
            _ => Some(idx),
        })
        .collect();

    if change_indices.is_empty() {
        return Vec::new();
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
    for (start, end) in ranges {
        let slice = &ops[start..end];
        let old_start = slice
            .iter()
            .find_map(|op| match op {
                EditOp::Equal(o, _, _) | EditOp::Delete(o, _) => Some(*o as u32),
                EditOp::Insert(_, _) => None,
            })
            .unwrap_or(0);
        let new_start = slice
            .iter()
            .find_map(|op| match op {
                EditOp::Equal(_, n, _) | EditOp::Insert(n, _) => Some(*n as u32),
                EditOp::Delete(_, _) => None,
            })
            .unwrap_or(0);

        let mut old_count = 0u32;
        let mut new_count = 0u32;
        let mut lines: Vec<DiffLine> = Vec::with_capacity(slice.len());

        for op in slice {
            match op {
                EditOp::Equal(o, n, text) => {
                    old_count += 1;
                    new_count += 1;
                    lines.push(DiffLine {
                        kind: "context".to_string(),
                        old_line: Some(*o as u32),
                        new_line: Some(*n as u32),
                        text: (*text).to_string(),
                        word_spans: Vec::new(),
                    });
                }
                EditOp::Delete(o, text) => {
                    old_count += 1;
                    lines.push(DiffLine {
                        kind: "removed".to_string(),
                        old_line: Some(*o as u32),
                        new_line: None,
                        text: (*text).to_string(),
                        word_spans: Vec::new(),
                    });
                }
                EditOp::Insert(n, text) => {
                    new_count += 1;
                    lines.push(DiffLine {
                        kind: "added".to_string(),
                        old_line: None,
                        new_line: Some(*n as u32),
                        text: (*text).to_string(),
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
    }
    hunks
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

fn render_unified_patch(hunks: &[DiffHunk]) -> String {
    if hunks.is_empty() {
        return String::new();
    }
    let mut out = String::from("--- a/config\n+++ b/config\n");
    for hunk in hunks {
        out.push_str(&format!(
            "@@ -{},{} +{},{} @@\n",
            hunk.old_start, hunk.old_count, hunk.new_start, hunk.new_count
        ));
        for line in &hunk.lines {
            let prefix = match line.kind.as_str() {
                "added" => '+',
                "removed" => '-',
                _ => ' ',
            };
            out.push(prefix);
            out.push_str(&line.text);
            out.push('\n');
        }
    }
    out
}
