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
    let batch = encode_flow_batch(&[flow]);
    let mut attributed = Vec::new();
    pb::str(1, ATTRIBUTED_EVENT_TYPE, &mut attributed);
    pb::bytes(2, flow, &mut attributed);
    let snapshots = SnapshotRegistry::new();
    let ctx = TransformContext {
        snapshots: &snapshots,
        starrocks_enabled: true,
        msg_idx: 0,
    };
    for (payload, content_type) in [
        (flow, None),
        (&attributed, None),
        (&batch, Some(FLOW_BATCH_CONTENT_TYPE)),
    ] {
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
        assert_eq!(reason(&outcome), "invalid_flow_protobuf");
        assert!(sinks.iter().all(|s| s.row_count() == 0));
        assert!(out.is_empty());
    }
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
