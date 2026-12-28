// Licensed under the Apache License, Version 2.0

use super::*;

#[test]
fn output_recycling_retains_at_most_one_queue_of_each_kind() {
    use serviceradar_telemetry_proto::{ServiceCatalogObservation, state_input::Payload};

    let mut out = TransformOutputs::default();
    for _ in 0..4_097 {
        out.candidates.push(Candidate::default());
        out.deferred_candidates.push(Candidate::default());
        out.state_inputs.push(StateInput {
            payload: Some(Payload::ServiceCatalogObservation(
                ServiceCatalogObservation::default(),
            )),
            ..Default::default()
        });
    }
    out.clear();
    assert!(out.is_empty());
    assert_eq!(out.candidate_pool.len(), 4_096);
    assert_eq!(out.catalog_pool.len(), 4_096);
}
