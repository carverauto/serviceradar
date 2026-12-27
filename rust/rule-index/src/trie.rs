use std::collections::HashMap;

#[derive(Debug, Default)]
pub struct SubjectTrie {
    children: HashMap<String, SubjectTrie>,
    prefix_rules: Vec<usize>,
}

impl SubjectTrie {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn insert_prefix(&mut self, prefix: &str, rule_idx: usize) {
        let mut node = self;
        let mut remaining = prefix;
        while let Some((token, rest)) = remaining.split_once('.') {
            remaining = rest;
            if token.is_empty() {
                break;
            }
            node = node.children.entry(token.to_owned()).or_default();
        }
        node.prefix_rules.push(rule_idx);
    }

    pub fn lookup(&self, subject: &str, out: &mut Vec<usize>) {
        let mut node = self;
        out.extend_from_slice(&node.prefix_rules);
        for token in subject.split('.') {
            let Some(child) = node.children.get(token) else {
                break;
            };
            node = child;
            out.extend_from_slice(&node.prefix_rules);
        }
    }
}
