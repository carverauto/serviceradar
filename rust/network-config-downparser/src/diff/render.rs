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

use super::{DiffHunk, DiffLine, EditOp, WordSpan};

pub(super) fn build_hunks(
    ops: &[EditOp<'_>],
    context_lines: usize,
) -> (Vec<DiffHunk>, Vec<Vec<bool>>) {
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

pub(super) fn render_unified_patch(hunks: &[DiffHunk], newline_flags: &[Vec<bool>]) -> String {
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
