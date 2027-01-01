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

mod myers;
mod render;

use crate::stanzas::ConfigStanza;
use myers::compute_line_ops;
use render::{build_hunks, render_unified_patch};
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

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub(super) struct SourceLine<'a> {
    pub(super) text: &'a str,
    pub(super) has_newline: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum EditOp<'a> {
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
