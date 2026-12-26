//! NATS-wildcard (`*`, `>`, exact tokens) and `subject_prefix` trie.
//!
//! Supports both:
//! - Exact NATS wildcard patterns inserted via [`SubjectTrie::insert_pattern`]
//!   (tokens split on `.`, `*` matches any single token, `>` matches one or more
//!   trailing tokens).
//! - Arbitrary `String.starts_with?` prefix anchors inserted via
//!   [`SubjectTrie::insert_prefix`], stored at the longest complete dot-separated
//!   token node so lookup stays `O(trie depth)` with zero false negatives.

use std::collections::HashMap;

#[derive(Debug, Default)]
struct TrieNode {
    children: HashMap<String, TrieNode>,
    single_wildcard: Option<Box<TrieNode>>,
    /// Rule indices anchored by a trailing `>` wildcard at this node.
    tail_wildcard_rules: Vec<usize>,
    /// Rule indices whose exact pattern ends at this node.
    exact_rules: Vec<usize>,
    /// Rule indices anchored by a `subject_prefix` that reaches this node
    /// (verified with exact `starts_with` in the matcher).
    prefix_rules: Vec<usize>,
}

/// Subject lookup trie for `O(depth)` candidate selection.
#[derive(Debug, Default)]
pub struct SubjectTrie {
    root: TrieNode,
    /// Prefix rules that have no complete dot-separated token (e.g. `"logs"` or `""`).
    root_prefix_rules: Vec<usize>,
}

impl SubjectTrie {
    pub fn new() -> Self {
        Self::default()
    }

    /// Inserts a NATS wildcard subject pattern (`*`, `>`, exact dot-separated tokens).
    pub fn insert_pattern(&mut self, pattern: &str, rule_idx: usize) {
        if pattern.is_empty() {
            return;
        }
        let tokens: Vec<&str> = pattern.split('.').collect();
        let mut node = &mut self.root;
        for (i, token) in tokens.iter().enumerate() {
            if *token == ">" {
                node.tail_wildcard_rules.push(rule_idx);
                return;
            }
            if *token == "*" {
                node = node.single_wildcard.get_or_insert_with(Box::default);
            } else {
                node = node.children.entry((*token).to_owned()).or_default();
            }
            if i + 1 == tokens.len() {
                node.exact_rules.push(rule_idx);
            }
        }
    }

    /// Inserts a `subject_prefix` anchor matching `String.starts_with?(subject, prefix)`.
    ///
    /// Anchoring rules:
    /// - `"logs.internal.health"` -> tokens `["logs", "internal", "health"]`?
    ///   WAIT: `"logs.internal.health_v2"` has token `"health_v2"`, NOT `"health"`,
    ///   so only tokens followed by `.` are guaranteed exact tokens of every matching
    ///   subject!
    ///   Therefore:
    ///   - `"logs.internal.health."` -> full dot tokens `["logs", "internal", "health"]`
    ///   - `"logs.internal.health"` -> guaranteed full dot tokens `["logs", "internal"]`
    ///   - `"logs."` -> guaranteed full dot token `["logs"]`
    ///   - `"falco"` -> root prefix list (matches `"falco"`, `"falco.foo"`, `"falcon"`)
    ///
    /// Every rule placed at an ancestor node is still verified with exact
    /// `subject.starts_with(prefix)` during matching, so false positives are
    /// eliminated and false negatives are mathematically impossible.
    pub fn insert_prefix(&mut self, prefix: &str, rule_idx: usize) {
        let Some(last_dot) = prefix.rfind('.') else {
            self.root_prefix_rules.push(rule_idx);
            return;
        };
        let complete = &prefix[..last_dot];
        if complete.is_empty() {
            self.root_prefix_rules.push(rule_idx);
            return;
        }
        let mut node = &mut self.root;
        for token in complete.split('.') {
            if token.is_empty() {
                node.prefix_rules.push(rule_idx);
                return;
            }
            node = node.children.entry(token.to_owned()).or_default();
        }
        node.prefix_rules.push(rule_idx);
    }

    /// Appends all candidate rule indices that may match `subject`.
    pub fn lookup(&self, subject: &str, out: &mut Vec<usize>) {
        out.extend_from_slice(&self.root_prefix_rules);

        if subject.is_empty() {
            return;
        }
        lookup_split(&self.root, subject, out);
    }

    pub fn is_empty(&self) -> bool {
        self.root_prefix_rules.is_empty()
            && self.root.children.is_empty()
            && self.root.single_wildcard.is_none()
            && self.root.tail_wildcard_rules.is_empty()
            && self.root.exact_rules.is_empty()
            && self.root.prefix_rules.is_empty()
    }
}

fn lookup_split(node: &TrieNode, remaining: &str, out: &mut Vec<usize>) {
    // Prefix rules anchored at this ancestor cover all deeper tokens.
    if !node.prefix_rules.is_empty() {
        out.extend_from_slice(&node.prefix_rules);
    }
    // Tail wildcard `>` at this node matches one or more remaining tokens.
    if !node.tail_wildcard_rules.is_empty() {
        out.extend_from_slice(&node.tail_wildcard_rules);
    }

    let (token, rest) = match remaining.split_once('.') {
        Some((t, r)) => (t, Some(r)),
        None => (remaining, None),
    };

    if let Some(child) = node.children.get(token) {
        match rest {
            Some(r) => lookup_split(child, r, out),
            None => {
                out.extend_from_slice(&child.exact_rules);
                out.extend_from_slice(&child.prefix_rules);
            }
        }
    }
    if let Some(wildcard) = &node.single_wildcard {
        match rest {
            Some(r) => lookup_split(wildcard, r, out),
            None => {
                out.extend_from_slice(&wildcard.exact_rules);
                out.extend_from_slice(&wildcard.prefix_rules);
            }
        }
    }
}
