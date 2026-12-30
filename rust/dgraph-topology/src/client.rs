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

//! Typed JSON mutations and reads. Callers do not concatenate DQL for writes.

use dgraph_client::{DgraphClient, Mutation};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::canonical_read::next_uid;
use crate::downstream::{DownstreamFact, looks_like_cidr, reachable_on_canonical};
use crate::errors::TopologyError;
use crate::types::{
    CanonicalEdge, CanonicalGraph, ChangeWrite, DeviceWrite, EdgeWrite, HopWrite, InterfaceWrite,
    PrefixWrite, TopologyView,
};

/// Edges one prune transaction ages. Its response carries only their UIDs, so
/// this many rows stay far below the gRPC receive limit.
const AGE_PAGE_SIZE: usize = 4096;

/// Hosted+contained link pairs written in one Dgraph transaction.
const HOSTED_CONTAINMENT_CHUNK_SIZE: usize = 50;

/// Topology operations against one Dgraph client.
#[derive(Clone)]
pub struct TopologyClient {
    client: DgraphClient,
}

impl TopologyClient {
    /// Wrap an already-connected client.
    #[must_use]
    pub fn new(client: DgraphClient) -> Self {
        Self { client }
    }

    /// Connect using a `dgraph://` URL.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError::Connect`] when the cluster is unreachable.
    pub async fn connect(target: &str) -> Result<Self, TopologyError> {
        let client = DgraphClient::connect(target)
            .await
            .map_err(|err| TopologyError::Connect(target.to_string(), err.to_string()))?;
        Ok(Self { client })
    }

    /// The underlying Dgraph client.
    #[must_use]
    pub fn dgraph(&self) -> &DgraphClient {
        &self.client
    }

    /// Upsert a Device on `device.id`.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the mutation is refused.
    pub async fn upsert_device(&self, device: &DeviceWrite) -> Result<(), TopologyError> {
        let id = dql_string(device.id());
        let query = format!("{{ q(func: eq(device.id, {id})) {{ v as uid }} }}");
        let node = device_node(device, "uid(v)");
        let _: Value = self
            .upsert(&query, "@if(ge(len(v), 0))", &node, None)
            .await?;
        Ok(())
    }

    /// Upsert an Interface on `iface.key` and attach it to its Device.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_device`], plus [`TopologyError::ConditionSkipped`]
    /// when the owning device is missing.
    pub async fn upsert_interface(&self, iface: &InterfaceWrite) -> Result<(), TopologyError> {
        let device_id = dql_string(iface.device_id());
        let key = dql_string(iface.key());
        let query = format!(
            "{{
  device(func: eq(device.id, {device_id})) {{ d as uid }}
  iface(func: eq(iface.key, {key})) {{ i as uid }}
}}"
        );
        let set = json!([
            interface_node(iface, "uid(i)"),
            {
                "uid": "uid(d)",
                "device.interfaces": [{"uid": "uid(i)"}]
            }
        ]);
        let blocks: NamedUidBlocks = self
            .upsert(&query, "@if(eq(len(d), 1))", &set, None)
            .await?;
        require_block(&blocks.device, "device", iface.device_id())?;
        Ok(())
    }

    /// Upsert Devices and the Interfaces they own in one Dgraph request: one
    /// conditional mutation per device writes the device, every interface in
    /// `interfaces` whose `device_id` names it, and the `device.interfaces`
    /// edges between them, without a round trip per interface. Idempotent.
    ///
    /// An id-only device (no optional attributes and no interfaces in this
    /// batch) uses `@if(eq(len(dv), 0))` so it is created if missing and incurs
    /// no write when the Device vertex already exists. Devices with attributes
    /// or interfaces use `@if(le(len(dv), 1))` to create or update the node.
    ///
    /// A device id held by more than one Device vertex is ambiguous: its
    /// mutation is skipped and its id is returned, so one bad identity cannot
    /// fail the rest of the batch.
    ///
    /// # Errors
    ///
    /// [`TopologyError::InvalidValue`] when a device id repeats, an interface
    /// names a device outside `devices`; otherwise as [`Self::upsert_device`].
    pub async fn upsert_device_graphs(
        &self,
        devices: &[DeviceWrite],
        interfaces: &[InterfaceWrite],
    ) -> Result<Vec<String>, TopologyError> {
        if devices.is_empty() {
            return Ok(Vec::new());
        }
        let mut owned: Vec<Vec<&InterfaceWrite>> = vec![Vec::new(); devices.len()];
        let mut index_of = std::collections::HashMap::with_capacity(devices.len());
        for (index, device) in devices.iter().enumerate() {
            if index_of.insert(device.id(), index).is_some() {
                return Err(TopologyError::InvalidValue(format!(
                    "device {} repeats in one device-graph batch",
                    device.id()
                )));
            }
        }
        for iface in interfaces {
            let Some(&index) = index_of.get(iface.device_id()) else {
                return Err(TopologyError::InvalidValue(format!(
                    "interface {} names device {} outside the batch",
                    iface.key(),
                    iface.device_id()
                )));
            };
            owned[index].push(iface);
        }

        let mut query = String::from("{\n");
        let mut mutations = Vec::with_capacity(devices.len());
        for (index, (device, ifaces)) in devices.iter().zip(&owned).enumerate() {
            let id = dql_string(device.id());
            query.push_str(&format!(
                "  dev{index}(func: eq(device.id, {id})) {{ dv{index} as uid }}\n"
            ));
            let mut device_node = device_node(device, &format!("uid(dv{index})"));
            let mut set = Vec::with_capacity(ifaces.len() + 1);
            let mut edges = Vec::with_capacity(ifaces.len());
            for (slot, iface) in ifaces.iter().enumerate() {
                let key = dql_string(iface.key());
                let var = format!("i{index}_{slot}");
                query.push_str(&format!(
                    "  var(func: eq(iface.key, {key})) {{ {var} as uid }}\n"
                ));
                let uid = format!("uid({var})");
                set.push(interface_node(iface, &uid));
                edges.push(json!({ "uid": uid }));
            }
            if !edges.is_empty() {
                device_node["device.interfaces"] = Value::Array(edges);
            }
            let id_only =
                ifaces.is_empty() && device_node.as_object().is_some_and(|map| map.len() == 3);
            set.insert(0, device_node);
            let condition = if id_only {
                format!("@if(eq(len(dv{index}), 0))")
            } else {
                format!("@if(le(len(dv{index}), 1))")
            };
            mutations.push(mutation(&condition, &Value::Array(set), None)?);
        }
        query.push('}');
        let blocks: std::collections::HashMap<String, Vec<UidRow>> =
            self.upsert_mutations(&query, mutations).await?;
        Ok(devices
            .iter()
            .enumerate()
            .filter(|(index, _)| blocks.get(&format!("dev{index}")).map_or(0, Vec::len) > 1)
            .map(|(_, device)| device.id().to_owned())
            .collect())
    }

    /// Upsert a Prefix on `prefix.cidr`.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_device`].
    pub async fn upsert_prefix(&self, prefix: &PrefixWrite) -> Result<(), TopologyError> {
        let cidr = dql_string(prefix.cidr());
        let query = format!("{{ q(func: eq(prefix.cidr, {cidr})) {{ v as uid }} }}");
        let node = json!({
            "uid": "uid(v)",
            "dgraph.type": "Prefix",
            "prefix.cidr": prefix.cidr(),
            "prefix.family": prefix.family(),
        });
        let _: Value = self
            .upsert(&query, "@if(ge(len(v), 0))", &node, None)
            .await?;
        Ok(())
    }

    /// Attach an Interface to a Prefix via `iface.prefixes`.
    ///
    /// # Errors
    ///
    /// [`TopologyError::ConditionSkipped`] if either node is missing.
    pub async fn attach_prefix(&self, iface_key: &str, cidr: &str) -> Result<(), TopologyError> {
        let iface_key_q = dql_string(iface_key);
        let cidr_q = dql_string(cidr);
        let query = format!(
            "{{
  iface(func: eq(iface.key, {iface_key_q})) {{ i as uid }}
  prefix(func: eq(prefix.cidr, {cidr_q})) {{ p as uid }}
}}"
        );
        let set = json!({
            "uid": "uid(i)",
            "iface.prefixes": [{"uid": "uid(p)"}]
        });
        let blocks: NamedUidBlocks = self
            .upsert(&query, "@if(eq(len(i), 1) AND eq(len(p), 1))", &set, None)
            .await?;
        require_block(&blocks.iface, "iface", iface_key)?;
        require_block(&blocks.prefix, "prefix", cidr)?;
        Ok(())
    }

    /// Upsert a Change and `change.affects` edges. No config body is written.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_device`].
    pub async fn upsert_change(&self, change: &ChangeWrite) -> Result<(), TopologyError> {
        let id = dql_string(change.id());
        let mut blocks = vec![format!("q(func: eq(change.id, {id})) {{ v as uid }}")];
        let mut affects = Vec::new();
        let mut targets = Vec::new();
        for cidr in change.affects_prefix_cidrs() {
            targets.push(("prefix.cidr", "Prefix", cidr.as_str()));
        }
        for device_id in change.affects_device_ids() {
            targets.push(("device.id", "Device", device_id.as_str()));
        }
        for (index, (predicate, node_type, value)) in targets.into_iter().enumerate() {
            let value_q = dql_string(value);
            let var = format!("t{index}");
            blocks.push(format!(
                "affect{index}(func: eq({predicate}, {value_q})) {{ {var} as uid }}"
            ));
            affects.push(json!({
                "uid": format!("uid({var})"),
                "dgraph.type": node_type,
                predicate: value,
            }));
        }
        let query = format!("{{\n  {}\n}}", blocks.join("\n  "));
        let mut node = json!({
            "uid": "uid(v)",
            "dgraph.type": "Change",
            "change.id": change.id(),
            "change.kind": change.kind(),
            "change.status": change.status(),
            "change.source": change.source(),
            "change.affects": affects,
        });
        if let Some(start) = change.window_start() {
            node["change.window_start"] = json!(start);
        }
        if let Some(end) = change.window_end() {
            node["change.window_end"] = json!(end);
        }
        let _: Value = self
            .upsert(&query, "@if(ge(len(v), 0))", &node, None)
            .await?;
        Ok(())
    }

    /// Upsert a HopNode on `hop.ip`.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_device`].
    pub async fn upsert_hop(&self, hop: &HopWrite) -> Result<(), TopologyError> {
        let ip = dql_string(hop.ip());
        let query = format!("{{ q(func: eq(hop.ip, {ip})) {{ v as uid }} }}");
        let node = json!({
            "uid": "uid(v)",
            "dgraph.type": "HopNode",
            "hop.ip": hop.ip(),
        });
        let _: Value = self
            .upsert(&query, "@if(ge(len(v), 0))", &node, None)
            .await?;
        Ok(())
    }

    /// Upsert a reified TopologyEdge. Missing endpoints skip `@if` and fail.
    ///
    /// # Errors
    ///
    /// [`TopologyError::InvalidValue`] when `topo.last_seen` is not a
    /// non-empty RFC3339 timestamp; [`TopologyError::ConditionSkipped`] when
    /// source or target is missing.
    pub async fn upsert_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        edge.validate_last_seen()?;
        let query = format!("{{\n{}}}", edge_query_blocks(edge, "")?);
        let node = edge_node(edge, "");
        let blocks: NamedUidBlocks = self
            .upsert(&query, &edge_condition(""), &node, None)
            .await?;
        require_block(&blocks.src, "src", edge.source())?;
        require_block(&blocks.dst, "dst", edge.target())?;
        Ok(())
    }

    /// Replace this projection owner's HOSTED_ON edge for a guest atomically.
    /// Older observations cannot replace a newer parent; unrelated ingestors
    /// and edge kinds are outside the deletion scope.
    pub async fn replace_hosted_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        edge.validate_hosted_replacement()?;
        let source = dql_string(edge.source());
        let target = dql_string(edge.target());
        let owner_name = edge.ingestor();
        let owner = dql_string(owner_name);
        let projection_key = format!("HOSTED_ON|{}|projection={owner_name}", edge.source());
        let key = dql_string(&projection_key);
        let observed_at = dql_string(edge.last_seen());
        let query = format!(
            "{{\n  source(func: eq(device.id, {source})) {{ s as uid ~topo.src @filter(eq(topo.kind, \"HOSTED_ON\") AND eq(topo.ingestor, {owner})) {{ owned as uid }} }}\n  target(func: eq(device.id, {target})) {{ d as uid }}\n  current(func: eq(topo.link_key, {key})) {{ c as uid }}\n  same(func: uid(c)) @filter(eq(topo.last_seen, {observed_at}) AND uid_in(topo.dst, uid(d))) {{ identical as uid }}\n  superseded(func: uid(owned)) @filter(NOT uid(c)) {{ e as uid }}\n  newer(func: uid(owned)) @filter(gt(topo.last_seen, {observed_at})) {{ n as uid }}\n}}"
        );
        let set = json!({
            "uid": "uid(c)",
            "dgraph.type": "TopologyEdge",
            "topo.link_key": projection_key,
            "topo.src": [{"uid": "uid(s)"}],
            "topo.dst": [{"uid": "uid(d)"}],
            "topo.kind": "HOSTED_ON",
            "topo.protocol": edge.protocol(),
            "topo.evidence_class": edge.evidence_class(),
            "topo.ingestor": edge.ingestor(),
            "topo.confidence_tier": edge.confidence_tier(),
            "topo.telemetry_eligible": false,
            "topo.stale": false,
            "topo.last_seen": edge.last_seen(),
        });
        let delete = json!([
            {"uid": "uid(e)"},
            {"uid": "uid(c)", "topo.dst": null}
        ]);
        let condition =
            "@if(eq(len(s), 1) AND eq(len(d), 1) AND eq(len(n), 0) AND eq(len(identical), 0))";
        let response: Value = self.upsert(&query, condition, &set, Some(&delete)).await?;
        if response
            .get("source")
            .and_then(Value::as_array)
            .map_or(0, Vec::len)
            != 1
            || response
                .get("target")
                .and_then(Value::as_array)
                .map_or(0, Vec::len)
                != 1
        {
            return Err(TopologyError::ConditionSkipped(
                "hosted replacement".to_owned(),
                "source or target identity is missing or ambiguous".to_owned(),
            ));
        }
        Ok(())
    }

    /// Retire only the saved projection that was actually inspected. A concurrent
    /// refresh or reparent changes the timestamp/destination and wins this race.
    pub async fn retire_hosted_edge(
        &self,
        source: &str,
        target: &str,
        observed_at: &str,
    ) -> Result<(), TopologyError> {
        self.retire_hosted_edge_for_ingestor(
            source,
            target,
            observed_at,
            "hypervisor_enrichment_v1",
        )
        .await
    }

    /// Retire only the saved `HOSTED_ON` projection owned by `ingestor` that
    /// matches the inspected `(source, target, observed_at)`.
    pub async fn retire_hosted_edge_for_ingestor(
        &self,
        source: &str,
        target: &str,
        observed_at: &str,
        ingestor: &str,
    ) -> Result<(), TopologyError> {
        crate::types::validate_hosted_ingestor(ingestor)?;
        let source = dql_string(source);
        let target = dql_string(target);
        let observed_at = dql_string(observed_at);
        let owner = dql_string(ingestor);
        let query = format!(
            "{{ target(func: eq(device.id, {target})) {{ d as uid }} source(func: eq(device.id, {source})) {{ ~topo.src @filter(eq(topo.kind, \"HOSTED_ON\") AND eq(topo.ingestor, {owner}) AND eq(topo.last_seen, {observed_at}) AND uid_in(topo.dst, uid(d))) {{ e as uid }} }} }}"
        );
        let _: Value = self
            .upsert(&query, "", &json!({}), Some(&json!({"uid": "uid(e)"})))
            .await?;
        Ok(())
    }

    /// Replace this projection owner's CONTAINS edge for a guest atomically.
    /// The guest (target) owns the projection: a reparented guest drops its
    /// previous host's edge. Older observations cannot replace a newer parent;
    /// unrelated ingestors and edge kinds are outside the deletion scope.
    pub async fn replace_contained_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        edge.validate_contained_replacement()?;
        let source = dql_string(edge.source());
        let target = dql_string(edge.target());
        let owner_name = edge.ingestor();
        let owner = dql_string(owner_name);
        let projection_key = format!("CONTAINS|{}|projection={owner_name}", edge.target());
        let key = dql_string(&projection_key);
        let observed_at = dql_string(edge.last_seen());
        let query = format!(
            "{{\n  source(func: eq(device.id, {source})) {{ s as uid }} target(func: eq(device.id, {target})) {{ d as uid ~topo.dst @filter(eq(topo.kind, \"CONTAINS\") AND eq(topo.ingestor, {owner})) {{ owned as uid }} }}\n  current(func: eq(topo.link_key, {key})) {{ c as uid }}\n  same(func: uid(c)) @filter(eq(topo.last_seen, {observed_at}) AND uid_in(topo.src, uid(s))) {{ identical as uid }}\n  superseded(func: uid(owned)) @filter(NOT uid(c)) {{ e as uid }}\n  newer(func: uid(owned)) @filter(gt(topo.last_seen, {observed_at})) {{ n as uid }}\n}}"
        );
        let set = json!({
            "uid": "uid(c)",
            "dgraph.type": "TopologyEdge",
            "topo.link_key": projection_key,
            "topo.src": [{"uid": "uid(s)"}],
            "topo.dst": [{"uid": "uid(d)"}],
            "topo.kind": "CONTAINS",
            "topo.protocol": edge.protocol(),
            "topo.evidence_class": edge.evidence_class(),
            "topo.ingestor": edge.ingestor(),
            "topo.confidence_tier": edge.confidence_tier(),
            "topo.telemetry_eligible": false,
            "topo.stale": false,
            "topo.last_seen": edge.last_seen(),
        });
        let delete = json!([
            {"uid": "uid(e)"},
            {"uid": "uid(c)", "topo.src": null}
        ]);
        let condition =
            "@if(eq(len(s), 1) AND eq(len(d), 1) AND eq(len(n), 0) AND eq(len(identical), 0))";
        let response: Value = self.upsert(&query, condition, &set, Some(&delete)).await?;
        if response
            .get("source")
            .and_then(Value::as_array)
            .map_or(0, Vec::len)
            != 1
            || response
                .get("target")
                .and_then(Value::as_array)
                .map_or(0, Vec::len)
                != 1
        {
            return Err(TopologyError::ConditionSkipped(
                "contained replacement".to_owned(),
                "source or target identity is missing or ambiguous".to_owned(),
            ));
        }
        Ok(())
    }

    /// Retire only the saved containment projection that was actually
    /// inspected. A concurrent refresh or reparent changes the
    /// timestamp/source and wins this race.
    pub async fn retire_contained_edge(
        &self,
        source: &str,
        target: &str,
        observed_at: &str,
    ) -> Result<(), TopologyError> {
        self.retire_contained_edge_for_ingestor(
            source,
            target,
            observed_at,
            "hypervisor_enrichment_v1",
        )
        .await
    }

    /// Retire only the saved `CONTAINS` projection owned by `ingestor` that
    /// matches the inspected `(source, target, observed_at)`.
    pub async fn retire_contained_edge_for_ingestor(
        &self,
        source: &str,
        target: &str,
        observed_at: &str,
        ingestor: &str,
    ) -> Result<(), TopologyError> {
        crate::types::validate_hosted_ingestor(ingestor)?;
        let source = dql_string(source);
        let target = dql_string(target);
        let observed_at = dql_string(observed_at);
        let owner = dql_string(ingestor);
        let query = format!(
            "{{ target(func: eq(device.id, {target})) {{ d as uid }} source(func: eq(device.id, {source})) {{ ~topo.src @filter(eq(topo.kind, \"CONTAINS\") AND eq(topo.ingestor, {owner}) AND eq(topo.last_seen, {observed_at}) AND uid_in(topo.dst, uid(d))) {{ e as uid }} }} }}"
        );
        let _: Value = self
            .upsert(&query, "", &json!({}), Some(&json!({"uid": "uid(e)"})))
            .await?;
        Ok(())
    }

    /// Replace a batch of hosted projection `HOSTED_ON` edges and their
    /// `CONTAINS` twins in chunked atomic Dgraph transactions.
    ///
    /// Each input [`EdgeWrite`] describes the `HOSTED_ON` direction (`source`
    /// is the guest, `target` is the host). Repeating `(guest, ingestor)` pairs
    /// are collapsed to the newest `topo.last_seen` (last entry wins on equal
    /// timestamps) so no transaction mutates the same projection twice while
    /// keeping different ingestor projections independent.
    ///
    /// Unlike single-edge replacement, delete mutations are guarded by
    /// `gt(len(...), 0)` so routine same-host timestamp refreshes neither
    /// tombstone `topo.dst`/`topo.src` nor trigger blank-node UID allocations
    /// for empty superseded-edge variables.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError::ConditionSkipped`] if any edge fails hosted
    /// replacement validation (nothing is written) or if any guest or host
    /// endpoint is missing or ambiguous, [`TopologyError::InvalidValue`] if a
    /// `topo.last_seen` timestamp cannot be parsed as RFC 3339, or another
    /// [`TopologyError`] if a transaction fails.
    pub async fn replace_hosted_containment_edges(
        &self,
        edges: &[EdgeWrite],
    ) -> Result<(), TopologyError> {
        if edges.is_empty() {
            return Ok(());
        }
        for edge in edges {
            edge.validate_hosted_replacement()?;
        }
        let deduped = dedupe_hosted_edges(edges)?;
        for chunk in deduped.chunks(HOSTED_CONTAINMENT_CHUNK_SIZE) {
            let (query, mutations, host_count) = hosted_containment_chunk_request(chunk)?;
            let blocks: std::collections::HashMap<String, Vec<UidRow>> =
                self.upsert_mutations(&query, mutations).await?;
            let invalid_guest = (0..chunk.len())
                .any(|index| blocks.get(&format!("src{index}")).map_or(0, Vec::len) != 1);
            let invalid_host = (0..host_count)
                .any(|index| blocks.get(&format!("host{index}")).map_or(0, Vec::len) != 1);
            if invalid_guest || invalid_host {
                return Err(TopologyError::ConditionSkipped(
                    "hosted containment replacement".to_owned(),
                    "source or target identity is missing or ambiguous".to_owned(),
                ));
            }
        }
        Ok(())
    }

    /// Canonical topology upsert.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`].
    pub async fn upsert_canonical_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        self.upsert_edge(edge).await
    }

    /// Upsert a batch of canonical edges in one Dgraph transaction: one query
    /// and one conditional mutation per edge, instead of one round trip per
    /// edge. Idempotent; each edge is written exactly as [`Self::upsert_edge`]
    /// would write it.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`]: [`TopologyError::ConditionSkipped`] names the
    /// first edge whose source or target is missing.
    pub async fn upsert_canonical_edges(&self, edges: &[EdgeWrite]) -> Result<(), TopologyError> {
        for (edge, endpoints) in edges.iter().zip(self.upsert_edge_batch(edges).await?) {
            require_rows(endpoints.src, "src", edge.source())?;
            require_rows(endpoints.dst, "dst", edge.target())?;
        }
        Ok(())
    }

    /// Upsert a batch of edges in one Dgraph transaction, as
    /// [`Self::upsert_canonical_edges`] does, and return the link keys of the
    /// edges that were not written because an endpoint is missing or matches
    /// more than one vertex. The other edges are written; a skipped edge is
    /// reported rather than failing the batch, as one edge per call would.
    ///
    /// A link key that repeats keeps its last occurrence, which is what
    /// writing the edges one at a time would leave. Both mutations would
    /// otherwise resolve the same absent edge and create it twice.
    ///
    /// # Errors
    ///
    /// [`TopologyError::InvalidValue`] when any edge's `topo.last_seen` is not
    /// a non-empty RFC3339 timestamp (nothing is written); otherwise
    /// [`TopologyError`] if the transaction fails.
    pub async fn upsert_edges(&self, edges: &[EdgeWrite]) -> Result<Vec<String>, TopologyError> {
        let keys: Vec<String> = edges.iter().map(EdgeWrite::link_key).collect();
        let last: std::collections::HashMap<&str, usize> = keys
            .iter()
            .enumerate()
            .map(|(index, key)| (key.as_str(), index))
            .collect();
        let (unique, unique_keys): (Vec<EdgeWrite>, Vec<&String>) = edges
            .iter()
            .zip(&keys)
            .enumerate()
            .filter(|(index, (_, key))| last[key.as_str()] == *index)
            .map(|(_, (edge, key))| (edge.clone(), key))
            .unzip();
        Ok(unique_keys
            .into_iter()
            .zip(self.upsert_edge_batch(&unique).await?)
            .filter(|(_, endpoints)| endpoints.src != 1 || endpoints.dst != 1)
            .map(|(key, _)| key.clone())
            .collect())
    }

    /// One request carrying one conditional mutation per edge. Returns, per
    /// edge and in order, how many vertices matched each endpoint; the
    /// mutation applied only where both counts are exactly one.
    async fn upsert_edge_batch(
        &self,
        edges: &[EdgeWrite],
    ) -> Result<Vec<EndpointMatches>, TopologyError> {
        if edges.is_empty() {
            return Ok(Vec::new());
        }
        for edge in edges {
            edge.validate_last_seen()?;
        }
        let mut query = String::from("{\n");
        let mut mutations = Vec::with_capacity(edges.len());
        for (index, edge) in edges.iter().enumerate() {
            let suffix = index.to_string();
            query.push_str(&edge_query_blocks(edge, &suffix)?);
            mutations.push(mutation(
                &edge_condition(&suffix),
                &edge_node(edge, &suffix),
                None,
            )?);
        }
        query.push('}');
        let blocks: std::collections::HashMap<String, Vec<UidRow>> =
            self.upsert_mutations(&query, mutations).await?;
        let rows = |name: String| blocks.get(&name).map_or(0, Vec::len);
        Ok((0..edges.len())
            .map(|index| EndpointMatches {
                src: rows(format!("src{index}")),
                dst: rows(format!("dst{index}")),
            })
            .collect())
    }

    /// Link keys of canonical edges currently stored that are not among
    /// `desired`: the deletions a canonical rebuild still owes.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`].
    pub async fn stale_canonical_keys(
        &self,
        desired: &[EdgeWrite],
    ) -> Result<Vec<String>, TopologyError> {
        let keep: std::collections::BTreeSet<String> =
            desired.iter().map(EdgeWrite::link_key).collect();
        let mut stale: Vec<String> = self
            .query_canonical_edges()
            .await?
            .iter()
            .map(|edge| edge.link_key().to_string())
            .filter(|key| !keep.contains(key))
            .collect();
        stale.sort();
        stale.dedup();
        Ok(stale)
    }

    /// Delete canonical edges by link key in one Dgraph transaction. Missing
    /// keys are skipped, so a repeat is harmless.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the transaction fails.
    pub async fn delete_canonical_edges(&self, link_keys: &[String]) -> Result<(), TopologyError> {
        if link_keys.is_empty() {
            return Ok(());
        }
        let mut query = String::from("{\n");
        let mut mutations = Vec::with_capacity(link_keys.len());
        for (index, key) in link_keys.iter().enumerate() {
            let key_q = dql_string(key);
            query.push_str(&format!(
                "  edge{index}(func: eq(topo.link_key, {key_q})) {{ e{index} as uid }}\n"
            ));
            mutations.push(mutation(
                &format!("@if(gt(len(e{index}), 0))"),
                &json!({}),
                Some(&json!({ "uid": format!("uid(e{index})") })),
            )?);
        }
        query.push('}');
        let _: Value = self.upsert_mutations(&query, mutations).await?;
        Ok(())
    }

    /// Refresh only telemetry on an existing canonical edge. This must not
    /// advance discovery freshness, revive a pruned edge, or replace evidence.
    ///
    /// # Errors
    /// Returns an error if the edge no longer exists or the mutation fails.
    pub async fn update_canonical_edge_telemetry(
        &self,
        edge: &EdgeWrite,
    ) -> Result<(), TopologyError> {
        let key = dql_string(&edge.link_key());
        let query = format!(
            "{{ edge(func: eq(topo.link_key, {key})) @filter(eq(topo.kind, \"CANONICAL_TOPOLOGY\")) {{ e as uid }} }}"
        );
        let node = json!({
            "uid": "uid(e)",
            "topo.flow_pps_ab": edge.flow_pps_ab(),
            "topo.flow_pps_ba": edge.flow_pps_ba(),
            "topo.flow_bps_ab": edge.flow_bps_ab(),
            "topo.flow_bps_ba": edge.flow_bps_ba(),
            "topo.capacity_bps": edge.capacity_bps(),
            "topo.telemetry_eligible": edge.telemetry_eligible(),
        });
        let blocks: NamedUidBlocks = self
            .upsert(&query, "@if(eq(len(e), 1))", &node, None)
            .await?;
        if blocks.edge.len() != 1 {
            return Err(TopologyError::ConditionSkipped(
                "edge".to_string(),
                edge.link_key(),
            ));
        }
        Ok(())
    }

    /// Mapper evidence edge (`CONNECTS_TO` and friends).
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`].
    pub async fn upsert_mapper_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        self.upsert_edge(edge).await
    }

    /// Config-declared edge. Does not overwrite a `direct-physical` backbone;
    /// arbitration stays in the projector. This only persists the evidence edge.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`].
    pub async fn upsert_config_edge(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        self.upsert_edge(edge).await
    }

    /// MTR path edge between Device or HopNode identities stored as device.id
    /// or hop.ip. Callers upsert hop vertices first when the IP is unknown.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`].
    pub async fn upsert_mtr_path(&self, edge: &EdgeWrite) -> Result<(), TopologyError> {
        self.upsert_edge(edge).await
    }

    /// Age edges of the given `kinds` whose `topo.last_seen` is older than
    /// `cutoff` (RFC3339). The caller owns both the cutoff and the kind set.
    ///
    /// `ATTACHED_TO`, `HOSTED_ON`, and `INFERRED_TO` stay on their existing
    /// `topo.link_key` with `topo.stale` set. Every other kind, including
    /// `CANONICAL_TOPOLOGY` and `MTR_PATH`, is deleted. A later upsert of the
    /// same key clears `topo.stale`. An explicit delete removes the row, so
    /// absence is not turned back into evidence.
    ///
    /// Edges are aged a bounded page at a time in UID order, one transaction
    /// per page, so the UID list a transaction returns is bounded however many
    /// edges have aged. A failure leaves the earlier pages aged; a repeat
    /// finishes the rest.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the query or mutation fails.
    pub async fn prune_stale(
        &self,
        cutoff: &str,
        kinds: &[String],
    ) -> Result<usize, TopologyError> {
        let (retain, remove): (Vec<&String>, Vec<&String>) = kinds
            .iter()
            .partition(|kind| matches!(kind.as_str(), "ATTACHED_TO" | "HOSTED_ON" | "INFERRED_TO"));
        let marked = self.age_edges(cutoff, &retain, false).await?;
        let deleted = self.age_edges(cutoff, &remove, true).await?;
        Ok(marked + deleted)
    }

    async fn age_edges(
        &self,
        cutoff: &str,
        kinds: &[&String],
        delete: bool,
    ) -> Result<usize, TopologyError> {
        if kinds.is_empty() {
            return Ok(0);
        }
        let cutoff_q = dql_string(cutoff);
        let mut kind_filters = Vec::with_capacity(kinds.len());
        for kind in kinds {
            let kind_q = dql_string(kind);
            kind_filters.push(format!("eq(topo.kind, {kind_q})"));
        }
        let kind_filter = kind_filters.join(" OR ");
        let mut target = json!({ "uid": "uid(aged)" });
        if !delete {
            target["topo.stale"] = json!(true);
        }
        let mut after = 0;
        let mut aged = 0;
        loop {
            let cursor = if after == 0 {
                String::new()
            } else {
                format!(", after: {after:#x}")
            };
            let query = format!(
                "{{
  stale(func: type(TopologyEdge), first: {AGE_PAGE_SIZE}{cursor}) @filter(({kind_filter}) AND lt(topo.last_seen, {cutoff_q})) {{
    aged as uid
  }}
}}"
            );
            let page: StaleQuery = if delete {
                self.upsert(&query, "@if(gt(len(aged), 0))", &json!({}), Some(&target))
                    .await?
            } else {
                self.upsert(&query, "@if(gt(len(aged), 0))", &target, None)
                    .await?
            };
            for row in &page.stale {
                after = next_uid(&row.uid, after)?;
            }
            aged += page.stale.len();
            if page.stale.len() < AGE_PAGE_SIZE {
                return Ok(aged);
            }
        }
    }

    /// Upsert the provided canonical edges, then delete canonical edges whose
    /// `topo.link_key` is not in that set.
    ///
    /// # Errors
    ///
    /// As [`Self::upsert_edge`].
    pub async fn rebuild_canonical(&self, edges: &[EdgeWrite]) -> Result<(), TopologyError> {
        let mut keep = std::collections::BTreeSet::new();
        for edge in edges {
            self.upsert_canonical_edge(edge).await?;
            keep.insert(edge.link_key());
        }
        let existing = self.query_canonical_edges().await?;
        let stale_keys: Vec<String> = existing
            .iter()
            .filter(|edge| !keep.contains(edge.link_key()))
            .map(|edge| edge.link_key().to_string())
            .collect();
        for key in stale_keys {
            self.delete_edge_by_link_key(&key).await?;
        }
        Ok(())
    }

    /// Read-only DQL. Callers must refuse mutations before invoking this.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the query fails or the response is not JSON.
    pub async fn query_dql(&self, query: &str) -> Result<Value, TopologyError> {
        self.query(query).await
    }

    /// Edges incident on a device, including non-canonical kinds.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the query fails or the response is the
    /// wrong shape.
    pub async fn query_neighbourhood(
        &self,
        device_id: &str,
    ) -> Result<Vec<crate::types::NeighbourhoodEdge>, TopologyError> {
        let id = dql_string(device_id);
        let query = format!(
            r#"{{
  var(func: eq(device.id, {id})) {{ v as uid }}
  edges(func: type(TopologyEdge)) @filter((uid_in(topo.src, uid(v)) OR uid_in(topo.dst, uid(v))) AND NOT eq(topo.stale, true)) {{
    topo.link_key
    topo.kind
    topo.protocol
    topo.evidence_class
    topo.confidence_tier
    topo.flow_pps_ab
    topo.flow_pps_ba
    topo.flow_bps_ab
    topo.flow_bps_ba
    topo.capacity_bps
    topo.telemetry_eligible
    topo.if_index_ab
    topo.if_index_ba
    topo.if_name_ab
    topo.if_name_ba
    topo.mutation_id
    topo.pair_support_rank
    topo.src {{ device.id hop.ip }}
    topo.dst {{ device.id hop.ip }}
  }}
}}"#
        );
        let parsed: CanonicalQuery = self.query(&query).await?;
        Ok(parsed
            .edges
            .into_iter()
            .filter_map(CanonicalEdgeRow::into_neighbourhood)
            .collect())
    }

    /// Canonical directional edges in the God View shape.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the query fails or the response is the
    /// wrong shape.
    /// Expand selectors (device ids and CIDRs) then walk canonical topology.
    /// Returns reachable or disjoint — never a postpone/sequence verdict.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`].
    pub async fn downstream_of(
        &self,
        from_ids: &[String],
        to_ids: &[String],
    ) -> Result<DownstreamFact, TopologyError> {
        let from = self.expand_to_devices(from_ids).await?;
        let to = self.expand_to_devices(to_ids).await?;
        let edges = self.query_canonical_edges().await?;
        Ok(reachable_on_canonical(&edges, &from, &to))
    }

    async fn expand_to_devices(
        &self,
        ids: &[String],
    ) -> Result<std::collections::HashSet<String>, TopologyError> {
        let mut devices = std::collections::HashSet::new();
        for id in ids {
            if looks_like_cidr(id) {
                devices.extend(self.devices_for_prefix(id).await?);
            } else if !id.is_empty() {
                devices.insert(id.clone());
            }
        }
        Ok(devices)
    }

    async fn devices_for_prefix(&self, cidr: &str) -> Result<Vec<String>, TopologyError> {
        let cidr_q = dql_string(cidr);
        let query = format!(
            "{{
  q(func: eq(prefix.cidr, {cidr_q})) {{
    ~iface.prefixes {{
      ~device.interfaces {{
        device.id
      }}
    }}
  }}
}}"
        );
        let parsed: PrefixExpandQuery = self.query(&query).await?;
        Ok(parsed.device_ids())
    }

    /// Read every canonical relation with bounded pages in one read-only snapshot.
    ///
    /// # Errors
    ///
    /// Returns an error for any failed page or invalid snapshot/cursor response.
    pub async fn query_canonical_edges(&self) -> Result<Vec<CanonicalEdge>, TopologyError> {
        crate::canonical_read::edges(&self.client).await
    }

    /// Read all Device vertices (including isolated ones) and canonical relations
    /// from the same read-only snapshot. A failed page returns no partial graph.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`].
    pub async fn query_canonical_graph(&self) -> Result<CanonicalGraph, TopologyError> {
        crate::canonical_read::graph(&self.client).await
    }

    /// Read devices and admitted topology-view edges from one read-only snapshot.
    ///
    /// The view is the current canonical backbone plus `ATTACHED_TO`,
    /// `INFERRED_TO`, and `HOSTED_ON` edges, including last-known stale rows.
    /// Every current device egress adds its port claim, not an edge.
    /// Observations and other kinds stay out. Traversal consumers keep
    /// [`Self::query_canonical_graph`], which remains current backbone only.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`].
    pub async fn query_topology_view(
        &self,
        stale_cutoff: &str,
    ) -> Result<TopologyView, TopologyError> {
        crate::canonical_read::view(&self.client, stale_cutoff).await
    }

    /// Read the canonical rebuild's inputs (current canonical edges and current
    /// mapper evidence) with bounded pages in one read-only snapshot. Rows are
    /// the stored predicates, undecoded and in UID order; none is dropped.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`]. A failed page returns no rows.
    pub async fn query_rebuild_inputs(&self) -> Result<Vec<Value>, TopologyError> {
        crate::canonical_read::rebuild_inputs(&self.client).await
    }

    /// Read the Interface vertices carrying `keys`, each with the ids of the
    /// devices that own it, in bounded chunks from one read-only snapshot.
    ///
    /// # Errors
    ///
    /// As [`Self::query_canonical_edges`]. A failed chunk returns no rows.
    pub async fn query_interfaces_by_key(
        &self,
        keys: &[String],
    ) -> Result<Vec<Value>, TopologyError> {
        crate::canonical_read::interfaces(&self.client, keys).await
    }

    async fn delete_edge_by_link_key(&self, key: &str) -> Result<(), TopologyError> {
        let key_q = dql_string(key);
        let query = format!("{{ edge(func: eq(topo.link_key, {key_q})) {{ e as uid }} }}");
        let delete = json!({ "uid": "uid(e)" });
        let _: Value = self
            .upsert(&query, "@if(eq(len(e), 1))", &json!({}), Some(&delete))
            .await?;
        Ok(())
    }

    async fn upsert<T>(
        &self,
        query: &str,
        condition: &str,
        set: &Value,
        delete: Option<&Value>,
    ) -> Result<T, TopologyError>
    where
        T: for<'de> Deserialize<'de>,
    {
        self.upsert_mutations(query, vec![mutation(condition, set, delete)?])
            .await
    }

    async fn upsert_mutations<T>(
        &self,
        query: &str,
        mutations: Vec<Mutation>,
    ) -> Result<T, TopologyError>
    where
        T: for<'de> Deserialize<'de>,
    {
        let mut txn = self.client.new_txn();
        let response = txn
            .upsert(query, mutations, true)
            .await
            .map_err(|err| TopologyError::from_dgraph(&err))?;
        serde_json::from_slice(response.json()).map_err(|err| TopologyError::Serde(err.to_string()))
    }

    async fn query<T>(&self, query: &str) -> Result<T, TopologyError>
    where
        T: for<'de> Deserialize<'de>,
    {
        let response = self
            .client
            .new_read_only_txn()
            .query(query)
            .await
            .map_err(|err| TopologyError::from_dgraph(&err))?;
        serde_json::from_slice(response.json()).map_err(|err| TopologyError::Serde(err.to_string()))
    }
}

#[derive(Debug, Deserialize, Default)]
struct UidRow {}

#[derive(Debug, Deserialize, Default)]
struct NamedUidBlocks {
    #[serde(default)]
    src: Vec<UidRow>,
    #[serde(default)]
    dst: Vec<UidRow>,
    #[serde(default)]
    device: Vec<UidRow>,
    #[serde(default)]
    iface: Vec<UidRow>,
    #[serde(default)]
    prefix: Vec<UidRow>,
    #[serde(default)]
    #[allow(dead_code)]
    q: Vec<UidRow>,
    #[serde(default)]
    #[allow(dead_code)]
    edge: Vec<UidRow>,
}

#[derive(Debug, Deserialize, Default)]
struct StaleQuery {
    #[serde(default)]
    stale: Vec<AgedRow>,
}

#[derive(Debug, Deserialize)]
struct AgedRow {
    uid: String,
}

#[derive(Debug, Deserialize, Default)]
struct EndpointId {
    #[serde(default, rename = "device.id")]
    device_id: String,
    #[serde(default, rename = "hop.ip")]
    hop_ip: String,
}

impl EndpointId {
    /// An MTR path may terminate on a HopNode, which carries `hop.ip` and no
    /// `device.id`. An endpoint with neither is not an identity at all.
    fn id(&self) -> Option<&str> {
        [self.device_id.as_str(), self.hop_ip.as_str()]
            .into_iter()
            .find(|value| !value.is_empty())
    }
}

#[derive(Debug, Deserialize, Default)]
pub(crate) struct CanonicalEdgeRow {
    #[serde(default, rename = "topo.last_seen")]
    last_seen: Option<String>,
    #[serde(default, rename = "topo.stale")]
    stale: bool,
    #[serde(default, rename = "topo.link_key")]
    link_key: String,
    #[serde(default, rename = "topo.kind")]
    kind: String,
    #[serde(default, rename = "topo.protocol")]
    protocol: String,
    #[serde(default, rename = "topo.evidence_class")]
    evidence_class: String,
    #[serde(default, rename = "topo.confidence_tier")]
    confidence_tier: String,
    #[serde(default, rename = "topo.flow_pps_ab")]
    flow_pps_ab: i64,
    #[serde(default, rename = "topo.flow_pps_ba")]
    flow_pps_ba: i64,
    #[serde(default, rename = "topo.flow_bps_ab")]
    flow_bps_ab: i64,
    #[serde(default, rename = "topo.flow_bps_ba")]
    flow_bps_ba: i64,
    #[serde(default, rename = "topo.capacity_bps")]
    capacity_bps: i64,
    #[serde(default, rename = "topo.telemetry_eligible")]
    telemetry_eligible: bool,
    #[serde(default, rename = "topo.if_index_ab")]
    if_index_ab: i32,
    #[serde(default, rename = "topo.if_index_ba")]
    if_index_ba: i32,
    #[serde(default, rename = "topo.if_name_ab")]
    if_name_ab: String,
    #[serde(default, rename = "topo.if_name_ba")]
    if_name_ba: String,
    #[serde(default, rename = "topo.mutation_id")]
    mutation_id: String,
    #[serde(default, rename = "topo.pair_support_rank")]
    pair_support_rank: i64,
    #[serde(default, rename = "topo.src")]
    src: Vec<EndpointId>,
    #[serde(default, rename = "topo.dst")]
    dst: Vec<EndpointId>,
}

impl CanonicalEdgeRow {
    pub(crate) fn into_edge(self) -> Option<CanonicalEdge> {
        let source = self.src.first().and_then(EndpointId::id)?.to_string();
        let target = self.dst.first().and_then(EndpointId::id)?.to_string();
        Some(
            CanonicalEdge::new(
                source,
                target,
                self.flow_pps_ab,
                self.flow_pps_ba,
                self.flow_bps_ab,
                self.flow_bps_ba,
                self.capacity_bps,
                self.telemetry_eligible,
                self.protocol,
                self.evidence_class,
                self.confidence_tier,
                self.if_index_ab,
                self.if_name_ab,
                self.if_index_ba,
                self.if_name_ba,
                self.link_key,
                self.mutation_id,
            )
            .with_pair_support_rank(self.pair_support_rank),
        )
    }

    pub(crate) fn into_view_edge(
        self,
        stale_cutoff: chrono::DateTime<chrono::FixedOffset>,
    ) -> Option<crate::types::NeighbourhoodEdge> {
        if !matches!(
            self.kind.as_str(),
            "CANONICAL_TOPOLOGY" | "ATTACHED_TO" | "INFERRED_TO" | "HOSTED_ON"
        ) {
            return None;
        }
        let canonical = self.kind == "CANONICAL_TOPOLOGY";
        if canonical && self.stale {
            return None;
        }
        let current = self
            .last_seen
            .as_deref()
            .and_then(|last_seen| chrono::DateTime::parse_from_rfc3339(last_seen).ok())
            .is_some_and(|last_seen| last_seen >= stale_cutoff);
        // Canonical rows ignore the cutoff. Attachment rows past the cutoff, or
        // already marked, stay in the view as last-known evidence.
        let stale = !canonical && (self.stale || !current);
        let kind = self.kind.clone();
        let seen = self.last_seen.clone();
        let edge = self.into_edge()?;
        let mut view = crate::types::NeighbourhoodEdge::new(kind, edge).with_stale(stale);
        if let Some(seen) = seen {
            view = view.with_last_seen(seen);
        }
        Some(view)
    }

    fn into_neighbourhood(self) -> Option<crate::types::NeighbourhoodEdge> {
        let kind = if self.kind.is_empty() {
            "CANONICAL_TOPOLOGY".to_string()
        } else {
            self.kind.clone()
        };
        Some(crate::types::NeighbourhoodEdge::new(
            kind,
            self.into_edge()?,
        ))
    }
}

#[derive(Debug, Deserialize, Default)]
struct PrefixExpandQuery {
    #[serde(default)]
    q: Vec<PrefixExpandPrefix>,
}

#[derive(Debug, Deserialize)]
struct PrefixExpandPrefix {
    #[serde(default, rename = "~iface.prefixes")]
    ifaces: Vec<PrefixExpandIface>,
}

#[derive(Debug, Deserialize)]
struct PrefixExpandIface {
    #[serde(default, rename = "~device.interfaces")]
    devices: Vec<PrefixExpandDevice>,
}

#[derive(Debug, Deserialize)]
struct PrefixExpandDevice {
    #[serde(default, rename = "device.id")]
    device_id: Option<String>,
}

impl PrefixExpandQuery {
    fn device_ids(&self) -> Vec<String> {
        self.q
            .iter()
            .flat_map(|prefix| prefix.ifaces.iter())
            .flat_map(|iface| iface.devices.iter())
            .filter_map(|device| device.device_id.clone())
            .collect()
    }
}

#[derive(Debug, Deserialize)]
struct CanonicalQuery {
    #[serde(default)]
    edges: Vec<CanonicalEdgeRow>,
}

/// Query blocks resolving one edge's endpoints and existing node. `suffix`
/// keeps variable and block names distinct when several edges share one
/// upsert request (empty for a single edge).
fn edge_query_blocks(edge: &EdgeWrite, suffix: &str) -> Result<String, TopologyError> {
    let source = dql_string(edge.source());
    let target = dql_string(edge.target());
    let key = dql_string(&edge.link_key());
    Ok(format!(
        "  var(func: eq(device.id, {source})) {{ sd{suffix} as uid }}
  var(func: eq(hop.ip, {source})) {{ sh{suffix} as uid }}
  var(func: eq(device.id, {target})) {{ dd{suffix} as uid }}
  var(func: eq(hop.ip, {target})) {{ dh{suffix} as uid }}
  src{suffix}(func: uid(sd{suffix}, sh{suffix})) {{ s{suffix} as uid }}
  dst{suffix}(func: uid(dd{suffix}, dh{suffix})) {{ d{suffix} as uid }}
  edge{suffix}(func: eq(topo.link_key, {key})) {{ e{suffix} as uid }}
"
    ))
}

fn edge_condition(suffix: &str) -> String {
    format!("@if(eq(len(s{suffix}), 1) AND eq(len(d{suffix}), 1))")
}

fn edge_node(edge: &EdgeWrite, suffix: &str) -> Value {
    let mut node = json!({
        "uid": format!("uid(e{suffix})"),
        "dgraph.type": "TopologyEdge",
        "topo.link_key": edge.link_key(),
        "topo.src": [{"uid": format!("uid(s{suffix})")}],
        "topo.dst": [{"uid": format!("uid(d{suffix})")}],
        "topo.kind": edge.kind().as_str(),
        "topo.protocol": edge.protocol(),
        "topo.evidence_class": edge.evidence_class(),
        "topo.ingestor": edge.ingestor(),
        "topo.confidence_tier": edge.confidence_tier(),
        "topo.flow_pps_ab": edge.flow_pps_ab(),
        "topo.flow_pps_ba": edge.flow_pps_ba(),
        "topo.flow_bps_ab": edge.flow_bps_ab(),
        "topo.flow_bps_ba": edge.flow_bps_ba(),
        "topo.capacity_bps": edge.capacity_bps(),
        "topo.telemetry_eligible": edge.telemetry_eligible(),
        "topo.if_index_ab": edge.if_index_ab(),
        "topo.if_index_ba": edge.if_index_ba(),
        "topo.if_name_ab": edge.if_name_ab(),
        "topo.if_name_ba": edge.if_name_ba(),
        "topo.pair_support_rank": edge.pair_support_rank(),
        "topo.stale": false,
        "topo.last_seen": edge.last_seen(),
    });
    if !edge.mutation_id().is_empty() {
        node["topo.mutation_id"] = json!(edge.mutation_id());
    }
    if let Some(agent_id) = edge.agent_id() {
        node["topo.agent_id"] = json!(agent_id);
    }
    if let Some(mtr) = edge.mtr_metrics() {
        node["topo.avg_rtt_us"] = json!(mtr.avg_rtt_us);
        node["topo.loss_pct"] = json!(mtr.loss_pct);
        node["topo.jitter_us"] = json!(mtr.jitter_us);
        node["topo.from_hop"] = json!(mtr.from_hop);
        node["topo.to_hop"] = json!(mtr.to_hop);
    }
    node
}

fn mutation(
    condition: &str,
    set: &Value,
    delete: Option<&Value>,
) -> Result<Mutation, TopologyError> {
    let payload = serde_json::to_vec(set).map_err(|err| TopologyError::Serde(err.to_string()))?;
    let mut mutation = Mutation::new().set_json(payload).cond(condition);
    if let Some(delete) = delete {
        mutation = mutation.delete_json(
            serde_json::to_vec(delete).map_err(|err| TopologyError::Serde(err.to_string()))?,
        );
    }
    Ok(mutation)
}

/// Vertices matched by each endpoint of one edge in a batched upsert.
struct EndpointMatches {
    src: usize,
    dst: usize,
}

fn require_rows(rows: usize, block: &str, key: &str) -> Result<(), TopologyError> {
    if rows == 0 {
        return Err(TopologyError::ConditionSkipped(
            block.to_string(),
            key.to_string(),
        ));
    }
    Ok(())
}

/// The Device node a write sets, addressed by `uid` (a `uid(var)` reference).
fn device_node(device: &DeviceWrite, uid: &str) -> Value {
    let mut node = json!({
        "uid": uid,
        "dgraph.type": "Device",
        "device.id": device.id(),
    });
    if let Some(hostname) = device.hostname() {
        node["device.hostname"] = json!(hostname);
    }
    if let Some(ip) = device.ip() {
        node["device.ip"] = json!(ip);
    }
    if let Some(revision) = device.config_revision_id() {
        node["device.config_revision_id"] = json!(revision);
    }
    if let Some(severity) = device.pkg_worst_severity() {
        node["device.pkg_worst_severity"] = json!(severity);
    }
    if let Some(count) = device.pkg_critical_count() {
        node["device.pkg_critical_count"] = json!(count);
    }
    if let Some(count) = device.pkg_kev_count() {
        node["device.pkg_kev_count"] = json!(count);
    }
    if let Some(flag) = device.pkg_has_unpatched_rce() {
        node["device.pkg_has_unpatched_rce"] = json!(flag);
    }
    if let Some(at) = device.pkg_risk_summary_at() {
        node["device.pkg_risk_summary_at"] = json!(at);
    }
    node
}

/// The Interface node a write sets, addressed by `uid` (a `uid(var)` reference).
fn interface_node(iface: &InterfaceWrite, uid: &str) -> Value {
    let mut node = json!({
        "uid": uid,
        "dgraph.type": "Interface",
        "iface.key": iface.key(),
    });
    if let Some(name) = iface.name() {
        node["iface.name"] = json!(name);
    }
    if let Some(if_index) = iface.if_index() {
        node["iface.if_index"] = json!(if_index);
    }
    node
}

fn require_block(rows: &[UidRow], block: &str, key: &str) -> Result<(), TopologyError> {
    require_rows(rows.len(), block, key)
}

fn dedupe_hosted_edges(edges: &[EdgeWrite]) -> Result<Vec<&EdgeWrite>, TopologyError> {
    let mut winners: std::collections::HashMap<
        (&str, &str),
        (usize, chrono::DateTime<chrono::FixedOffset>),
    > = std::collections::HashMap::with_capacity(edges.len());
    for (index, edge) in edges.iter().enumerate() {
        let observed = chrono::DateTime::parse_from_rfc3339(edge.last_seen()).map_err(|err| {
            TopologyError::InvalidValue(format!(
                "invalid topo.last_seen {}: {err}",
                edge.last_seen()
            ))
        })?;
        let key = (edge.source(), edge.ingestor());
        match winners.get(&key) {
            Some(&(_, best)) if observed < best => {}
            _ => {
                winners.insert(key, (index, observed));
            }
        }
    }
    let mut indices: Vec<usize> = winners.into_values().map(|(index, _)| index).collect();
    indices.sort_unstable();
    Ok(indices.into_iter().map(|index| &edges[index]).collect())
}

fn hosted_containment_chunk_request(
    chunk: &[&EdgeWrite],
) -> Result<(String, Vec<Mutation>, usize), TopologyError> {
    let mut host_indices: std::collections::HashMap<&str, usize> = std::collections::HashMap::new();
    let mut host_ids: Vec<&str> = Vec::new();
    let mut edge_host_idx: Vec<usize> = Vec::with_capacity(chunk.len());
    for edge in chunk {
        let host_idx = *host_indices.entry(edge.target()).or_insert_with(|| {
            let next = host_ids.len();
            host_ids.push(edge.target());
            next
        });
        edge_host_idx.push(host_idx);
    }

    let mut query = String::from("{\n");
    for (host_idx, host_id) in host_ids.iter().enumerate() {
        let target = dql_string(host_id);
        query.push_str(&format!(
            "  host{host_idx}(func: eq(device.id, {target})) {{ h{host_idx} as uid }}\n"
        ));
    }

    let mut mutations = Vec::with_capacity(chunk.len() * 6);
    for (index, (edge, &host_idx)) in chunk.iter().zip(&edge_host_idx).enumerate() {
        let guest = dql_string(edge.source());
        let observed_at = dql_string(edge.last_seen());
        let owner_name = edge.ingestor();
        let owner = dql_string(owner_name);
        let hosted_key = format!("HOSTED_ON|{}|projection={owner_name}", edge.source());
        let contained_key = format!("CONTAINS|{}|projection={owner_name}", edge.source());
        let hosted_key_q = dql_string(&hosted_key);
        let contained_key_q = dql_string(&contained_key);

        query.push_str(&format!(
            "  src{index}(func: eq(device.id, {guest})) {{ s{index} as uid }}\n\
             \x20 var(func: uid(s{index})) {{\n\
             \x20   ~topo.src @filter(eq(topo.kind, \"HOSTED_ON\") AND eq(topo.ingestor, {owner})) {{ ho{index} as uid }}\n\
             \x20   ~topo.dst @filter(eq(topo.kind, \"CONTAINS\") AND eq(topo.ingestor, {owner})) {{ co{index} as uid }}\n\
             \x20 }}\n\
             \x20 var(func: eq(topo.link_key, {hosted_key_q})) {{ hc{index} as uid }}\n\
             \x20 var(func: eq(topo.link_key, {contained_key_q})) {{ cc{index} as uid }}\n\
             \x20 var(func: uid(hc{index})) @filter(eq(topo.last_seen, {observed_at}) AND uid_in(topo.dst, uid(h{host_idx}))) {{ hi{index} as uid }}\n\
             \x20 var(func: uid(cc{index})) @filter(eq(topo.last_seen, {observed_at}) AND uid_in(topo.src, uid(h{host_idx}))) {{ ci{index} as uid }}\n\
             \x20 var(func: uid(hc{index})) @filter(NOT uid_in(topo.dst, uid(h{host_idx}))) {{ hr{index} as uid }}\n\
             \x20 var(func: uid(cc{index})) @filter(NOT uid_in(topo.src, uid(h{host_idx}))) {{ cr{index} as uid }}\n\
             \x20 var(func: uid(ho{index})) @filter(NOT uid(hc{index})) {{ he{index} as uid }}\n\
             \x20 var(func: uid(co{index})) @filter(NOT uid(cc{index})) {{ ce{index} as uid }}\n\
             \x20 var(func: uid(ho{index})) @filter(gt(topo.last_seen, {observed_at})) {{ hn{index} as uid }}\n\
             \x20 var(func: uid(co{index})) @filter(gt(topo.last_seen, {observed_at})) {{ cn{index} as uid }}\n"
        ));

        let hosted_set = hosted_projection_node(edge, &hosted_key, index, host_idx);
        let hosted_base = format!(
            "eq(len(s{index}), 1) AND eq(len(h{host_idx}), 1) AND eq(len(hn{index}), 0) AND eq(len(hi{index}), 0)"
        );
        mutations.push(mutation(
            &format!("@if({hosted_base} AND eq(len(hr{index}), 0))"),
            &hosted_set,
            None,
        )?);
        mutations.push(mutation(
            &format!("@if({hosted_base} AND gt(len(hr{index}), 0))"),
            &hosted_set,
            Some(&json!([{"uid": format!("uid(hr{index})"), "topo.dst": null}])),
        )?);
        mutations.push(mutation(
            &format!("@if({hosted_base} AND gt(len(he{index}), 0))"),
            &json!({}),
            Some(&json!([{"uid": format!("uid(he{index})")}])),
        )?);

        let contained_set = contained_projection_node(edge, &contained_key, index, host_idx);
        let contained_base = format!(
            "eq(len(s{index}), 1) AND eq(len(h{host_idx}), 1) AND eq(len(cn{index}), 0) AND eq(len(ci{index}), 0)"
        );
        mutations.push(mutation(
            &format!("@if({contained_base} AND eq(len(cr{index}), 0))"),
            &contained_set,
            None,
        )?);
        mutations.push(mutation(
            &format!("@if({contained_base} AND gt(len(cr{index}), 0))"),
            &contained_set,
            Some(&json!([{"uid": format!("uid(cr{index})"), "topo.src": null}])),
        )?);
        mutations.push(mutation(
            &format!("@if({contained_base} AND gt(len(ce{index}), 0))"),
            &json!({}),
            Some(&json!([{"uid": format!("uid(ce{index})")}])),
        )?);
    }

    query.push('}');
    Ok((query, mutations, host_ids.len()))
}

fn hosted_projection_node(
    edge: &EdgeWrite,
    projection_key: &str,
    index: usize,
    host_idx: usize,
) -> Value {
    json!({
        "uid": format!("uid(hc{index})"),
        "dgraph.type": "TopologyEdge",
        "topo.link_key": projection_key,
        "topo.src": [{"uid": format!("uid(s{index})")}],
        "topo.dst": [{"uid": format!("uid(h{host_idx})")}],
        "topo.kind": "HOSTED_ON",
        "topo.protocol": edge.protocol(),
        "topo.evidence_class": edge.evidence_class(),
        "topo.ingestor": edge.ingestor(),
        "topo.confidence_tier": edge.confidence_tier(),
        "topo.telemetry_eligible": false,
        "topo.stale": false,
        "topo.last_seen": edge.last_seen(),
    })
}

fn contained_projection_node(
    edge: &EdgeWrite,
    projection_key: &str,
    index: usize,
    host_idx: usize,
) -> Value {
    json!({
        "uid": format!("uid(cc{index})"),
        "dgraph.type": "TopologyEdge",
        "topo.link_key": projection_key,
        "topo.src": [{"uid": format!("uid(h{host_idx})")}],
        "topo.dst": [{"uid": format!("uid(s{index})")}],
        "topo.kind": "CONTAINS",
        "topo.protocol": edge.protocol(),
        "topo.evidence_class": edge.evidence_class(),
        "topo.ingestor": edge.ingestor(),
        "topo.confidence_tier": edge.confidence_tier(),
        "topo.telemetry_eligible": false,
        "topo.stale": false,
        "topo.last_seen": edge.last_seen(),
    })
}

/// Quote `value` as a DQL string literal. Dgraph unquotes DQL strings with
/// Go's escape rules, which accept every escape a JSON string uses, so quotes,
/// backslashes and newlines in the value survive unchanged.
pub(crate) fn dql_string(value: &str) -> String {
    Value::String(value.to_owned()).to_string()
}

#[cfg(test)]
mod tests {
    use super::{CanonicalEdgeRow, EndpointId, dql_string};

    #[test]
    fn dql_string_escapes_quotes_backslashes_and_newlines() {
        assert_eq!(dql_string("Gi0/1"), r#""Gi0/1""#);
        assert_eq!(
            dql_string("sr:host01/\"port\" a\\b\nc"),
            r#""sr:host01/\"port\" a\\b\nc""#
        );
    }

    fn row(src: serde_json::Value, dst: serde_json::Value) -> CanonicalEdgeRow {
        serde_json::from_value(serde_json::json!({
            "topo.link_key": "MTR_PATH|sr:host01.example.com|192.0.2.10||",
            "topo.kind": "MTR_PATH",
            "topo.src": [src],
            "topo.dst": [dst],
        }))
        .expect("row")
    }

    #[test]
    fn an_mtr_endpoint_may_be_a_hop_node() {
        let edge = row(
            serde_json::json!({ "device.id": "sr:host01.example.com" }),
            serde_json::json!({ "hop.ip": "192.0.2.10" }),
        )
        .into_edge()
        .expect("a hop-terminated MTR edge must read back");

        assert_eq!(edge.source(), "sr:host01.example.com");
        assert_eq!(edge.target(), "192.0.2.10");
    }

    #[test]
    fn an_endpoint_with_no_identity_drops_the_edge() {
        assert!(
            row(
                serde_json::json!({ "device.id": "sr:host01.example.com" }),
                serde_json::json!({}),
            )
            .into_edge()
            .is_none(),
            "an endpoint carrying neither device.id nor hop.ip is not an identity"
        );
    }

    #[test]
    fn device_id_wins_when_an_endpoint_carries_both() {
        let endpoint: EndpointId = serde_json::from_value(serde_json::json!({
            "device.id": "sr:host01.example.com",
            "hop.ip": "192.0.2.10",
        }))
        .expect("endpoint");
        assert_eq!(endpoint.id(), Some("sr:host01.example.com"));
    }

    #[test]
    fn missing_observation_time_stays_unknown_and_attachment_is_stale() {
        let cutoff = chrono::DateTime::parse_from_rfc3339("2024-01-01T00:00:00Z").unwrap();
        let mut row = row(
            serde_json::json!({ "device.id": "synthetic-a" }),
            serde_json::json!({ "device.id": "synthetic-b" }),
        );
        row.kind = "ATTACHED_TO".into();

        let edge = row
            .into_view_edge(cutoff)
            .expect("attachment remains visible");
        assert!(edge.stale());
        assert_eq!(edge.last_seen(), None);
    }
}
