//! Compiled rule index for stateful alert rules and log promotion rules.
//!
//! Compiles an immutable, versioned [`RuleSetSnapshot`] into per-signal lookup
//! indexes (subject prefix trie, equality buckets for hot
//! fields, severity floor index, catch-all bucket, and lowercase body literals),
//! then matches incoming records in `O(trie depth + candidate rules)` with
//! predicate semantics matching `StatefulAlertEngine.RuleMatcher` and
//! `LogPromotion`.

mod compiler;
mod matcher;
mod model;
mod promotion;
mod record;
pub use record::{Node, RecordArena};
mod trie;

pub use compiler::{CompiledRuleIndex, IndexStats};
pub use matcher::{
    GroupKeyBuilder, GroupValue, MAX_GROUP_KEY_BYTES, anomaly_open_rule, build_group,
    canonicalize_group_key, event_candidate, event_matches, log_matches, metric_condition_result,
    metric_matches, rule_matches_event, rule_matches_log, rule_matches_metric, rule_recovers_event,
    unknown_match_keys,
};
pub use model::{
    CandidateMatch, IndexError, LogMatchOutput, PromotionMatch, PromotionRule, ReadFields,
    RecordView, RuleSetSnapshot, Signal, StatefulRule,
};
pub use promotion::{
    promotion_alert_enabled, resolve_promotion_severity, rule_matches_promotion,
    should_create_promotion_alert,
};
pub use trie::SubjectTrie;

#[cfg(test)]
mod tests;
