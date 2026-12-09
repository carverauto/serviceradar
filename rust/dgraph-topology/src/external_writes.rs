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

//! Chunked, idempotent Dgraph writes and TTL pruning for Horizon external
//! topology snapshots and status patches.

use std::collections::{BTreeSet, HashMap};

use chrono::{DateTime, Duration, SecondsFormat, Utc};
use dgraph_client::{Mutation, ReadWrite, Txn};
use serde::Deserialize;
use serde_json::{Value, json};

use crate::canonical_read::next_uid;
use crate::client::{TopologyClient, dql_string};
use crate::errors::TopologyError;
use crate::external_diff::{DesiredEntity, Row, uid_list_contains};
use crate::schema::{EGRESS_STITCH_INGESTOR, HORIZON_INGESTOR};
use crate::types::{
    ExternalEdgeWrite, ExternalNodeKind, ExternalNodeWrite, ExternalPruneItem, ExternalPrunePage,
    ExternalPrunePhase, ExternalSnapshotWrite, ExternalStatusPatch, ExternalUpsertStats,
};

const UPSERT_CHUNK_SIZE: usize = 500;
const AGE_PAGE_SIZE: usize = 4096;
const MAX_PRUNE_SCAN_PAGE_SIZE: usize = 500;
const EXTERNAL_EDGE_KINDS_DQL: &str = "\"EGRESSES_TO\", \"BORDER_HANDOFF\", \"TRACEROUTE_HOP\", \
    \"AS_REL_PROVIDER\", \"AS_REL_PEER\", \"IXP_MEMBER\", \"ANYCAST_SERVES\"";
const EXTERNAL_PREFIX_FILTER_DQL: &str =
    "has(prefix.last_seen) OR has(prefix.expires_at) OR gt(prefix.asn, 0)";
/// Default TTL (15 minutes) used as a fallback against `last_seen` only when
/// `expires_at` is absent on an external node or edge.
pub const DEFAULT_EXTERNAL_TTL_SECS: i64 = 900;

impl TopologyClient {
    /// Upsert a deduplicated Horizon external topology snapshot in bounded
    /// chunks. Repeating the same snapshot is idempotent and writes nothing
    /// beyond a lease refresh once one is due: each chunk reads the stored
    /// records and commits only new entities and changed predicates (see
    /// [`crate::external_diff`]). When `discard_when_expired` is set (Horizon
    /// shards), `generated_at + ttl_secs` sets the write deadline. A chunk
    /// discarded on expiry contributes no counts. Earlier completed chunks
    /// remain committed and are included in the returned counts.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if a Horizon shard's `generated_at` is not
    /// RFC3339 or a Dgraph transaction fails or returns an invalid response.
    pub async fn upsert_external_topology(
        &self,
        snapshot: &ExternalSnapshotWrite,
    ) -> Result<ExternalUpsertStats, TopologyError> {
        let deduped = snapshot.deduped();
        let ttl_secs = ttl_i64(deduped.ttl_secs);
        let deadline = if deduped.discard_when_expired {
            let generated =
                DateTime::parse_from_rfc3339(deduped.generated_at.trim()).map_err(|err| {
                    TopologyError::InvalidValue(format!(
                        "snapshot generated_at must be RFC3339: {err}"
                    ))
                })?;
            Some(generated.with_timezone(&Utc) + Duration::seconds(ttl_secs))
        } else {
            None
        };
        let mut stats = ExternalUpsertStats {
            nodes_upserted: 0,
            edges_upserted: 0,
            edges_skipped: 0,
        };
        for chunk in deduped.nodes.chunks(UPSERT_CHUNK_SIZE) {
            if past(deadline) {
                return Ok(stats);
            }
            if let Commit::Expired = self
                .upsert_external_node_chunk(chunk, ttl_secs, deadline)
                .await?
            {
                return Ok(stats);
            }
            stats.nodes_upserted += chunk.len();
        }

        for chunk in deduped.edges.chunks(UPSERT_CHUNK_SIZE) {
            if past(deadline) {
                return Ok(stats);
            }
            let Some(outcome) = self
                .upsert_external_edge_chunk(chunk, ttl_secs, deadline)
                .await?
            else {
                return Ok(stats);
            };
            stats.edges_upserted += outcome.upserted;
            stats.edges_skipped += outcome.skipped;
        }
        Ok(stats)
    }

    /// Apply an incremental status patch (`outage_state`, `rpki_state`,
    /// `rtbh_active`) to an existing external node or prefix. Only predicates
    /// whose stored value differs are written, and the lease is refreshed as
    /// described in [`crate::external_diff`]; a patch that changes nothing
    /// sends no mutation.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if the transaction fails.
    pub async fn upsert_external_status(
        &self,
        patch: &ExternalStatusPatch,
    ) -> Result<(), TopologyError> {
        if patch.entity_id.trim().is_empty() {
            return Err(TopologyError::InvalidValue(
                "external status patch entity_id must not be empty".to_string(),
            ));
        }

        let (ext_desired, pfx_desired) = external_status_desired(patch);
        let id_q = dql_string(&patch.entity_id);
        let query = format!(
            "{{\n  ext(func: eq(ext.id, {id_q})) {{ {} }}\n  pfx(func: eq(prefix.cidr, {id_q})) {{ {} }}\n}}",
            read_fields([&ext_desired]),
            read_fields([&pfx_desired]),
        );

        let mut txn = self.dgraph().new_txn();
        let mut blocks = read_blocks(&mut txn, &query).await?;
        let mut writes = Vec::new();
        // A patch applies only when the id names exactly one stored entity.
        for (block, desired) in [("ext", &ext_desired), ("pfx", &pfx_desired)] {
            if let [row] = blocks.remove(block).unwrap_or_default().as_slice() {
                push_update(&mut writes, row, desired.changed_fields(row));
            }
        }
        commit_writes(txn, writes, None).await?;
        Ok(())
    }

    /// Delete stale Horizon external edges and orphan external vertices whose
    /// `expires_at` precedes `now_rfc3339`, or (only when `expires_at` is
    /// absent) whose `last_seen` precedes `now_rfc3339 - 900s`. Internal
    /// `Device`, `Interface`, `HopNode`, `CANONICAL_TOPOLOGY`, and `MTR_PATH`
    /// records are never touched.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if `now_rfc3339` is not valid RFC3339 or
    /// Dgraph rejects a page query or mutation.
    pub async fn prune_stale_external(&self, now_rfc3339: &str) -> Result<usize, TopologyError> {
        let (now_iso, fallback_cutoff) =
            derive_external_prune_window(now_rfc3339, DEFAULT_EXTERNAL_TTL_SECS)?;
        let deleted_edges = self
            .prune_stale_external_edges(&now_iso, &fallback_cutoff)
            .await?;
        let deleted_nodes = self
            .prune_orphan_external_nodes(&now_iso, &fallback_cutoff)
            .await?;
        Ok(deleted_edges + deleted_nodes)
    }

    /// Reconcile `egress_stitch_v1` edges by deleting any stored stitch edge
    /// whose `topo.link_key` is not in `keep_link_keys`. When `device_ids` is
    /// non-empty, reconciliation is scoped to outgoing `~topo.src` stitch edges
    /// from those devices; when empty, all `egress_stitch_v1` edges are checked.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if a Dgraph read or delete mutation fails.
    pub async fn reconcile_egress_edges(
        &self,
        device_ids: &[String],
        keep_link_keys: &[String],
    ) -> Result<usize, TopologyError> {
        let keep: BTreeSet<&str> = keep_link_keys.iter().map(String::as_str).collect();
        let stale_uids = if device_ids.is_empty() {
            self.find_stale_egress_uids_global(&keep).await?
        } else {
            self.find_stale_egress_uids_for_devices(device_ids, &keep)
                .await?
        };
        if stale_uids.is_empty() {
            return Ok(0);
        }
        let mut deleted = 0usize;
        for chunk in stale_uids.chunks(UPSERT_CHUNK_SIZE) {
            let deletes: Vec<Value> = chunk.iter().map(|uid| json!({ "uid": uid })).collect();
            let payload = serde_json::to_vec(&deletes)
                .map_err(|err| TopologyError::Serde(err.to_string()))?;
            let mutation = Mutation::new().delete_json(payload);
            let mut txn = self.dgraph().new_txn();
            txn.upsert("", vec![mutation], true)
                .await
                .map_err(|err| TopologyError::from_dgraph(&err))?;
            deleted += chunk.len();
        }
        Ok(deleted)
    }

    /// Scan one UID-paginated page of external entities for the online
    /// out-of-set prune sweep. Never touches internal `Device`, `Interface`,
    /// `HopNode`, `CANONICAL_TOPOLOGY`, or `MTR_PATH` records.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if a Dgraph read fails or returns malformed JSON.
    pub async fn scan_external_prune_page(
        &self,
        phase: ExternalPrunePhase,
        after_uid: u64,
        page_size: usize,
    ) -> Result<ExternalPrunePage, TopologyError> {
        let limit = page_size.clamp(1, MAX_PRUNE_SCAN_PAGE_SIZE);
        let cursor = if after_uid == 0 {
            String::new()
        } else {
            format!(", after: {after_uid:#x}")
        };
        let mut txn = self.dgraph().new_read_only_txn();
        match phase {
            ExternalPrunePhase::ExternalEdges => {
                let query = format!(
                    "{{\n  items(func: eq(topo.kind, [{EXTERNAL_EDGE_KINDS_DQL}]), first: {limit}{cursor}) {{\n    uid\n    topo.kind\n    topo.link_key\n    topo.ingestor\n    topo.border_asn\n    topo.src {{ uid device.id ext.id ext.kind prefix.cidr }}\n    topo.dst {{ uid device.id ext.id ext.kind ext.asn prefix.cidr }}\n  }}\n}}"
                );
                let resp = txn
                    .query(&query)
                    .await
                    .map_err(|err| TopologyError::from_dgraph(&err))?;
                let parsed: PruneEdgePageBlock = serde_json::from_slice(resp.json())
                    .map_err(|err| TopologyError::Serde(err.to_string()))?;
                let raw_count = parsed.items.len();
                let mut next = after_uid;
                let mut items = Vec::with_capacity(raw_count);
                for row in parsed.items {
                    next = next_uid(&row.uid, next)?;
                    let src = row.src.first();
                    let dst = row.dst.first();
                    let src_is_internal = src.map(|n| n.device_id.is_some());
                    let src_id = src.and_then(PruneEndpointRow::canonical_id);
                    let dst_id = dst.and_then(PruneEndpointRow::canonical_id);
                    let dst_kind = dst.and_then(|n| {
                        n.ext_kind
                            .clone()
                            .or_else(|| n.prefix_cidr.as_ref().map(|_| "Prefix".to_string()))
                            .or_else(|| n.device_id.as_ref().map(|_| "Device".to_string()))
                    });
                    let dst_asn = dst.and_then(|n| n.ext_asn);
                    items.push(ExternalPruneItem {
                        uid: row.uid,
                        uid_num: next,
                        phase,
                        entity_id: row.link_key,
                        kind: row.kind,
                        asn: row.border_asn,
                        ingestor: row.ingestor,
                        src_id,
                        src_is_internal,
                        dst_id,
                        dst_kind,
                        dst_asn,
                        attached_iface_uids: Vec::new(),
                    });
                }
                Ok(ExternalPrunePage {
                    phase,
                    items,
                    next_after_uid: next,
                    has_more: raw_count >= limit,
                })
            }
            ExternalPrunePhase::Prefixes => {
                let query = format!(
                    "{{\n  items(func: type(Prefix), first: {limit}{cursor}) @filter({EXTERNAL_PREFIX_FILTER_DQL}) {{\n    uid\n    prefix.cidr\n    prefix.asn\n    ~iface.prefixes {{ uid }}\n  }}\n}}"
                );
                let resp = txn
                    .query(&query)
                    .await
                    .map_err(|err| TopologyError::from_dgraph(&err))?;
                let parsed: PrunePrefixPageBlock = serde_json::from_slice(resp.json())
                    .map_err(|err| TopologyError::Serde(err.to_string()))?;
                let raw_count = parsed.items.len();
                let mut next = after_uid;
                let mut items = Vec::with_capacity(raw_count);
                for row in parsed.items {
                    next = next_uid(&row.uid, next)?;
                    let attached_iface_uids = row
                        .rev_ifaces
                        .into_iter()
                        .map(|iface| iface.uid)
                        .filter(|uid| !uid.is_empty())
                        .collect();
                    items.push(ExternalPruneItem {
                        uid: row.uid,
                        uid_num: next,
                        phase,
                        entity_id: row.cidr,
                        kind: Some("Prefix".to_string()),
                        asn: row.asn,
                        ingestor: None,
                        src_id: None,
                        src_is_internal: None,
                        dst_id: None,
                        dst_kind: None,
                        dst_asn: None,
                        attached_iface_uids,
                    });
                }
                Ok(ExternalPrunePage {
                    phase,
                    items,
                    next_after_uid: next,
                    has_more: raw_count >= limit,
                })
            }
            ExternalPrunePhase::ExternalNodes => {
                let query = format!(
                    "{{\n  items(func: has(ext.id), first: {limit}{cursor}) {{\n    uid\n    ext.id\n    ext.kind\n    ext.asn\n  }}\n}}"
                );
                let resp = txn
                    .query(&query)
                    .await
                    .map_err(|err| TopologyError::from_dgraph(&err))?;
                let parsed: PruneNodePageBlock = serde_json::from_slice(resp.json())
                    .map_err(|err| TopologyError::Serde(err.to_string()))?;
                let raw_count = parsed.items.len();
                let mut next = after_uid;
                let mut items = Vec::with_capacity(raw_count);
                for row in parsed.items {
                    next = next_uid(&row.uid, next)?;
                    items.push(ExternalPruneItem {
                        uid: row.uid,
                        uid_num: next,
                        phase,
                        entity_id: row.ext_id,
                        kind: row.ext_kind,
                        asn: row.ext_asn,
                        ingestor: None,
                        src_id: None,
                        src_is_internal: None,
                        dst_id: None,
                        dst_kind: None,
                        dst_asn: None,
                        attached_iface_uids: Vec::new(),
                    });
                }
                Ok(ExternalPrunePage {
                    phase,
                    items,
                    next_after_uid: next,
                    has_more: raw_count >= limit,
                })
            }
        }
    }

    /// Delete confirmed out-of-set external entity UIDs for `phase`.
    ///
    /// - `ExternalEdges`: deletes each edge node UID.
    /// - `Prefixes`: detaches any `iface.prefixes` references pointing to each
    ///   target prefix UID and deletes the `Prefix` node in the same transaction.
    /// - `ExternalNodes`: deletes any remaining external `TopologyEdge` nodes
    ///   referencing each target external node UID and deletes the node itself.
    ///
    /// # Errors
    ///
    /// Returns [`TopologyError`] if any UID is invalid or a Dgraph transaction fails.
    pub async fn delete_external_prune_items(
        &self,
        phase: ExternalPrunePhase,
        uids: &[String],
    ) -> Result<usize, TopologyError> {
        let mut valid_uids = BTreeSet::new();
        for raw in uids {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            if parse_valid_uid(trimmed).is_none() {
                return Err(TopologyError::InvalidValue(format!(
                    "invalid Dgraph uid for external prune delete: {trimmed}"
                )));
            }
            valid_uids.insert(trimmed.to_string());
        }
        if valid_uids.is_empty() {
            return Ok(0);
        }

        let ordered: Vec<String> = valid_uids.into_iter().collect();
        let mut deleted = 0usize;
        for chunk in ordered.chunks(UPSERT_CHUNK_SIZE) {
            match phase {
                ExternalPrunePhase::ExternalEdges => {
                    let deletes: Vec<Value> =
                        chunk.iter().map(|uid| json!({ "uid": uid })).collect();
                    let payload = serde_json::to_vec(&deletes)
                        .map_err(|err| TopologyError::Serde(err.to_string()))?;
                    let mut txn = self.dgraph().new_txn();
                    txn.mutate(Mutation::new().delete_json(payload).commit_now())
                        .await
                        .map_err(|err| TopologyError::from_dgraph(&err))?;
                    deleted += chunk.len();
                }
                ExternalPrunePhase::Prefixes => {
                    let uid_list = chunk.join(", ");
                    let query = format!(
                        "{{\n  q(func: uid({uid_list})) @filter(type(Prefix) AND ({EXTERNAL_PREFIX_FILTER_DQL})) {{\n    uid\n    ~iface.prefixes {{ uid }}\n  }}\n}}"
                    );
                    let mut txn = self.dgraph().new_txn();
                    let resp = txn
                        .query(&query)
                        .await
                        .map_err(|err| TopologyError::from_dgraph(&err))?;
                    let block: PrefixDeleteRefsBlock = serde_json::from_slice(resp.json())
                        .map_err(|err| TopologyError::Serde(err.to_string()))?;
                    let mut deletes: Vec<Value> = Vec::new();
                    let mut count = 0usize;
                    for row in block.q {
                        if row.uid.is_empty() {
                            continue;
                        }
                        for iface in row.rev_ifaces {
                            if !iface.uid.is_empty() {
                                deletes.push(json!({
                                    "uid": iface.uid,
                                    "iface.prefixes": [{ "uid": row.uid }]
                                }));
                            }
                        }
                        deletes.push(json!({ "uid": row.uid }));
                        count += 1;
                    }
                    if deletes.is_empty() {
                        txn.discard()
                            .await
                            .map_err(|err| TopologyError::from_dgraph(&err))?;
                    } else {
                        let payload = serde_json::to_vec(&deletes)
                            .map_err(|err| TopologyError::Serde(err.to_string()))?;
                        txn.mutate(Mutation::new().delete_json(payload).commit_now())
                            .await
                            .map_err(|err| TopologyError::from_dgraph(&err))?;
                        deleted += count;
                    }
                }
                ExternalPrunePhase::ExternalNodes => {
                    let uid_list = chunk.join(", ");
                    let query = format!(
                        "{{\n  q(func: uid({uid_list})) @filter(has(ext.id)) {{\n    uid\n    ~topo.src @filter(eq(topo.kind, [{EXTERNAL_EDGE_KINDS_DQL}])) {{ uid }}\n    ~topo.dst @filter(eq(topo.kind, [{EXTERNAL_EDGE_KINDS_DQL}])) {{ uid }}\n  }}\n}}"
                    );
                    let mut txn = self.dgraph().new_txn();
                    let resp = txn
                        .query(&query)
                        .await
                        .map_err(|err| TopologyError::from_dgraph(&err))?;
                    let block: NodeDeleteRefsBlock = serde_json::from_slice(resp.json())
                        .map_err(|err| TopologyError::Serde(err.to_string()))?;
                    let mut deletes: Vec<Value> = Vec::new();
                    let mut seen_edge_uids: BTreeSet<String> = BTreeSet::new();
                    let mut count = 0usize;
                    for row in block.q {
                        if row.uid.is_empty() {
                            continue;
                        }
                        for edge in row.out_edges.into_iter().chain(row.in_edges) {
                            if !edge.uid.is_empty() && seen_edge_uids.insert(edge.uid.clone()) {
                                deletes.push(json!({ "uid": edge.uid }));
                            }
                        }
                        deletes.push(json!({ "uid": row.uid }));
                        count += 1;
                    }
                    if deletes.is_empty() {
                        txn.discard()
                            .await
                            .map_err(|err| TopologyError::from_dgraph(&err))?;
                    } else {
                        let payload = serde_json::to_vec(&deletes)
                            .map_err(|err| TopologyError::Serde(err.to_string()))?;
                        txn.mutate(Mutation::new().delete_json(payload).commit_now())
                            .await
                            .map_err(|err| TopologyError::from_dgraph(&err))?;
                        deleted += count;
                    }
                }
            }
        }
        Ok(deleted)
    }

    async fn find_stale_egress_uids_global(
        &self,
        keep: &BTreeSet<&str>,
    ) -> Result<Vec<String>, TopologyError> {
        let ingestor_q = dql_string(EGRESS_STITCH_INGESTOR);
        let mut after = 0u64;
        let mut stale = Vec::new();
        let mut txn = self.dgraph().new_read_only_txn();
        loop {
            let cursor = if after == 0 {
                String::new()
            } else {
                format!(", after: {after:#x}")
            };
            let query = format!(
                "{{\n  edges(func: type(TopologyEdge), first: {AGE_PAGE_SIZE}{cursor}) \
                 @filter(eq(topo.ingestor, {ingestor_q})) {{\n    uid\n    topo.link_key\n  }}\n}}"
            );
            let resp = txn
                .query(&query)
                .await
                .map_err(|err| TopologyError::from_dgraph(&err))?;
            let page: EgressEdgesBlock = serde_json::from_slice(resp.json())
                .map_err(|err| TopologyError::Serde(err.to_string()))?;
            let count = page.edges.len();
            for row in page.edges {
                after = next_uid(&row.uid, after)?;
                let keep_it = row
                    .link_key
                    .as_deref()
                    .is_some_and(|key| keep.contains(key));
                if !keep_it && !row.uid.is_empty() {
                    stale.push(row.uid);
                }
            }
            if count < AGE_PAGE_SIZE {
                return Ok(stale);
            }
        }
    }

    async fn find_stale_egress_uids_for_devices(
        &self,
        device_ids: &[String],
        keep: &BTreeSet<&str>,
    ) -> Result<Vec<String>, TopologyError> {
        let ingestor_q = dql_string(EGRESS_STITCH_INGESTOR);
        let mut stale = BTreeSet::new();
        let mut txn = self.dgraph().new_read_only_txn();
        for chunk in device_ids.chunks(50) {
            let mut query = String::from("{\n");
            for (idx, device_id) in chunk.iter().enumerate() {
                let id_q = dql_string(device_id);
                query.push_str(&format!(
                    "  d{idx}(func: eq(device.id, {id_q})) {{ ~topo.src @filter(eq(topo.ingestor, {ingestor_q})) {{ uid topo.link_key }} }}\n"
                ));
            }
            query.push('}');
            let resp = txn
                .query(&query)
                .await
                .map_err(|err| TopologyError::from_dgraph(&err))?;
            let map: HashMap<String, Vec<DeviceEgressRow>> = serde_json::from_slice(resp.json())
                .map_err(|err| TopologyError::Serde(err.to_string()))?;
            for dev in map.into_values().flatten() {
                for edge in dev.out_edges {
                    let keep_it = edge
                        .link_key
                        .as_deref()
                        .is_some_and(|key| keep.contains(key));
                    if !keep_it && !edge.uid.is_empty() {
                        stale.insert(edge.uid);
                    }
                }
            }
        }
        Ok(stale.into_iter().collect())
    }

    /// Write one chunk of nodes: one read of the stored records, then a single
    /// commit carrying only new nodes and changed predicates.
    async fn upsert_external_node_chunk(
        &self,
        nodes: &[ExternalNodeWrite],
        ttl_secs: i64,
        deadline: Option<DateTime<Utc>>,
    ) -> Result<Commit, TopologyError> {
        if nodes.is_empty() {
            return Ok(Commit::Done);
        }
        let desired: Vec<DesiredEntity> = nodes
            .iter()
            .map(|node| external_node_desired(node, ttl_secs))
            .collect();
        let (prefixes, others): (Vec<_>, Vec<_>) = nodes
            .iter()
            .zip(&desired)
            .partition(|(node, _)| node.kind == ExternalNodeKind::Prefix);

        let mut query = String::from("{\n");
        for (block, pred, group) in [
            ("ext", "ext.id", &others),
            ("pfx", "prefix.cidr", &prefixes),
        ] {
            if group.is_empty() {
                continue;
            }
            let ids = dql_list(group.iter().map(|(node, _)| node.id.as_str()));
            let fields = read_fields(group.iter().map(|(_, d)| *d));
            query.push_str(&format!(
                "  {block}(func: eq({pred}, {ids})) {{ {fields} }}\n"
            ));
        }
        query.push('}');

        let mut txn = self.dgraph().new_txn();
        let blocks = read_blocks(&mut txn, &query).await?;
        let ext_rows = rows_by(blocks.get("ext"), "ext.id");
        let pfx_rows = rows_by(blocks.get("pfx"), "prefix.cidr");

        let mut writes = Vec::new();
        for (idx, (node, want)) in nodes.iter().zip(&desired).enumerate() {
            let stored = if node.kind == ExternalNodeKind::Prefix {
                pfx_rows.get(node.id.as_str())
            } else {
                ext_rows.get(node.id.as_str())
            };
            match stored {
                None => writes.push(Value::Object(want.create_payload(&format!("_:n{idx}")))),
                Some(rows) => {
                    for row in rows {
                        push_update(&mut writes, row, want.changed_fields(row));
                    }
                }
            }
        }
        commit_writes(txn, writes, deadline).await
    }

    /// Write one chunk of edges. Every endpoint id in the chunk is resolved
    /// once (four indexed lookups for the whole chunk, not per edge), stored
    /// edges are read by link key, and a single commit carries only new edges
    /// and changed predicates.
    async fn upsert_external_edge_chunk(
        &self,
        edges: &[ExternalEdgeWrite],
        ttl_secs: i64,
        deadline: Option<DateTime<Utc>>,
    ) -> Result<Option<EdgeChunkOutcome>, TopologyError> {
        let mut outcome = EdgeChunkOutcome::default();
        if edges.is_empty() {
            return Ok(Some(outcome));
        }
        let desired: Vec<DesiredEntity> = edges
            .iter()
            .map(|edge| external_edge_desired(edge, ttl_secs))
            .collect();
        let keys: Vec<String> = edges.iter().map(ExternalEdgeWrite::link_key).collect();
        let endpoint_ids: BTreeSet<&str> = edges
            .iter()
            .flat_map(|edge| [edge.src_id.as_str(), edge.dst_id.as_str()])
            .collect();

        let ids = dql_list(endpoint_ids.iter().copied());
        let key_list = dql_list(keys.iter().map(String::as_str));
        let fields = read_fields(&desired);
        let mut query = String::from("{\n");
        for (block, pred) in ENDPOINT_PREDICATES {
            query.push_str(&format!(
                "  {block}(func: eq({pred}, {ids})) {{ uid {pred} }}\n"
            ));
        }
        query.push_str(&format!(
            "  edges(func: eq(topo.link_key, {key_list})) {{ {fields} topo.src {{ uid }} topo.dst {{ uid }} }}\n}}"
        ));

        let mut txn = self.dgraph().new_txn();
        let blocks = read_blocks(&mut txn, &query).await?;
        let endpoints = resolve_endpoints(&blocks);
        let stored_edges = rows_by(blocks.get("edges"), "topo.link_key");

        let mut writes = Vec::new();
        for (idx, (edge, want)) in edges.iter().zip(&desired).enumerate() {
            let (Some(src), Some(dst)) = (
                unique_uid(&endpoints, &edge.src_id),
                unique_uid(&endpoints, &edge.dst_id),
            ) else {
                outcome.skipped += 1;
                continue;
            };
            outcome.upserted += 1;
            match stored_edges.get(keys[idx].as_str()) {
                None => {
                    let mut obj = want.create_payload(&format!("_:e{idx}"));
                    obj.insert("topo.src".to_string(), json!([{ "uid": src }]));
                    obj.insert("topo.dst".to_string(), json!([{ "uid": dst }]));
                    writes.push(Value::Object(obj));
                }
                Some(rows) => {
                    for row in rows {
                        let mut changed = want.changed_fields(row);
                        for (pred, uid) in [("topo.src", src), ("topo.dst", dst)] {
                            if !uid_list_contains(row, pred, uid) {
                                changed.insert(pred.to_string(), json!([{ "uid": uid }]));
                            }
                        }
                        push_update(&mut writes, row, changed);
                    }
                }
            }
        }
        Ok(match commit_writes(txn, writes, deadline).await? {
            Commit::Done => Some(outcome),
            Commit::Expired => None,
        })
    }

    async fn prune_stale_external_edges(
        &self,
        now_rfc3339: &str,
        fallback_cutoff: &str,
    ) -> Result<usize, TopologyError> {
        let delete = json!({ "uid": "uid(aged)" });
        let mut after = 0u64;
        let mut deleted = 0usize;
        loop {
            let query = build_prune_stale_external_edges_query(
                now_rfc3339,
                fallback_cutoff,
                AGE_PAGE_SIZE,
                after,
            );
            let page: StaleRows = self
                .exec_upsert(
                    &query,
                    vec![ext_mutation(
                        "@if(gt(len(aged), 0))",
                        &json!({}),
                        Some(&delete),
                    )?],
                )
                .await?;
            for row in &page.stale {
                after = next_uid(&row.uid, after)?;
            }
            deleted += page.stale.len();
            if page.stale.len() < AGE_PAGE_SIZE {
                return Ok(deleted);
            }
        }
    }

    async fn prune_orphan_external_nodes(
        &self,
        now_rfc3339: &str,
        fallback_cutoff: &str,
    ) -> Result<usize, TopologyError> {
        let delete = json!({ "uid": "uid(aged)" });
        let mut after = 0u64;
        let mut deleted = 0usize;
        loop {
            let query = build_prune_orphan_external_nodes_query(
                now_rfc3339,
                fallback_cutoff,
                AGE_PAGE_SIZE,
                after,
            );
            let page: StaleRows = self
                .exec_upsert(
                    &query,
                    vec![ext_mutation(
                        "@if(gt(len(aged), 0))",
                        &json!({}),
                        Some(&delete),
                    )?],
                )
                .await?;
            for row in &page.stale {
                after = next_uid(&row.uid, after)?;
            }
            deleted += page.stale.len();
            if page.stale.len() < AGE_PAGE_SIZE {
                return Ok(deleted);
            }
        }
    }

    async fn exec_upsert<T>(
        &self,
        query: &str,
        mutations: Vec<Mutation>,
    ) -> Result<T, TopologyError>
    where
        T: for<'de> Deserialize<'de>,
    {
        let mut txn = self.dgraph().new_txn();
        let response = txn
            .upsert(query, mutations, true)
            .await
            .map_err(|err| TopologyError::from_dgraph(&err))?;
        serde_json::from_slice(response.json()).map_err(|err| TopologyError::Serde(err.to_string()))
    }
}

#[derive(Debug, Deserialize)]
struct UidOnly {
    #[allow(dead_code)]
    uid: String,
}

#[derive(Debug, Deserialize, Default)]
struct StaleRows {
    #[serde(default)]
    stale: Vec<UidOnly>,
}

#[derive(Debug, Deserialize, Default)]
struct EgressEdgeRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "topo.link_key")]
    link_key: Option<String>,
}

#[derive(Debug, Deserialize, Default)]
struct EgressEdgesBlock {
    #[serde(default)]
    edges: Vec<EgressEdgeRow>,
}

#[derive(Debug, Deserialize, Default)]
struct DeviceEgressRow {
    #[serde(default, rename = "~topo.src")]
    out_edges: Vec<EgressEdgeRow>,
}

#[derive(Debug, Deserialize, Default)]
struct PruneEndpointRow {
    #[serde(default, rename = "device.id")]
    device_id: Option<String>,
    #[serde(default, rename = "ext.id")]
    ext_id: Option<String>,
    #[serde(default, rename = "ext.kind")]
    ext_kind: Option<String>,
    #[serde(default, rename = "ext.asn")]
    ext_asn: Option<i64>,
    #[serde(default, rename = "prefix.cidr")]
    prefix_cidr: Option<String>,
}

impl PruneEndpointRow {
    fn canonical_id(&self) -> Option<String> {
        self.device_id
            .clone()
            .or_else(|| self.ext_id.clone())
            .or_else(|| self.prefix_cidr.clone())
    }
}

#[derive(Debug, Deserialize, Default)]
struct PruneEdgeRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "topo.kind")]
    kind: Option<String>,
    #[serde(default, rename = "topo.link_key")]
    link_key: Option<String>,
    #[serde(default, rename = "topo.ingestor")]
    ingestor: Option<String>,
    #[serde(default, rename = "topo.border_asn")]
    border_asn: Option<i64>,
    #[serde(default, rename = "topo.src")]
    src: Vec<PruneEndpointRow>,
    #[serde(default, rename = "topo.dst")]
    dst: Vec<PruneEndpointRow>,
}

#[derive(Debug, Deserialize, Default)]
struct PruneEdgePageBlock {
    #[serde(default)]
    items: Vec<PruneEdgeRow>,
}

#[derive(Debug, Deserialize, Default)]
struct PrunePrefixRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "prefix.cidr")]
    cidr: Option<String>,
    #[serde(default, rename = "prefix.asn")]
    asn: Option<i64>,
    #[serde(default, rename = "~iface.prefixes")]
    rev_ifaces: Vec<UidOnly>,
}

#[derive(Debug, Deserialize, Default)]
struct PrunePrefixPageBlock {
    #[serde(default)]
    items: Vec<PrunePrefixRow>,
}

#[derive(Debug, Deserialize, Default)]
struct PruneNodeRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "ext.id")]
    ext_id: Option<String>,
    #[serde(default, rename = "ext.kind")]
    ext_kind: Option<String>,
    #[serde(default, rename = "ext.asn")]
    ext_asn: Option<i64>,
}

#[derive(Debug, Deserialize, Default)]
struct PruneNodePageBlock {
    #[serde(default)]
    items: Vec<PruneNodeRow>,
}

#[derive(Debug, Deserialize, Default)]
struct PrefixDeleteRefRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "~iface.prefixes")]
    rev_ifaces: Vec<UidOnly>,
}

#[derive(Debug, Deserialize, Default)]
struct PrefixDeleteRefsBlock {
    #[serde(default)]
    q: Vec<PrefixDeleteRefRow>,
}

#[derive(Debug, Deserialize, Default)]
struct NodeDeleteRefRow {
    #[serde(default)]
    uid: String,
    #[serde(default, rename = "~topo.src")]
    out_edges: Vec<UidOnly>,
    #[serde(default, rename = "~topo.dst")]
    in_edges: Vec<UidOnly>,
}

#[derive(Debug, Deserialize, Default)]
struct NodeDeleteRefsBlock {
    #[serde(default)]
    q: Vec<NodeDeleteRefRow>,
}

fn parse_valid_uid(raw: &str) -> Option<u64> {
    let hex = raw.strip_prefix("0x").or_else(|| raw.strip_prefix("0X"))?;
    if hex.is_empty() {
        return None;
    }
    u64::from_str_radix(hex, 16).ok().filter(|&v| v > 0)
}

fn ext_mutation(
    condition: &str,
    set: &Value,
    delete: Option<&Value>,
) -> Result<Mutation, TopologyError> {
    let payload = serde_json::to_vec(set).map_err(|err| TopologyError::Serde(err.to_string()))?;
    let mut mutation = Mutation::new().set_json(payload).cond(condition);
    if let Some(delete) = delete {
        let del =
            serde_json::to_vec(delete).map_err(|err| TopologyError::Serde(err.to_string()))?;
        mutation = mutation.delete_json(del);
    }
    Ok(mutation)
}

/// Lookups that can resolve an edge endpoint id, as `(block, predicate)`.
const ENDPOINT_PREDICATES: [(&str, &str); 4] = [
    ("ep_dev", "device.id"),
    ("ep_hop", "hop.ip"),
    ("ep_pfx", "prefix.cidr"),
    ("ep_ext", "ext.id"),
];

/// Whether a chunk's transaction ran to completion or was dropped because its
/// shard expired before the mutation could be submitted.
enum Commit {
    Done,
    Expired,
}

#[derive(Debug, Default)]
struct EdgeChunkOutcome {
    upserted: usize,
    skipped: usize,
}

type Blocks = HashMap<String, Vec<Row>>;

async fn read_blocks(txn: &mut Txn<ReadWrite>, query: &str) -> Result<Blocks, TopologyError> {
    let resp = txn
        .query(query)
        .await
        .map_err(|err| TopologyError::from_dgraph(&err))?;
    serde_json::from_slice(resp.json()).map_err(|err| TopologyError::Serde(err.to_string()))
}

/// Commit `writes` in the transaction that read the stored state, so a
/// concurrent write to the same keys aborts one of the two. A chunk with
/// nothing to write, or whose deadline passed while it was read, sends no
/// mutation and no commit; the latter reports [`Commit::Expired`].
async fn commit_writes(
    mut txn: Txn<ReadWrite>,
    writes: Vec<Value>,
    deadline: Option<DateTime<Utc>>,
) -> Result<Commit, TopologyError> {
    let expired = past(deadline);
    if writes.is_empty() || expired {
        txn.discard()
            .await
            .map_err(|err| TopologyError::from_dgraph(&err))?;
        return Ok(if expired {
            Commit::Expired
        } else {
            Commit::Done
        });
    }
    let payload =
        serde_json::to_vec(&writes).map_err(|err| TopologyError::Serde(err.to_string()))?;
    txn.mutate(Mutation::new().set_json(payload).commit_now())
        .await
        .map_err(|err| TopologyError::from_dgraph(&err))?;
    Ok(Commit::Done)
}

fn past(deadline: Option<DateTime<Utc>>) -> bool {
    deadline.is_some_and(|deadline| deadline < Utc::now())
}

fn push_update(writes: &mut Vec<Value>, row: &Row, mut changed: Row) {
    if changed.is_empty() {
        return;
    }
    if let Some(uid) = row.get("uid") {
        changed.insert("uid".to_string(), uid.clone());
        writes.push(Value::Object(changed));
    }
}

/// Stored rows grouped by their identity predicate. Duplicates under one id
/// are all kept so each receives the same update.
fn rows_by<'a>(rows: Option<&'a Vec<Row>>, pred: &str) -> HashMap<&'a str, Vec<&'a Row>> {
    let mut map: HashMap<&str, Vec<&Row>> = HashMap::new();
    for row in rows.into_iter().flatten() {
        if let Some(id) = row.get(pred).and_then(Value::as_str) {
            map.entry(id).or_default().push(row);
        }
    }
    map
}

fn resolve_endpoints(blocks: &Blocks) -> HashMap<&str, BTreeSet<&str>> {
    let mut map: HashMap<&str, BTreeSet<&str>> = HashMap::new();
    for (block, pred) in ENDPOINT_PREDICATES {
        for row in blocks.get(block).into_iter().flatten() {
            if let (Some(id), Some(uid)) = (
                row.get(pred).and_then(Value::as_str),
                row.get("uid").and_then(Value::as_str),
            ) {
                map.entry(id).or_default().insert(uid);
            }
        }
    }
    map
}

/// An endpoint id resolves only when exactly one stored vertex carries it.
fn unique_uid<'a>(endpoints: &HashMap<&str, BTreeSet<&'a str>>, id: &str) -> Option<&'a str> {
    match endpoints.get(id) {
        Some(uids) if uids.len() == 1 => uids.first().copied(),
        _ => None,
    }
}

/// `uid` plus every predicate the given assertions compare.
fn read_fields<'a>(desired: impl IntoIterator<Item = &'a DesiredEntity>) -> String {
    let mut preds = BTreeSet::new();
    for want in desired {
        preds.extend(want.content.keys().map(String::as_str));
        preds.insert(want.last_seen_pred);
        preds.insert(want.expires_pred);
    }
    std::iter::once("uid")
        .chain(preds)
        .collect::<Vec<_>>()
        .join(" ")
}

fn dql_list<'a>(values: impl IntoIterator<Item = &'a str>) -> String {
    let items: Vec<String> = values.into_iter().map(dql_string).collect();
    format!("[{}]", items.join(", "))
}

fn ttl_i64(ttl_secs: u64) -> i64 {
    i64::try_from(ttl_secs).unwrap_or(i64::MAX).max(1)
}

fn external_node_desired(node: &ExternalNodeWrite, ttl_secs: i64) -> DesiredEntity {
    let mut content = Row::new();
    if node.kind == ExternalNodeKind::Prefix {
        let family = if node.id.contains(':') {
            "ipv6"
        } else {
            "ipv4"
        };
        put(&mut content, "dgraph.type", Some("Prefix"));
        put(&mut content, "prefix.cidr", Some(node.id.as_str()));
        put(&mut content, "prefix.family", Some(family));
        put(&mut content, "prefix.asn", node.asn);
        put(
            &mut content,
            "prefix.rpki_state",
            node.rpki_state.as_deref(),
        );
        put(&mut content, "prefix.rtbh_active", node.rtbh_active);
        put(&mut content, "prefix.max_length", node.max_length);
        put(
            &mut content,
            "prefix.irr_status",
            node.irr_status.as_deref(),
        );
        return DesiredEntity {
            content,
            last_seen_pred: "prefix.last_seen",
            expires_pred: "prefix.expires_at",
            last_seen: node.last_seen.clone(),
            expires_at: node.expires_at.clone(),
            ttl_secs,
        };
    }

    let ingestor = non_blank(node.ingestor.as_deref()).unwrap_or(HORIZON_INGESTOR);
    put(&mut content, "dgraph.type", Some(node.kind.as_str()));
    put(&mut content, "ext.id", Some(node.id.as_str()));
    put(&mut content, "ext.kind", Some(node.kind.as_str()));
    put(&mut content, "ext.ingestor", Some(ingestor));
    put(&mut content, "ext.stale", Some(false));
    put(&mut content, "ext.asn", node.asn);
    put(&mut content, "ext.label", node.label.as_deref());
    put(&mut content, "ext.region", node.region.as_deref());
    put(&mut content, "ext.ip", node.ip.as_deref());
    put(&mut content, "ext.rpki_state", node.rpki_state.as_deref());
    put(&mut content, "ext.rtbh_active", node.rtbh_active);
    put(&mut content, "ext.metro", node.metro.as_deref());
    put(&mut content, "ext.iata", node.iata.as_deref());
    put(
        &mut content,
        "ext.country_code",
        node.country_code.as_deref(),
    );
    put(
        &mut content,
        "ext.outage_state",
        node.outage_state.as_deref(),
    );
    put(
        &mut content,
        "ext.port_speed_mbps",
        node.port_speed_mbps.filter(|&v| v > 0),
    );
    DesiredEntity {
        content,
        last_seen_pred: "ext.last_seen",
        expires_pred: "ext.expires_at",
        last_seen: node.last_seen.clone(),
        expires_at: node.expires_at.clone(),
        ttl_secs,
    }
}

fn external_edge_desired(edge: &ExternalEdgeWrite, snapshot_ttl_secs: i64) -> DesiredEntity {
    let ingestor = non_blank(edge.ingestor.as_deref()).unwrap_or(HORIZON_INGESTOR);
    let egress = ingestor == EGRESS_STITCH_INGESTOR;
    let protocol = if egress { "egress" } else { "horizon" };
    let egress_source = non_blank(edge.egress_source.as_deref());
    let evidence_class = if egress {
        egress_source.map_or_else(|| "egress".to_string(), |s| format!("egress-{s}"))
    } else {
        "external".to_string()
    };

    let mut content = Row::new();
    put(&mut content, "dgraph.type", Some("TopologyEdge"));
    put(&mut content, "topo.link_key", Some(edge.link_key()));
    put(&mut content, "topo.kind", Some(edge.kind.as_str()));
    put(&mut content, "topo.protocol", Some(protocol));
    put(&mut content, "topo.evidence_class", Some(evidence_class));
    put(&mut content, "topo.ingestor", Some(ingestor));
    put(&mut content, "topo.confidence_tier", Some("observed"));
    put(&mut content, "topo.stale", Some(false));
    put(&mut content, "topo.border_asn", edge.border_asn);
    put(
        &mut content,
        "topo.as_boundary_confidence",
        edge.as_boundary_confidence,
    );
    put(&mut content, "topo.avg_rtt_us", edge.avg_rtt_us);
    put(&mut content, "topo.loss_pct", edge.loss_pct);
    put(
        &mut content,
        "topo.port_speed_mbps",
        edge.port_speed_mbps.filter(|&v| v > 0),
    );
    put(
        &mut content,
        "topo.if_name_ab",
        non_blank(edge.if_name.as_deref()),
    );
    put(&mut content, "topo.if_index_ab", edge.if_index);
    put(&mut content, "topo.egress_source", egress_source);
    put(&mut content, "topo.egress_primary", edge.egress_primary);
    put(&mut content, "topo.ttl_secs", edge.ttl_secs);
    DesiredEntity {
        content,
        last_seen_pred: "topo.last_seen",
        expires_pred: "topo.expires_at",
        last_seen: edge.last_seen.clone(),
        expires_at: edge.expires_at.clone(),
        ttl_secs: edge
            .ttl_secs
            .filter(|&ttl| ttl > 0)
            .unwrap_or(snapshot_ttl_secs),
    }
}

/// The `ext.*` and `prefix.*` assertions a status patch makes. The lease TTL
/// is the patch's own `expires_at - last_seen`.
fn external_status_desired(patch: &ExternalStatusPatch) -> (DesiredEntity, DesiredEntity) {
    let ttl_secs = patch
        .expires_at
        .as_deref()
        .and_then(|exp| {
            let exp = DateTime::parse_from_rfc3339(exp.trim()).ok()?;
            let seen = DateTime::parse_from_rfc3339(patch.last_seen.trim()).ok()?;
            Some((exp - seen).num_seconds())
        })
        .filter(|&ttl| ttl > 0)
        .unwrap_or(DEFAULT_EXTERNAL_TTL_SECS);

    let mut ext = Row::new();
    put(&mut ext, "ext.stale", Some(false));
    put(&mut ext, "ext.outage_state", patch.outage_state.as_deref());
    put(&mut ext, "ext.rpki_state", patch.rpki_state.as_deref());
    put(&mut ext, "ext.rtbh_active", patch.rtbh_active);

    let mut pfx = Row::new();
    put(&mut pfx, "prefix.rpki_state", patch.rpki_state.as_deref());
    put(&mut pfx, "prefix.rtbh_active", patch.rtbh_active);

    let lease = |content, last_seen_pred, expires_pred| DesiredEntity {
        content,
        last_seen_pred,
        expires_pred,
        last_seen: patch.last_seen.clone(),
        expires_at: patch.expires_at.clone(),
        ttl_secs,
    };
    (
        lease(ext, "ext.last_seen", "ext.expires_at"),
        lease(pfx, "prefix.last_seen", "prefix.expires_at"),
    )
}

fn non_blank(value: Option<&str>) -> Option<&str> {
    value.map(str::trim).filter(|s| !s.is_empty())
}

fn put<T: serde::Serialize>(obj: &mut Row, key: &str, val: Option<T>) {
    if let Some(value) = val {
        obj.insert(key.to_string(), json!(value));
    }
}

/// Derive `(now_rfc3339, fallback_cutoff_rfc3339)` for external topology TTL
/// pruning. `now_rfc3339` is compared against `expires_at`; `fallback_cutoff`
/// (`now - default_ttl_secs`) is compared against `last_seen` only when
/// `expires_at` is absent.
///
/// # Errors
///
/// Returns [`TopologyError::InvalidValue`] if `now_rfc3339` is not valid RFC3339.
pub fn derive_external_prune_window(
    now_rfc3339: &str,
    default_ttl_secs: i64,
) -> Result<(String, String), TopologyError> {
    let parsed = DateTime::parse_from_rfc3339(now_rfc3339.trim()).map_err(|err| {
        TopologyError::InvalidValue(format!("prune timestamp must be RFC3339: {err}"))
    })?;
    let now_utc = parsed.with_timezone(&Utc);
    let fallback_utc = now_utc - Duration::seconds(default_ttl_secs.max(1));
    Ok((
        now_utc.to_rfc3339_opts(SecondsFormat::AutoSi, true),
        fallback_utc.to_rfc3339_opts(SecondsFormat::AutoSi, true),
    ))
}

/// Build the paged DQL query selecting stale external `TopologyEdge` UIDs.
#[must_use]
pub fn build_prune_stale_external_edges_query(
    now_rfc3339: &str,
    fallback_cutoff_rfc3339: &str,
    page_size: usize,
    after: u64,
) -> String {
    let now_q = dql_string(now_rfc3339);
    let fallback_q = dql_string(fallback_cutoff_rfc3339);
    let ingestor_q = dql_string(HORIZON_INGESTOR);
    let cursor = if after == 0 {
        String::new()
    } else {
        format!(", after: {after:#x}")
    };
    format!(
        "{{\n  stale(func: type(TopologyEdge), first: {page_size}{cursor}) @filter(eq(topo.ingestor, {ingestor_q}) AND ((has(topo.expires_at) AND lt(topo.expires_at, {now_q})) OR (NOT has(topo.expires_at) AND lt(topo.last_seen, {fallback_q})))) {{\n    aged as uid\n  }}\n}}"
    )
}

/// Build the paged DQL query selecting stale orphan external vertex UIDs.
#[must_use]
pub fn build_prune_orphan_external_nodes_query(
    now_rfc3339: &str,
    fallback_cutoff_rfc3339: &str,
    page_size: usize,
    after: u64,
) -> String {
    let now_q = dql_string(now_rfc3339);
    let fallback_q = dql_string(fallback_cutoff_rfc3339);
    let ingestor_q = dql_string(HORIZON_INGESTOR);
    let cursor = if after == 0 {
        String::new()
    } else {
        format!(", after: {after:#x}")
    };
    format!(
        "{{\n  stale(func: has(ext.id), first: {page_size}{cursor}) @filter(eq(ext.ingestor, {ingestor_q}) AND ((has(ext.expires_at) AND lt(ext.expires_at, {now_q})) OR (NOT has(ext.expires_at) AND lt(ext.last_seen, {fallback_q}))) AND eq(count(~topo.src), 0) AND eq(count(~topo.dst), 0)) {{\n    aged as uid\n  }}\n}}"
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prune_window_and_queries_separate_expires_at_from_fallback_last_seen() {
        let (now, fallback) =
            derive_external_prune_window("2026-11-25T00:16:00Z", DEFAULT_EXTERNAL_TTL_SECS)
                .expect("valid rfc3339");
        assert_eq!(now, "2026-11-25T00:16:00Z");
        assert_eq!(fallback, "2026-11-25T00:01:00Z");

        let edge_q = build_prune_stale_external_edges_query(&now, &fallback, 4096, 0);
        assert!(edge_q.contains(
            "((has(topo.expires_at) AND lt(topo.expires_at, \"2026-11-25T00:16:00Z\")) OR (NOT has(topo.expires_at) AND lt(topo.last_seen, \"2026-11-25T00:01:00Z\")))"
        ));

        let node_q = build_prune_orphan_external_nodes_query(&now, &fallback, 4096, 0x10);
        assert!(node_q.contains("after: 0x10"));
        assert!(node_q.contains(
            "((has(ext.expires_at) AND lt(ext.expires_at, \"2026-11-25T00:16:00Z\")) OR (NOT has(ext.expires_at) AND lt(ext.last_seen, \"2026-11-25T00:01:00Z\")))"
        ));
    }

    #[test]
    fn ttl_semantics_expire_short_ttl_at_60s_and_preserve_6h_ttl_at_16m() {
        let is_stale =
            |expires_at: Option<&str>, last_seen: &str, now: &str, fallback: &str| match expires_at
            {
                Some(exp) => exp < now,
                None => last_seen < fallback,
            };

        let last_seen = "2026-11-25T00:00:00Z";
        let short_exp = "2026-11-25T00:01:00Z";
        let long_exp = "2026-11-25T06:00:00Z";

        let (now_61s, fb_61s) =
            derive_external_prune_window("2026-11-25T00:01:01Z", DEFAULT_EXTERNAL_TTL_SECS)
                .expect("valid");
        assert!(is_stale(Some(short_exp), last_seen, &now_61s, &fb_61s));
        assert!(!is_stale(Some(long_exp), last_seen, &now_61s, &fb_61s));

        let (now_16m, fb_16m) =
            derive_external_prune_window("2026-11-25T00:16:00Z", DEFAULT_EXTERNAL_TTL_SECS)
                .expect("valid");
        assert!(last_seen < fb_16m.as_str());
        assert!(!is_stale(Some(long_exp), last_seen, &now_16m, &fb_16m));
        assert!(is_stale(None, last_seen, &now_16m, &fb_16m));
    }
}
