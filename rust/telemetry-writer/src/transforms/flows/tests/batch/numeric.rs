// Copyright 2026 Carver Automation Corporation.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

use super::*;
use crate::transforms::flows::proto_scan::scan_flow_message;

const REPEATED_U32: [u32; 5] = [80, 81, 101, 102, 104];

fn routed_flow() -> Vec<u8> {
    let mut flow = netflow(&[(18, 7), (102, 64496)]);
    pb::bytes(11, &[192, 0, 2, 1], &mut flow);
    flow
}

fn assert_rejected(flow: &[u8]) {
    let valid = routed_flow();
    let batch = encode_flow_batch(&[flow]);
    let batch_after_valid = encode_flow_batch(&[&valid, flow]);
    let mut attributed = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut attributed);
    pb::bytes(2, flow, &mut attributed);
    let mut attributed_merged = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut attributed_merged);
    pb::bytes(2, flow, &mut attributed_merged);
    pb::bytes(2, &valid, &mut attributed_merged);
    for (payload, content_type) in [
        (flow, None),
        (&attributed, None),
        (&attributed_merged, None),
        (&batch, Some(FLOW_BATCH_CONTENT_TYPE)),
        (&batch_after_valid, Some(FLOW_BATCH_CONTENT_TYPE)),
    ] {
        assert_transform_rejected(payload, content_type, "invalid_flow_protobuf");
    }
}

fn assert_transform_rejected(payload: &[u8], content_type: Option<&str>, expected_reason: &str) {
    let snapshots = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    let mut sinks = make_sinks();
    let mut out = TransformOutputs::default();
    let outcome = transform_flows(
        &flow_msg_view("flows.raw.netflow", payload, content_type),
        &ctx,
        &mut ScratchArena::with_defaults(),
        &mut sinks,
        &mut out,
    )
    .unwrap();
    assert_eq!(reason(&outcome), expected_reason);
    assert!(
        sinks
            .iter()
            .all(|s| s.row_count() == 0 && s.bytes().is_empty() && s.slices().is_empty())
    );
    assert!(out.is_empty());
}

#[test]
fn overflowing_interface_never_aliases_an_existing_interface() {
    let mut flow = routed_flow();
    pb::uint(18, (1 << 32) + 7, &mut flow);
    assert_rejected(&flow);
}

#[test]
fn truncated_packed_values_reject_the_whole_record() {
    for tag in [101, 102, 80, 81, 103, 104] {
        let mut flow = routed_flow();
        pb::bytes(tag, &[1, 0x80], &mut flow);
        assert_rejected(&flow);
    }
}

#[test]
fn late_batch_rejection_and_repeated_attribution_occurrences_leave_no_output() {
    let valid = routed_flow();

    let mut out_of_range_frame = routed_flow();
    pb::uint(9, u64::MAX, &mut out_of_range_frame);
    let range_batch = encode_flow_batch(&[&valid, &out_of_range_frame]);
    assert_transform_rejected(
        &range_batch,
        Some(FLOW_BATCH_CONTENT_TYPE),
        "flow_field_out_of_range",
    );

    let mut truncated_batch = encode_flow_batch(&[&valid]);
    truncated_batch.extend_from_slice(&[0x0a, 0x10, 0x01]);
    assert_transform_rejected(
        &truncated_batch,
        Some(FLOW_BATCH_CONTENT_TYPE),
        "invalid_flow_batch_protobuf",
    );

    let mut bad_attr = Vec::new();
    pb::uint(1, 1 << 32, &mut bad_attr);
    let mut good_attr = Vec::new();
    pb::uint(1, 42, &mut good_attr);
    let mut envelope = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut envelope);
    pb::bytes(2, &valid, &mut envelope);
    pb::bytes(3, &bad_attr, &mut envelope);
    pb::bytes(3, &good_attr, &mut envelope);
    assert_transform_rejected(&envelope, None, "invalid_flow_protobuf");
}

#[test]
fn repeated_attributed_flow_occurrences_merge_as_path_and_communities() {
    use serviceradar_telemetry_proto::state_input::Payload;

    let mut first = routed_flow();
    pb::uint(101, 65537, &mut first);
    let mut second = Vec::new();
    pb::uint(19, 8, &mut second);
    pb::uint(101, 65538, &mut second);
    pb::uint(102, 64497, &mut second);

    let mut envelope = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut envelope);
    pb::bytes(2, &first, &mut envelope);
    pb::bytes(2, &second, &mut envelope);

    let mut outputs = TransformOutputs::default();
    let (outcome, mut sinks) = run_with_outputs(
        transform_flows,
        "flows.raw.netflow",
        &envelope,
        &mut outputs,
    );
    assert_eq!(outcome, TransformOutcome::Stored);
    let row = only_row(&mut sinks, TableId::OcsfNetworkActivity);
    assert_eq!(row["input_snmp"], 7);
    assert_eq!(row["output_snmp"], 8);
    let bgp = outputs
        .state_inputs
        .iter()
        .find_map(|s| match &s.payload {
            Some(Payload::BgpRoutingObservation(b)) => Some(b),
            _ => None,
        })
        .expect("bgp observation");
    let meta: Value = serde_json::from_str(&bgp.metadata_json).unwrap();
    assert_eq!(meta["as_path"], serde_json::json!([64496, 64497]));
    assert_eq!(meta["bgp_communities"], serde_json::json!([65537, 65538]));
}

#[test]
fn every_uint32_checks_the_width_including_fields_we_do_not_store() {
    for tag in [4, 70, 71, 106]
        .into_iter()
        .chain(13..=26)
        .chain(29..=38)
        .chain(REPEATED_U32)
    {
        let mut flow = routed_flow();
        pb::uint(tag, u32::MAX.into(), &mut flow);
        assert!(scan_flow_message(&flow).is_ok(), "max uint32, tag {tag}");
        pb::uint(tag, 1 << 32, &mut flow);
        assert!(scan_flow_message(&flow).is_err(), "overflow, tag {tag}");
    }
}

#[test]
fn enum_fields_accept_sign_extended_values_and_reject_overflow() {
    for tag in [1, 103] {
        let mut flow = routed_flow();
        pb::uint(tag, u64::MAX, &mut flow);
        assert!(scan_flow_message(&flow).is_ok());
        pb::uint(tag, 1 << 32, &mut flow);
        assert!(scan_flow_message(&flow).is_err());
    }
    let mut packed = Vec::new();
    let mut flow = routed_flow();
    pb::varint(u64::MAX, &mut packed);
    pb::bytes(103, &packed, &mut flow);
    assert!(scan_flow_message(&flow).is_ok());
    pb::varint(1 << 32, &mut packed);
    pb::bytes(103, &packed, &mut flow);
    assert!(scan_flow_message(&flow).is_err());
}

#[hegel::test]
fn repeated_uint32_has_the_same_limits_in_both_encodings(tc: hegel::TestCase) {
    use hegel::generators as gs;

    let tag = tc.draw(gs::sampled_from(&REPEATED_U32));
    let good = tc.draw(gs::integers::<u32>());
    let bad = tc.draw(gs::integers::<u64>().min_value(1 << 32));
    let mut packed = Vec::new();
    pb::varint(good.into(), &mut packed);
    let mut flow = routed_flow();
    pb::bytes(tag, &packed, &mut flow);
    pb::uint(tag, good.into(), &mut flow);
    assert!(scan_flow_message(&flow).is_ok());

    let mut unpacked = flow.clone();
    pb::uint(tag, bad, &mut unpacked);
    assert!(scan_flow_message(&unpacked).is_err());

    pb::varint(bad, &mut packed);
    pb::bytes(tag, &packed, &mut flow);
    assert!(scan_flow_message(&flow).is_err());
}

#[test]
fn rejected_batch_preserves_prior_rows_and_allows_retry() {
    use serviceradar_telemetry_proto::state_input::Payload;

    let snapshots = SnapshotRegistry::new();
    let mut sinks = make_sinks();
    let mut outputs = TransformOutputs::default();
    let mut arena = ScratchArena::with_defaults();
    let apply = |idx,
                 frames: &[&[u8]],
                 arena: &mut ScratchArena,
                 sinks: &mut [TableRowSink],
                 out: &mut TransformOutputs| {
        let bytes = encode_flow_batch(frames);
        let mut msg = flow_msg_view("flows.raw.netflow", &bytes, Some(FLOW_BATCH_CONTENT_TYPE));
        msg.stream_seq += u64::from(idx);
        let ctx = TransformContext {
            snapshots: &snapshots,
            starrocks_enabled: true,
            msg_idx: idx,
        };
        transform_flows(&msg, &ctx, arena, sinks, out).unwrap()
    };

    let mut prior = routed_flow();
    pb::uint(18, 70_101, &mut prior);
    let mut next = routed_flow();
    pb::uint(18, 70_102, &mut next);
    let mut malformed = routed_flow();
    pb::bytes(102, &[0x80], &mut malformed);

    assert_eq!(
        apply(0, &[&prior], &mut arena, &mut sinks, &mut outputs),
        TransformOutcome::Stored
    );
    let sink = sink_for(&mut sinks, TableId::OcsfNetworkActivity).unwrap();
    let rows = sink.bytes().to_vec();
    let slices = sink.slices().to_vec();
    let inputs = outputs.state_inputs.clone();
    let keys = outputs.pending_seen_keys.to_vec();
    assert_eq!(keys.len(), 1);
    assert_eq!(inputs.len(), 2);

    let rejected = apply(
        1,
        &[&next, &malformed],
        &mut arena,
        &mut sinks,
        &mut outputs,
    );
    assert_eq!(reason(&rejected), "invalid_flow_protobuf");
    let sink = sink_for(&mut sinks, TableId::OcsfNetworkActivity).unwrap();
    assert_eq!(sink.row_count(), 1);
    assert_eq!(sink.bytes(), rows);
    assert_eq!(sink.slices(), slices);
    assert_eq!(outputs.state_inputs, inputs);
    assert_eq!(&*outputs.pending_seen_keys, keys);

    assert_eq!(
        apply(2, &[&next], &mut arena, &mut sinks, &mut outputs),
        TransformOutcome::Stored
    );
    assert_eq!(outputs.pending_seen_keys.len(), 2);
    let indexes: Vec<_> = outputs
        .state_inputs
        .iter()
        .filter_map(|input| match &input.payload {
            Some(Payload::NetflowInterfaceCacheEntry(entry)) => Some(entry.if_index),
            _ => None,
        })
        .collect();
    assert_eq!(indexes, [70_101, 70_102]);
    let sink = sink_for(&mut sinks, TableId::OcsfNetworkActivity).unwrap();
    assert_eq!(sink.row_count(), 2);
    assert_eq!(sink.slices()[1].msg_idx, 2);
}
