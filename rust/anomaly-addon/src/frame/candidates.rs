use super::*;

pub(super) fn push_evaluated_candidates(
    candidates: &mut Vec<EmissionCandidate>,
    ctx: CandidateContext<'_>,
    evaluated: TransitionVerdict,
) {
    if matches!(
        evaluated.transition,
        AnomalyTransition::Open | AnomalyTransition::Update | AnomalyTransition::Clear
    ) {
        let observed_at_unix_nano = evaluated
            .verdict
            .observed_at_unix_nano
            .unwrap_or(ctx.point.observed_at_unix_nano);
        let record = verdict_record_with_policy(
            ctx.resource,
            ctx.metric,
            ctx.point,
            ctx.series_key,
            &evaluated.verdict,
            VerdictRecordOptions {
                transition: evaluated.transition,
                episode: evaluated.episode,
                critical_min_duration_secs: ctx.engine_config.critical_min_duration_secs,
                abs_effect_floor: ctx.profile.abs_effect_floor,
                severity_policy: ctx.severity_policy,
                clear_reason: evaluated.clear_reason,
                update_reason: evaluated.update_reason,
                reopen_count: evaluated.reopen_count,
            },
        );
        candidates.push(EmissionCandidate::new(
            record,
            ctx.series_key.to_string(),
            ctx.metric_class.to_string(),
            evaluated.transition,
            observed_at_unix_nano,
        ));
    }

    // Additive sustained-drift finding: a CUSUM alarm the point z-score missed
    // (already gated against a same-sample breach in the engine), emitted
    // through the same OCSF path but marked `cusum_drift` so a gradual drift/leak
    // is distinct from a spike.
    if let Some(drift) = evaluated.cusum_drift {
        let observed_at_unix_nano = evaluated
            .verdict
            .observed_at_unix_nano
            .unwrap_or(ctx.point.observed_at_unix_nano);
        let transition = drift.transition;
        let record = cusum_drift_record_with_policy(
            ctx.resource,
            ctx.metric,
            ctx.point,
            ctx.series_key,
            &evaluated.verdict,
            drift,
            CusumDriftRecordOptions {
                drift_escalate_after_secs: ctx.engine_config.drift_escalate_after_secs,
                severity_policy: ctx.severity_policy,
            },
        );
        candidates.push(EmissionCandidate::new(
            record,
            ctx.series_key.to_string(),
            ctx.metric_class.to_string(),
            transition,
            observed_at_unix_nano,
        ));
    }
}

pub(super) fn compact_latest_by_series(
    candidates: Vec<EmissionCandidate>,
    accounting: &mut EmissionAccounting,
) -> Vec<EmissionCandidate> {
    let mut groups: BTreeMap<String, Vec<EmissionCandidate>> = BTreeMap::new();
    for candidate in candidates {
        groups
            .entry(candidate.series_key.clone())
            .or_default()
            .push(candidate);
    }

    let mut compacted = Vec::new();
    for (_series_key, mut group) in groups {
        if group.len() == 1 {
            compacted.push(group.remove(0));
            continue;
        }

        let open_then_clear = group
            .first()
            .is_some_and(|candidate| candidate.transition == AnomalyTransition::Open)
            && group
                .last()
                .is_some_and(|candidate| candidate.transition == AnomalyTransition::Clear);

        if open_then_clear {
            for candidate in &group {
                accounting.account_compacted(candidate);
            }
            continue;
        }

        let keep_index = group.len() - 1;
        for (index, candidate) in group.into_iter().enumerate() {
            if index == keep_index {
                compacted.push(candidate);
            } else {
                accounting.account_compacted(&candidate);
            }
        }
    }

    compacted
}

pub(super) fn apply_emission_budget(
    mut candidates: Vec<EmissionCandidate>,
    budget_per_tick: usize,
    accounting: &mut EmissionAccounting,
) -> Vec<EmissionCandidate> {
    let mut selected = Vec::new();
    let mut non_clear = Vec::new();

    for candidate in candidates.drain(..) {
        if candidate.transition == AnomalyTransition::Clear {
            selected.push(candidate);
        } else {
            non_clear.push(candidate);
        }
    }

    sort_candidates_for_budget(&mut non_clear);

    let budget = budget_per_tick.max(1);
    let open_reserve = ((budget * OPEN_RESERVE_PERCENT).div_ceil(100)).max(1);
    let mut selected_non_clear = HashSet::new();
    let mut remaining = budget;
    let mut reserved_opens = open_reserve.min(budget);

    for (index, candidate) in non_clear.iter().enumerate() {
        if remaining == 0 || reserved_opens == 0 {
            break;
        }
        if candidate.transition == AnomalyTransition::Open {
            selected_non_clear.insert(index);
            remaining -= 1;
            reserved_opens -= 1;
        }
    }

    for (index, _candidate) in non_clear.iter().enumerate() {
        if remaining == 0 {
            break;
        }
        if selected_non_clear.insert(index) {
            remaining -= 1;
        }
    }

    for (index, candidate) in non_clear.into_iter().enumerate() {
        if selected_non_clear.contains(&index) {
            selected.push(candidate);
        } else {
            accounting.account_budget(&candidate);
        }
    }

    selected
}

fn sort_candidates_for_budget(candidates: &mut [EmissionCandidate]) {
    candidates.sort_by(|left, right| {
        candidate_priority(left)
            .cmp(&candidate_priority(right))
            .then_with(|| right.severity_id.cmp(&left.severity_id))
            .then_with(|| left.observed_at_unix_nano.cmp(&right.observed_at_unix_nano))
            .then_with(|| left.series_key.cmp(&right.series_key))
    });
}

fn candidate_priority(candidate: &EmissionCandidate) -> u8 {
    match candidate.transition {
        AnomalyTransition::Clear => 0,
        AnomalyTransition::Open if candidate.severity_id >= 4 => 1,
        AnomalyTransition::Open => 2,
        AnomalyTransition::Update => 3,
        AnomalyTransition::None => 4,
    }
}
