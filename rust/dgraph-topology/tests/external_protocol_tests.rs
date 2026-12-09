use std::collections::{BTreeSet, HashMap, HashSet};
use std::sync::{Arc, Mutex};

use dgraph_topology::{
    EGRESS_STITCH_INGESTOR, ExternalEdgeKind, ExternalEdgeWrite, ExternalNodeKind,
    ExternalNodeWrite, ExternalPrunePhase, ExternalSnapshotWrite, ExternalStatusPatch,
    TopologyClient,
};
use proto_dgraph::api;
use proto_dgraph::api::dgraph_server::{Dgraph, DgraphServer};
use serde_json::{Value, json};
use tokio::net::TcpListener;
use tokio::task::JoinHandle;
use tokio_stream::wrappers::TcpListenerStream;
use tonic::{Request, Response, Status};

#[derive(Default)]
struct MockExternalDgraph {
    nodes: Vec<Value>,
    edges: Vec<Value>,
    prefix_links: Vec<Value>,
    queries: Vec<String>,
    /// Every committed `set_json` object, in commit order.
    sets: Vec<Value>,
    /// Every committed `delete_json` object, in commit order.
    deletes: Vec<Value>,
    next_uid: u64,
    next_ts: u64,
    /// Latency added to every request, to model a slow Alpha.
    latency: std::time::Duration,
    /// Transactions whose entity read has not yet been followed by a write.
    read_ts: HashSet<u64>,
    /// Writes of transactions that have not committed yet.
    pending: HashMap<u64, Vec<Value>>,
}

impl MockExternalDgraph {
    /// Assigns a fresh start timestamp to a request that opens a transaction
    /// and echoes it back, the way Dgraph does.
    fn handle(&mut self, req: api::Request) -> Result<api::Response, Status> {
        let ts = if req.start_ts == 0 {
            self.next_ts += 1;
            self.next_ts
        } else if req.start_ts <= self.next_ts {
            req.start_ts
        } else {
            return Err(Status::invalid_argument("unknown start_ts"));
        };
        let mut res = self.route(req, ts)?;
        res.txn = Some(api::TxnContext {
            start_ts: ts,
            ..Default::default()
        });
        Ok(res)
    }

    /// A chunk write (a `set_json` mutation without a query) must run in the
    /// transaction whose entity read it was planned from, and becomes visible
    /// only once that transaction commits.
    fn route(&mut self, req: api::Request, ts: u64) -> Result<api::Response, Status> {
        self.queries.push(req.query.clone());
        for m in &req.mutations {
            let Ok(set) = serde_json::from_slice::<Value>(&m.set_json) else {
                continue;
            };
            let objs = match set {
                Value::Array(items) => items,
                obj => vec![obj],
            };
            if req.query.is_empty() && !self.read_ts.remove(&ts) {
                return Err(Status::failed_precondition(
                    "write outside the transaction that read the stored state",
                ));
            }
            self.pending.entry(ts).or_default().extend(objs);
        }
        if req.commit_now {
            self.commit(ts);
        }
        if req.mutations.is_empty() && is_entity_read(&req.query) {
            self.read_ts.insert(ts);
            return Ok(self.handle_entity_read(&req.query));
        }
        if !req.mutations.is_empty() && req.query.contains("aged as uid") {
            return self.handle_prune(&req.query);
        }
        if !req.mutations.is_empty() && req.query.is_empty() {
            return self.handle_delete_mutation(&req.mutations);
        }
        if req.query.contains("direct(func: eq(topo.kind,") {
            return self.handle_egress_seed(&req.query);
        }
        if req.query.contains("vantages(func: eq(ext.kind,") {
            return self.handle_egress_targets();
        }
        if req.query.contains("d0(func: eq(device.id,") {
            return self.handle_device_egress_lookup(&req.query);
        }
        if req.query.contains("func: type(TopologyEdge)") && req.query.contains("egress_stitch_v1")
        {
            return self.handle_global_egress_lookup();
        }
        if req.query.contains("a(func: eq(device.id,") {
            return self.handle_seed_resolve(&req.query);
        }
        if req.query.contains("a(func: eq(ext.id,") {
            return self.handle_asn_seed_resolve(&req.query);
        }
        if req.query.contains("asns(func: eq(ext.asn,") {
            return self.handle_prefix_asn_bridge(&req.query);
        }
        if req.query.contains("prefixes(func: eq(prefix.asn,") {
            return self.handle_asn_prefixes(&req.query);
        }
        if req.query.contains("prefixes(func: type(Prefix)") {
            return self.handle_spof_prefixes(&req.query);
        }
        if req.query.contains("edges(func: type(TopologyEdge)") {
            return self.handle_spof_edges(&req.query);
        }
        if req.query.contains("items(func: ") {
            return self.handle_prune_scan(&req.query);
        }
        if req.query.contains("q(func: uid(") {
            return self.handle_hop_expand(&req.query);
        }
        Ok(ok_json(json!({})))
    }

    fn handle_prune(&mut self, query: &str) -> Result<api::Response, Status> {
        let now = extract_quoted_after(query, "expires_at, ").unwrap_or_default();
        let fallback = extract_quoted_after(query, "last_seen, ").unwrap_or_default();
        let is_edge = query.contains("type(TopologyEdge)");

        let mut aged = Vec::new();
        if is_edge {
            self.edges.retain(|e| {
                let stale = matches_prune(
                    e.get("topo.expires_at").and_then(Value::as_str),
                    e.get("topo.last_seen").and_then(Value::as_str),
                    &now,
                    &fallback,
                ) && e.get("topo.ingestor").and_then(Value::as_str)
                    == Some("horizon_topology_v1");
                if stale {
                    aged.push(json!({ "uid": e["uid"] }));
                }
                !stale
            });
        } else {
            let connected: HashSet<&str> = self
                .edges
                .iter()
                .flat_map(|e| [edge_end_uid(e, "topo.src"), edge_end_uid(e, "topo.dst")])
                .flatten()
                .collect();
            let mut removed = Vec::new();
            for n in &self.nodes {
                let uid = n["uid"].as_str().unwrap_or("");
                let orphan = !connected.contains(uid);
                let stale = n.get("ext.ingestor").and_then(Value::as_str)
                    == Some("horizon_topology_v1")
                    && orphan
                    && matches_prune(
                        n.get("ext.expires_at").and_then(Value::as_str),
                        n.get("ext.last_seen").and_then(Value::as_str),
                        &now,
                        &fallback,
                    );
                if stale {
                    removed.push(uid.to_string());
                    aged.push(json!({ "uid": uid }));
                }
            }
            self.nodes
                .retain(|n| !removed.contains(&n["uid"].as_str().unwrap_or("").to_string()));
        }
        Ok(ok_json(json!({ "stale": aged })))
    }

    /// Answers the per-chunk reads of the external write path: every
    /// `NAME(func: eq(PRED, VALUE | [VALUES]))` block returns the stored
    /// entities whose `PRED` is one of the values.
    fn handle_entity_read(&self, query: &str) -> api::Response {
        let mut out = serde_json::Map::new();
        for line in query.lines() {
            let Some((name, rest)) = line.trim().split_once("(func: eq(") else {
                continue;
            };
            let Some((pred, rest)) = rest.split_once(", ") else {
                continue;
            };
            let Some((raw, selection)) = rest.split_once(")) {") else {
                continue;
            };
            let wanted: Vec<Value> = match serde_json::from_str(raw).expect("values") {
                Value::Array(items) => items,
                one => vec![one],
            };
            let selection = parse_selection(selection);
            let rows: Vec<Value> = self
                .nodes
                .iter()
                .chain(&self.edges)
                .filter(|e| e.get(pred).is_some_and(|v| wanted.contains(v)))
                .map(|e| project(e, &selection))
                .collect();
            out.insert(name.to_string(), Value::Array(rows));
        }
        ok_json(Value::Object(out))
    }

    fn commit(&mut self, ts: u64) {
        for obj in self.pending.remove(&ts).unwrap_or_default() {
            self.apply_set(&obj);
            self.sets.push(obj);
        }
    }

    /// Applies a `set_json` object the way Dgraph does: a blank node creates
    /// an entity, an explicit uid merges into it, and list predicates append.
    fn apply_set(&mut self, obj: &Value) {
        let Some(uid) = obj["uid"].as_str() else {
            return;
        };
        if uid.starts_with("uid(") {
            return;
        }
        let target = if uid.starts_with("_:") {
            self.next_uid += 1;
            let fresh = json!({ "uid": format!("{:#x}", 0x1000 + self.next_uid) });
            if obj.get("topo.link_key").is_some() {
                self.edges.push(fresh);
                self.edges.last_mut()
            } else {
                self.nodes.push(fresh);
                self.nodes.last_mut()
            }
        } else {
            self.nodes
                .iter_mut()
                .chain(self.edges.iter_mut())
                .find(|e| e["uid"] == uid)
        };
        let target = target.expect("set targets a stored uid");
        for (pred, value) in obj.as_object().expect("object") {
            match pred.as_str() {
                "uid" => {}
                "dgraph.type" | "topo.src" | "topo.dst" => {
                    let list = target[pred.as_str()]
                        .as_array()
                        .cloned()
                        .unwrap_or_default();
                    let mut list = list;
                    match value {
                        Value::Array(items) => list.extend(items.iter().cloned()),
                        one => list.push(one.clone()),
                    }
                    target[pred.as_str()] = Value::Array(list);
                }
                _ => target[pred.as_str()] = value.clone(),
            }
        }
    }

    fn handle_seed_resolve(&self, query: &str) -> Result<api::Response, Status> {
        let seed = extract_quoted_after(query, "eq(device.id, ").unwrap_or_default();
        let matches: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| {
                n.get("device.id").and_then(Value::as_str) == Some(seed.as_str())
                    || n.get("ext.id").and_then(Value::as_str) == Some(seed.as_str())
                    || n.get("prefix.cidr").and_then(Value::as_str) == Some(seed.as_str())
            })
            .cloned()
            .collect();
        Ok(ok_json(json!({ "a": matches })))
    }

    fn handle_asn_seed_resolve(&self, query: &str) -> Result<api::Response, Status> {
        let wanted_id = extract_quoted_after(query, "eq(ext.id, ");
        let wanted_asn = parse_arg_usize(query, "eq(ext.asn,").and_then(|v| i64::try_from(v).ok());
        let matches: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| {
                n.get("ext.kind").and_then(Value::as_str) == Some("ASN")
                    && (wanted_id
                        .as_deref()
                        .is_some_and(|id| n.get("ext.id").and_then(Value::as_str) == Some(id))
                        || wanted_asn
                            .is_some_and(|a| n.get("ext.asn").and_then(Value::as_i64) == Some(a)))
            })
            .cloned()
            .collect();
        Ok(ok_json(json!({ "a": matches })))
    }

    fn handle_prefix_asn_bridge(&self, query: &str) -> Result<api::Response, Status> {
        let wanted: HashSet<i64> = extract_bracket_list(query, "eq(ext.asn, [")
            .split(',')
            .filter_map(|s| s.trim().parse::<i64>().ok())
            .collect();
        let asns: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| {
                n.get("ext.kind").and_then(Value::as_str) == Some("ASN")
                    && n.get("ext.asn")
                        .and_then(Value::as_i64)
                        .is_some_and(|a| wanted.contains(&a))
            })
            .cloned()
            .collect();
        Ok(ok_json(json!({ "asns": asns })))
    }

    fn handle_asn_prefixes(&self, query: &str) -> Result<api::Response, Status> {
        let wanted: HashSet<i64> = if query.contains("eq(prefix.asn, [") {
            extract_bracket_list(query, "eq(prefix.asn, [")
                .split(',')
                .filter_map(|s| s.trim().parse::<i64>().ok())
                .collect()
        } else {
            parse_arg_usize(query, "eq(prefix.asn,")
                .map(|v| i64::try_from(v).unwrap_or(0))
                .into_iter()
                .collect()
        };
        let prefixes: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| {
                n.get("prefix.cidr").is_some()
                    && n.get("prefix.asn")
                        .and_then(Value::as_i64)
                        .is_some_and(|a| wanted.contains(&a))
            })
            .map(|n| {
                let mut row = n.clone();
                if let Some(link) = self
                    .prefix_links
                    .iter()
                    .find(|p| p.get("prefix.cidr") == n.get("prefix.cidr"))
                    && let Some(rev) = link.get("~iface.prefixes")
                {
                    row["~iface.prefixes"] = rev.clone();
                }
                row
            })
            .collect();
        Ok(ok_json(json!({ "prefixes": prefixes })))
    }

    fn handle_egress_seed(&self, query: &str) -> Result<api::Response, Status> {
        let cap = parse_arg_usize(query, "first:").unwrap_or(50);
        let direct: Vec<Value> = self
            .edges
            .iter()
            .filter(|e| e.get("topo.kind").and_then(Value::as_str) == Some("EGRESSES_TO"))
            .take(cap)
            .cloned()
            .collect();
        let border_direct: Vec<Value> = self
            .edges
            .iter()
            .filter(|e| {
                e.get("topo.kind").and_then(Value::as_str) == Some("BORDER_HANDOFF")
                    && e.get("topo.src")
                        .and_then(Value::as_array)
                        .and_then(|arr| arr.first())
                        .and_then(|src| src.get("device.id"))
                        .is_some()
            })
            .take(cap)
            .cloned()
            .collect();
        let dev_prefixes: Vec<Value> = self.prefix_links.iter().take(cap).cloned().collect();
        Ok(ok_json(json!({
            "direct": direct,
            "border_direct": border_direct,
            "dev_prefixes": dev_prefixes
        })))
    }

    fn handle_egress_targets(&self) -> Result<api::Response, Status> {
        let prefixes: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| {
                n.get("prefix.cidr").is_some()
                    && n.get("prefix.asn")
                        .and_then(Value::as_i64)
                        .is_some_and(|a| a > 0)
            })
            .cloned()
            .collect();
        let asns: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| n.get("ext.kind").and_then(Value::as_str) == Some("ASN"))
            .cloned()
            .collect();
        let vantages: Vec<Value> = self
            .nodes
            .iter()
            .filter(|n| n.get("ext.kind").and_then(Value::as_str) == Some("Vantage"))
            .cloned()
            .collect();
        Ok(ok_json(json!({
            "prefixes": prefixes,
            "asns": asns,
            "vantages": vantages
        })))
    }

    fn handle_device_egress_lookup(&self, query: &str) -> Result<api::Response, Status> {
        let dev_id = extract_quoted_after(query, "eq(device.id, ").unwrap_or_default();
        let dev_uid = self
            .nodes
            .iter()
            .find(|n| n.get("device.id").and_then(Value::as_str) == Some(dev_id.as_str()))
            .and_then(|n| n["uid"].as_str());
        let out_edges: Vec<Value> = self
            .edges
            .iter()
            .filter(|e| {
                e.get("topo.ingestor").and_then(Value::as_str) == Some(EGRESS_STITCH_INGESTOR)
                    && dev_uid.is_some_and(|u| edge_end_uid(e, "topo.src") == Some(u))
            })
            .cloned()
            .collect();
        Ok(ok_json(json!({
            "d0": [{ "~topo.src": out_edges }]
        })))
    }

    fn handle_global_egress_lookup(&self) -> Result<api::Response, Status> {
        let edges: Vec<Value> = self
            .edges
            .iter()
            .filter(|e| {
                e.get("topo.ingestor").and_then(Value::as_str) == Some(EGRESS_STITCH_INGESTOR)
            })
            .cloned()
            .collect();
        Ok(ok_json(json!({ "edges": edges })))
    }

    fn handle_delete_mutation(
        &mut self,
        mutations: &[api::Mutation],
    ) -> Result<api::Response, Status> {
        for m in mutations {
            if !m.delete_json.is_empty()
                && let Ok(Value::Array(items)) = serde_json::from_slice::<Value>(&m.delete_json)
            {
                self.deletes.extend(items.iter().cloned());
                let remove_whole: HashSet<String> = items
                    .iter()
                    .filter(|v| v.as_object().is_some_and(|m| m.len() == 1))
                    .filter_map(|v| {
                        v.get("uid")
                            .and_then(Value::as_str)
                            .map(ToString::to_string)
                    })
                    .collect();
                self.edges
                    .retain(|e| !e["uid"].as_str().is_some_and(|u| remove_whole.contains(u)));
                self.nodes
                    .retain(|n| !n["uid"].as_str().is_some_and(|u| remove_whole.contains(u)));
                self.prefix_links
                    .retain(|p| !p["uid"].as_str().is_some_and(|u| remove_whole.contains(u)));
            }
        }
        Ok(ok_json(json!({})))
    }

    fn handle_prune_scan(&self, query: &str) -> Result<api::Response, Status> {
        let first = parse_arg_usize(query, "first:").unwrap_or(500);
        let after = parse_arg_hex(query, "after:").unwrap_or(0);
        if query.contains("func: eq(topo.kind, [") {
            let mut rows: Vec<Value> = self
                .edges
                .iter()
                .filter(|e| {
                    let kind = e.get("topo.kind").and_then(Value::as_str).unwrap_or("");
                    matches!(
                        kind,
                        "EGRESSES_TO"
                            | "BORDER_HANDOFF"
                            | "TRACEROUTE_HOP"
                            | "AS_REL_PROVIDER"
                            | "AS_REL_PEER"
                            | "IXP_MEMBER"
                            | "ANYCAST_SERVES"
                    ) && parse_uid_hex(&e["uid"]) > after
                })
                .cloned()
                .collect();
            rows.sort_by_key(|e| parse_uid_hex(&e["uid"]));
            rows.truncate(first);
            Ok(ok_json(json!({ "items": rows })))
        } else if query.contains("func: type(Prefix)") {
            let external_only = query.contains("has(prefix.last_seen)")
                || query.contains("has(prefix.expires_at)")
                || query.contains("gt(prefix.asn, 0)");
            let mut rows: Vec<Value> = self
                .nodes
                .iter()
                .filter(|n| {
                    n.get("prefix.cidr").is_some()
                        && parse_uid_hex(&n["uid"]) > after
                        && (!external_only || is_external_prefix(n))
                })
                .map(|n| {
                    let mut row = n.clone();
                    if let Some(link) = self.prefix_links.iter().find(|p| p["uid"] == n["uid"])
                        && let Some(rev) = link.get("~iface.prefixes")
                    {
                        row["~iface.prefixes"] = rev.clone();
                    }
                    row
                })
                .collect();
            rows.sort_by_key(|n| parse_uid_hex(&n["uid"]));
            rows.truncate(first);
            Ok(ok_json(json!({ "items": rows })))
        } else {
            let mut rows: Vec<Value> = self
                .nodes
                .iter()
                .filter(|n| n.get("ext.id").is_some() && parse_uid_hex(&n["uid"]) > after)
                .cloned()
                .collect();
            rows.sort_by_key(|n| parse_uid_hex(&n["uid"]));
            rows.truncate(first);
            Ok(ok_json(json!({ "items": rows })))
        }
    }

    fn handle_hop_expand(&self, query: &str) -> Result<api::Response, Status> {
        let uids: Vec<&str> = query
            .split_once("func: uid(")
            .and_then(|(_, r)| r.split_once(')'))
            .map(|(u, _)| u.split(',').map(str::trim).collect())
            .unwrap_or_default();
        let mut q = Vec::new();
        let src_clause = query
            .split_once("~topo.src")
            .and_then(|(_, r)| r.split_once('{'))
            .map_or("", |(head, _)| head);
        let allowed_out_kinds: Option<Vec<String>> = src_clause
            .split_once("eq(topo.kind, [")
            .and_then(|(_, r)| r.split_once(']'))
            .map(|(list, _)| {
                list.split(',')
                    .map(|part| part.trim().trim_matches('"').to_string())
                    .filter(|s| !s.is_empty())
                    .collect()
            });
        let prefix_delete_filter = query.contains("@filter(type(Prefix) AND (");
        for uid in uids {
            if prefix_delete_filter {
                let matches = self
                    .nodes
                    .iter()
                    .find(|n| n["uid"].as_str() == Some(uid))
                    .is_some_and(|n| n.get("prefix.cidr").is_some() && is_external_prefix(n));
                if !matches {
                    continue;
                }
            }
            let out_edges: Vec<Value> = self
                .edges
                .iter()
                .filter(|e| {
                    edge_end_uid(e, "topo.src") == Some(uid)
                        && allowed_out_kinds.as_ref().is_none_or(|kinds| {
                            e.get("topo.kind")
                                .and_then(Value::as_str)
                                .is_some_and(|k| kinds.iter().any(|allowed| allowed == k))
                        })
                })
                .cloned()
                .collect();
            let dst_clause = query
                .split_once("~topo.dst")
                .and_then(|(_, r)| r.split_once('{'))
                .map_or("", |(head, _)| head);
            let allowed_in_kinds: Option<Vec<String>> = dst_clause
                .split_once("eq(topo.kind, [")
                .and_then(|(_, r)| r.split_once(']'))
                .map(|(list, _)| {
                    list.split(',')
                        .map(|part| part.trim().trim_matches('"').to_string())
                        .filter(|s| !s.is_empty())
                        .collect()
                });
            let has_in_clause = query.contains("~topo.dst");
            let in_edges: Vec<Value> = if has_in_clause {
                self.edges
                    .iter()
                    .filter(|e| {
                        edge_end_uid(e, "topo.dst") == Some(uid)
                            && allowed_in_kinds.as_ref().is_none_or(|kinds| {
                                e.get("topo.kind")
                                    .and_then(Value::as_str)
                                    .is_some_and(|k| kinds.iter().any(|allowed| allowed == k))
                            })
                    })
                    .cloned()
                    .collect()
            } else {
                Vec::new()
            };
            let interfaces: Vec<Value> = self
                .nodes
                .iter()
                .find(|n| n["uid"].as_str() == Some(uid))
                .and_then(|n| n.get("device.interfaces"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            let rev_ifaces: Vec<Value> = self
                .prefix_links
                .iter()
                .find(|p| p["uid"].as_str() == Some(uid))
                .and_then(|p| p.get("~iface.prefixes"))
                .and_then(Value::as_array)
                .cloned()
                .unwrap_or_default();
            q.push(json!({
                "uid": uid,
                "~topo.src": out_edges,
                "~topo.dst": in_edges,
                "device.interfaces": interfaces,
                "~iface.prefixes": rev_ifaces
            }));
        }
        Ok(ok_json(json!({ "q": q })))
    }

    fn handle_spof_edges(&self, query: &str) -> Result<api::Response, Status> {
        let first = parse_arg_usize(query, "first:").unwrap_or(500);
        let after = parse_arg_hex(query, "after:").unwrap_or(0);
        let canonical_only = query.contains("eq(topo.kind, \"CANONICAL_TOPOLOGY\")");
        let rows: Vec<Value> = self
            .edges
            .iter()
            .filter(|e| {
                let is_canon =
                    e.get("topo.kind").and_then(Value::as_str) == Some("CANONICAL_TOPOLOGY");
                is_canon == canonical_only && parse_uid_hex(&e["uid"]) > after
            })
            .take(first)
            .cloned()
            .collect();
        Ok(ok_json(json!({ "edges": rows })))
    }

    fn handle_spof_prefixes(&self, query: &str) -> Result<api::Response, Status> {
        let first = parse_arg_usize(query, "first:").unwrap_or(500);
        let after = parse_arg_hex(query, "after:").unwrap_or(0);
        let rows: Vec<Value> = self
            .prefix_links
            .iter()
            .filter(|p| parse_uid_hex(&p["uid"]) > after)
            .take(first)
            .cloned()
            .collect();
        Ok(ok_json(json!({ "prefixes": rows })))
    }
}

struct ServerHandle(Arc<Mutex<MockExternalDgraph>>);

#[tonic::async_trait]
impl Dgraph for ServerHandle {
    async fn login(
        &self,
        _req: Request<api::LoginRequest>,
    ) -> Result<Response<api::Response>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn query(&self, req: Request<api::Request>) -> Result<Response<api::Response>, Status> {
        let latency = self.0.lock().expect("lock").latency;
        tokio::time::sleep(latency).await;
        let res = self.0.lock().expect("lock").handle(req.into_inner())?;
        Ok(Response::new(res))
    }
    async fn alter(&self, _req: Request<api::Operation>) -> Result<Response<api::Payload>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn commit_or_abort(
        &self,
        req: Request<api::TxnContext>,
    ) -> Result<Response<api::TxnContext>, Status> {
        let ctx = req.into_inner();
        let mut state = self.0.lock().expect("lock");
        if ctx.aborted {
            state.pending.remove(&ctx.start_ts);
        } else {
            state.commit(ctx.start_ts);
        }
        Ok(Response::new(ctx))
    }
    async fn check_version(
        &self,
        _req: Request<api::Check>,
    ) -> Result<Response<api::Version>, Status> {
        Ok(Response::new(api::Version {
            tag: "mock-external-dgraph".into(),
        }))
    }
    async fn run_dql(
        &self,
        _req: Request<api::RunDqlRequest>,
    ) -> Result<Response<api::Response>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn allocate_i_ds(
        &self,
        _req: Request<api::AllocateIDsRequest>,
    ) -> Result<Response<api::AllocateIDsResponse>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn update_ext_snapshot_streaming_state(
        &self,
        _req: Request<api::UpdateExtSnapshotStreamingStateRequest>,
    ) -> Result<Response<api::UpdateExtSnapshotStreamingStateResponse>, Status> {
        Err(Status::unimplemented("unused"))
    }
    type StreamExtSnapshotStream =
        tokio_stream::Empty<Result<api::StreamExtSnapshotResponse, Status>>;
    async fn stream_ext_snapshot(
        &self,
        _req: Request<tonic::Streaming<api::StreamExtSnapshotRequest>>,
    ) -> Result<Response<Self::StreamExtSnapshotStream>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn create_namespace(
        &self,
        _req: Request<api::CreateNamespaceRequest>,
    ) -> Result<Response<api::CreateNamespaceResponse>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn drop_namespace(
        &self,
        _req: Request<api::DropNamespaceRequest>,
    ) -> Result<Response<api::DropNamespaceResponse>, Status> {
        Err(Status::unimplemented("unused"))
    }
    async fn list_namespaces(
        &self,
        _req: Request<api::ListNamespacesRequest>,
    ) -> Result<Response<api::ListNamespacesResponse>, Status> {
        Err(Status::unimplemented("unused"))
    }
}

async fn start_mock(
    state: MockExternalDgraph,
) -> (
    TopologyClient,
    Arc<Mutex<MockExternalDgraph>>,
    JoinHandle<()>,
) {
    let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
    let addr = listener.local_addr().expect("addr");
    let shared = Arc::new(Mutex::new(state));
    let svc = ServerHandle(Arc::clone(&shared));
    let task = tokio::spawn(async move {
        tonic::transport::Server::builder()
            .add_service(DgraphServer::new(svc))
            .serve_with_incoming(TcpListenerStream::new(listener))
            .await
            .expect("serve");
    });
    let client = TopologyClient::connect(&format!("dgraph://{addr}?sslmode=disable"))
        .await
        .expect("connect");
    (client, shared, task)
}

/// A block's selection set: each predicate, with the fields selected under it
/// when it is a nested `[uid]` edge.
fn parse_selection(selection: &str) -> Vec<(&str, Vec<&str>)> {
    let mut tokens: Vec<&str> = selection.split_whitespace().collect();
    assert_eq!(tokens.pop(), Some("}"), "block closes on its line");
    let mut fields = Vec::new();
    let mut iter = tokens.into_iter().peekable();
    while let Some(pred) = iter.next() {
        let mut nested = Vec::new();
        if iter.peek() == Some(&"{") {
            iter.next();
            for inner in iter.by_ref() {
                if inner == "}" {
                    break;
                }
                nested.push(inner);
            }
        }
        fields.push((pred, nested));
    }
    fields
}

/// Returns only the selected predicates of a stored entity, as Dgraph does.
fn project(row: &Value, selection: &[(&str, Vec<&str>)]) -> Value {
    let mut out = serde_json::Map::new();
    for (pred, nested) in selection {
        let Some(value) = row.get(*pred) else {
            continue;
        };
        let value = if nested.is_empty() {
            value.clone()
        } else {
            let items = value.as_array().expect("nested edge list");
            Value::Array(
                items
                    .iter()
                    .map(|item| {
                        let inner: Vec<(&str, Vec<&str>)> =
                            nested.iter().map(|f| (*f, Vec::new())).collect();
                        project(item, &inner)
                    })
                    .collect(),
            )
        };
        out.insert((*pred).to_string(), value);
    }
    Value::Object(out)
}

fn is_entity_read(query: &str) -> bool {
    [
        "ext(func: eq(ext.id,",
        "pfx(func: eq(prefix.cidr,",
        "ep_dev(func: eq(device.id,",
    ]
    .iter()
    .any(|block| query.contains(block))
}

fn ok_json(val: Value) -> api::Response {
    api::Response {
        json: serde_json::to_vec(&val).expect("json"),
        txn: Some(api::TxnContext {
            start_ts: 1,
            ..Default::default()
        }),
        ..Default::default()
    }
}

fn matches_prune(exp: Option<&str>, last_seen: Option<&str>, now: &str, fallback: &str) -> bool {
    match exp {
        Some(e) => e < now,
        None => last_seen.is_some_and(|l| l < fallback),
    }
}

fn is_external_prefix(node: &Value) -> bool {
    node.get("prefix.last_seen").is_some()
        || node.get("prefix.expires_at").is_some()
        || node
            .get("prefix.asn")
            .and_then(Value::as_i64)
            .is_some_and(|asn| asn > 0)
}

fn edge_end_uid<'a>(edge: &'a Value, key: &str) -> Option<&'a str> {
    edge.get(key)?.as_array()?.first()?.get("uid")?.as_str()
}

fn parse_uid_hex(val: &Value) -> u64 {
    val.as_str()
        .and_then(|s| s.strip_prefix("0x"))
        .and_then(|s| u64::from_str_radix(s, 16).ok())
        .unwrap_or(0)
}

fn parse_arg_usize(query: &str, pat: &str) -> Option<usize> {
    let rest = query.split_once(pat)?.1.trim_start();
    let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok()
}

fn parse_arg_hex(query: &str, pat: &str) -> Option<u64> {
    let rest = query.split_once(pat)?.1.trim_start();
    let hex = rest.strip_prefix("0x")?;
    let digits: String = hex.chars().take_while(char::is_ascii_hexdigit).collect();
    u64::from_str_radix(&digits, 16).ok()
}

fn extract_quoted_after(query: &str, pat: &str) -> Option<String> {
    let rest = query.split_once(pat)?.1;
    let after_open = rest.split_once('"')?.1;
    let val = after_open.split_once('"')?.0;
    Some(val.to_string())
}

fn extract_bracket_list(query: &str, pat: &str) -> String {
    query
        .split_once(pat)
        .and_then(|(_, r)| r.split_once(']'))
        .map_or_else(String::new, |(l, _)| l.to_string())
}

fn ext_node(uid: &str, id: &str, kind: &str, asn: Option<i64>) -> Value {
    json!({
        "uid": uid,
        "dgraph.type": [kind],
        "ext.id": id,
        "ext.kind": kind,
        "ext.asn": asn,
        "ext.ingestor": "horizon_topology_v1",
        "ext.stale": false
    })
}

fn topo_edge(uid: &str, kind: &str, src: Value, dst: Value) -> Value {
    json!({
        "uid": uid,
        "topo.kind": kind,
        "topo.ingestor": "horizon_topology_v1",
        "topo.src": [src],
        "topo.dst": [dst]
    })
}

#[tokio::test]
async fn prune_stale_external_respects_short_and_long_ttl_and_legacy_fallback() {
    let state = MockExternalDgraph {
        edges: vec![
            json!({"uid":"0x1","topo.ingestor":"horizon_topology_v1","topo.last_seen":"2026-11-25T00:00:00Z","topo.expires_at":"2026-11-25T00:01:00Z"}),
            json!({"uid":"0x2","topo.ingestor":"horizon_topology_v1","topo.last_seen":"2026-11-25T00:00:00Z","topo.expires_at":"2026-11-25T06:00:00Z"}),
            json!({"uid":"0x3","topo.ingestor":"horizon_topology_v1","topo.last_seen":"2026-11-25T00:00:00Z"}),
        ],
        ..Default::default()
    };
    let (client, shared, task) = start_mock(state).await;

    let deleted_61s = client
        .prune_stale_external("2026-11-25T00:01:01Z")
        .await
        .expect("prune 61s");
    assert_eq!(deleted_61s, 1);
    {
        let guard = shared.lock().expect("lock");
        let remaining: Vec<&str> = guard
            .edges
            .iter()
            .map(|e| e["uid"].as_str().unwrap())
            .collect();
        assert_eq!(remaining, vec!["0x2", "0x3"]);
    }

    let deleted_16m = client
        .prune_stale_external("2026-11-25T00:16:00Z")
        .await
        .expect("prune 16m");
    assert_eq!(deleted_16m, 1);
    {
        let guard = shared.lock().expect("lock");
        let remaining: Vec<&str> = guard
            .edges
            .iter()
            .map(|e| e["uid"].as_str().unwrap())
            .collect();
        assert_eq!(remaining, vec!["0x2"]);
    }
    task.abort();
}

#[tokio::test]
async fn six_way_star_truncation_emits_zero_dangling_edges() {
    let hub = json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:hub"});
    let mut nodes = vec![hub.clone()];
    let mut edges = Vec::new();
    for i in 1..=6 {
        let uid = format!("{:#x}", 10 + i);
        let fan = ext_node(&uid, &format!("tr:fan-{i}"), "TransitRouter", Some(64512));
        edges.push(topo_edge(
            &format!("{:#x}", 100 + i),
            "TRACEROUTE_HOP",
            hub.clone(),
            fan.clone(),
        ));
        nodes.push(fan);
    }
    let (client, _shared, task) = start_mock(MockExternalDgraph {
        nodes,
        edges,
        ..Default::default()
    })
    .await;

    let br = client
        .query_blast_radius("sr:hub", 4, 3)
        .await
        .expect("blast radius");
    assert!(br.truncated);
    let node_ids: BTreeSet<String> = br
        .internal_devices
        .iter()
        .chain(&br.prefixes)
        .chain(&br.external_nodes)
        .map(|n| n.id.clone())
        .collect();
    assert_eq!(node_ids.len(), 3);
    assert_eq!(br.edges.len(), 2);
    let dangling = br
        .edges
        .iter()
        .filter(|e| !node_ids.contains(&e.src_id) || !node_ids.contains(&e.dst_id))
        .count();
    assert_eq!(dangling, 0);

    let trace = client
        .query_multi_hop_trace("sr:hub", Some("tr:fan-3"), 4, 3)
        .await
        .expect("trace");
    assert!(!trace.found);
    assert_eq!(trace.hops, 0);
    assert!(trace.nodes.is_empty());
    task.abort();
}

#[tokio::test]
async fn customer_cone_clamps_seeds_to_limit_without_dangling_edges() {
    let nodes = vec![
        ext_node("0x1", "asn:64512", "ASN", Some(64512)),
        ext_node("0x2", "asn:64513", "ASN", Some(64512)),
        ext_node("0x3", "asn:64514", "ASN", Some(64512)),
    ];
    let (client, _shared, task) = start_mock(MockExternalDgraph {
        nodes,
        ..Default::default()
    })
    .await;
    let cone = client
        .query_customer_cone("64512", 4, 2)
        .await
        .expect("cone");
    assert!(cone.truncated);
    assert!(cone.edges.is_empty());
    task.abort();
}

#[tokio::test]
async fn expand_subgraph_bridges_prefix_to_asn_via_prefix_asn() {
    let pfx = json!({"uid": "0x2", "dgraph.type": ["Prefix"], "prefix.cidr": "198.51.100.0/24", "prefix.asn": 64512});
    let dev = json!({
        "uid": "0x1",
        "dgraph.type": ["Device"],
        "device.id": "sr:edge-01",
        "device.interfaces": [{"iface.prefixes": [pfx.clone()]}]
    });
    let asn = ext_node("0x3", "asn:64512", "ASN", Some(64512));
    let saas = ext_node("0x4", "saas:crm", "SaasTarget", None);
    let edge = topo_edge("0x10", "AS_REL_PROVIDER", asn.clone(), saas.clone());

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![dev, pfx, asn, saas],
        edges: vec![edge],
        ..Default::default()
    })
    .await;

    let trace = client
        .query_multi_hop_trace("sr:edge-01", Some("saas:crm"), 4, 50)
        .await
        .expect("trace");
    assert!(trace.found);
    let ids: Vec<&str> = trace.nodes.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(
        ids,
        vec!["sr:edge-01", "198.51.100.0/24", "asn:64512", "saas:crm"]
    );
    task.abort();
}

#[tokio::test]
async fn shared_fate_spofs_pages_past_2000_canonical_edges_and_includes_device_interface_prefix() {
    let mut edges = Vec::new();
    for i in 1..=2100usize {
        let d1 = json!({"uid": format!("{:#x}", 10_000 + i), "dgraph.type": ["Device"], "device.id": format!("sr:d{i}")});
        let d2 = json!({"uid": format!("{:#x}", 20_000 + i), "dgraph.type": ["Device"], "device.id": format!("sr:n{i}")});
        edges.push(topo_edge(
            &format!("{:#x}", i),
            "CANONICAL_TOPOLOGY",
            d1,
            d2,
        ));
    }

    let tr = ext_node("0x5001", "tr:spof", "TransitRouter", Some(64512));
    let s1 = ext_node("0x5002", "saas:1", "SaasTarget", None);
    let s2 = ext_node("0x5003", "saas:2", "SaasTarget", None);
    let pfx1 = json!({"uid": "0x5004", "dgraph.type": ["Prefix"], "prefix.cidr": "203.0.113.0/24", "prefix.asn": 64513});
    let dev1 = json!({"uid": "0x5005", "dgraph.type": ["Device"], "device.id": "sr:edge-01"});

    edges.push(topo_edge(
        "0x6001",
        "TRACEROUTE_HOP",
        pfx1.clone(),
        tr.clone(),
    ));
    edges.push(topo_edge("0x6002", "TRACEROUTE_HOP", tr.clone(), s1));
    edges.push(topo_edge("0x6003", "TRACEROUTE_HOP", tr, s2));

    let prefix_links = vec![json!({
        "uid": "0x5004",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "203.0.113.0/24",
        "prefix.asn": 64513,
        "~iface.prefixes": [{"~device.interfaces": [dev1]}]
    })];

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        edges,
        prefix_links,
        ..Default::default()
    })
    .await;

    let spofs = client.query_shared_fate_spofs(2, 10).await.expect("spofs");
    assert_eq!(spofs.len(), 1);
    assert_eq!(spofs[0].id, "tr:spof");
    assert_eq!(spofs[0].target_count, 2);
    assert_eq!(spofs[0].device_count, 1);
    assert_eq!(spofs[0].devices, vec!["sr:edge-01"]);
    task.abort();
}

#[tokio::test]
async fn egress_stitch_traverses_all_four_modes_and_preserves_port_speed_mbps() {
    let dev = json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:gw-01", "device.hostname": "edge-gw-01", "device.ip": "198.51.100.1"});
    let pfx = json!({"uid": "0x2", "dgraph.type": ["Prefix"], "prefix.cidr": "198.51.100.0/24", "prefix.asn": 64512});
    let mut asn = ext_node("0x3", "asn:64512", "ASN", Some(64512));
    asn["ext.label"] = json!("AS64512");
    let mut ixp = ext_node("0x4", "ixp:501", "IXP", None);
    ixp["ext.port_speed_mbps"] = json!(100_000);
    let mut vantage = ext_node("0x5", "vantage:van-1", "Vantage", Some(64513));
    vantage["ext.ip"] = json!("203.0.113.10");
    let saas1 = ext_node("0x6", "saas:app-1", "SaasTarget", None);
    let saas2 = ext_node("0x7", "saas:app-2", "SaasTarget", None);

    let mut egress_edge = topo_edge("0x10", "EGRESSES_TO", dev.clone(), asn.clone());
    egress_edge["topo.ingestor"] = json!(EGRESS_STITCH_INGESTOR);
    egress_edge["topo.port_speed_mbps"] = json!(10_000);
    egress_edge["topo.if_name_ab"] = json!("xe-0/0/0");
    egress_edge["topo.if_index_ab"] = json!(101);
    egress_edge["topo.egress_source"] = json!("manual");
    egress_edge["topo.egress_primary"] = json!(true);

    let mut ixp_edge = topo_edge("0x11", "IXP_MEMBER", asn.clone(), ixp.clone());
    ixp_edge["topo.port_speed_mbps"] = json!(100_000);

    let edges = vec![
        egress_edge,
        ixp_edge,
        topo_edge("0x12", "TRACEROUTE_HOP", ixp.clone(), saas1.clone()),
        topo_edge("0x13", "TRACEROUTE_HOP", ixp.clone(), saas2.clone()),
        topo_edge("0x14", "EGRESSES_TO", dev.clone(), vantage.clone()),
        topo_edge("0x15", "TRACEROUTE_HOP", vantage.clone(), saas1.clone()),
        topo_edge("0x16", "TRACEROUTE_HOP", vantage.clone(), saas2.clone()),
    ];

    let prefix_links = vec![json!({
        "uid": "0x2",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "198.51.100.0/24",
        "prefix.asn": 64512,
        "~iface.prefixes": [{"iface.name": "eth0", "iface.if_index": 1, "~device.interfaces": [dev.clone()]}]
    })];

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![dev, pfx, asn, ixp, vantage, saas1, saas2],
        edges,
        prefix_links,
        ..Default::default()
    })
    .await;

    // 1. Blast radius from asn:64512 traverses reverse bridge_asn_prefixes -> Prefix -> Device AND EGRESSES_TO -> Device
    let br = client
        .query_blast_radius("asn:64512", 4, 50)
        .await
        .expect("blast radius");
    assert!(
        br.internal_devices.iter().any(|d| d.id == "sr:gw-01"),
        "expected sr:gw-01 in internal_devices: {:?}",
        br.internal_devices
    );
    assert!(br.prefixes.iter().any(|p| p.id == "198.51.100.0/24"));
    let ixp_ref = br
        .external_nodes
        .iter()
        .find(|n| n.id == "ixp:501")
        .expect("ixp:501");
    assert_eq!(ixp_ref.port_speed_mbps, Some(100_000));
    let egress_ref = br
        .edges
        .iter()
        .find(|e| e.kind == "EGRESSES_TO" && e.dst_id == "asn:64512")
        .expect("egresses_to edge");
    assert_eq!(egress_ref.port_speed_mbps, Some(10_000));
    assert_eq!(egress_ref.if_name.as_deref(), Some("xe-0/0/0"));
    assert_eq!(egress_ref.if_index, Some(101));
    assert_eq!(egress_ref.egress_source.as_deref(), Some("manual"));
    assert_eq!(egress_ref.egress_primary, Some(true));

    // 2. Shared-fate SPOFs includes EGRESSES_TO, Vantage, and ASN edge bottleneck fallback
    let spofs = client.query_shared_fate_spofs(2, 10).await.expect("spofs");
    let asn_spof = spofs
        .iter()
        .find(|s| s.id == "asn:64512")
        .expect("asn spof");
    assert_eq!(asn_spof.port_speed_mbps, Some(10_000));
    assert_eq!(asn_spof.devices, vec!["sr:gw-01"]);
    let ixp_spof = spofs.iter().find(|s| s.id == "ixp:501").expect("ixp spof");
    assert_eq!(ixp_spof.port_speed_mbps, Some(100_000));
    assert_eq!(ixp_spof.devices, vec!["sr:gw-01"]);
    let van_spof = spofs
        .iter()
        .find(|s| s.id == "vantage:van-1")
        .expect("vantage spof");
    assert_eq!(van_spof.devices, vec!["sr:gw-01"]);

    // 3. Customer cone discovers inbound Device via ~topo.dst EGRESSES_TO
    let cone = client
        .query_customer_cone("64512", 4, 50)
        .await
        .expect("customer cone");
    assert!(cone.impacted_devices.iter().any(|d| d.id == "sr:gw-01"));
    assert!(cone.saas_targets.iter().any(|t| t.id == "saas:app-1"));

    // 4. Multi-hop trace inside -> outside
    let trace = client
        .query_multi_hop_trace("sr:gw-01", Some("saas:app-1"), 4, 50)
        .await
        .expect("trace");
    assert!(trace.found);

    // 5. God View B2 query_egress_topology & query_external_egress_targets
    let egress = client
        .query_egress_topology(4, 50)
        .await
        .expect("egress topology");
    assert_eq!(egress.egress_devices.len(), 1);
    assert_eq!(egress.egress_devices[0].id, "sr:gw-01");
    assert_eq!(egress.egress_devices[0].egress_source, "manual");
    assert_eq!(egress.egress_devices[0].port_speed_mbps, Some(10_000));
    assert!(egress.external_nodes.iter().any(|n| n.id == "asn:64512"));
    assert!(
        !egress.external_nodes.iter().any(|n| n.id == "saas:app-1"),
        "non-egress SaaS targets must not be expanded by query_egress_topology"
    );

    let targets = client
        .query_external_egress_targets(100)
        .await
        .expect("egress targets");
    assert_eq!(targets.prefixes.len(), 1);
    assert_eq!(targets.asns.len(), 1);
    assert_eq!(targets.vantages.len(), 1);

    task.abort();
}

#[tokio::test]
async fn prune_stale_external_preserves_egress_stitch_and_reconcile_removes_stale() {
    let dev = json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:gw-01"});
    let asn1 = ext_node("0x2", "asn:64512", "ASN", Some(64512));
    let asn2 = ext_node("0x3", "asn:64513", "ASN", Some(64513));
    let mut keep_edge = topo_edge("0x10", "EGRESSES_TO", dev.clone(), asn1.clone());
    keep_edge["topo.ingestor"] = json!(EGRESS_STITCH_INGESTOR);
    keep_edge["topo.link_key"] = json!("EGRESSES_TO|sr:gw-01|asn:64512||");
    keep_edge["topo.last_seen"] = json!("2026-11-25T00:00:00Z");

    let mut drop_edge = topo_edge("0x11", "EGRESSES_TO", dev.clone(), asn2.clone());
    drop_edge["topo.ingestor"] = json!(EGRESS_STITCH_INGESTOR);
    drop_edge["topo.link_key"] = json!("EGRESSES_TO|sr:gw-01|asn:64513||");
    drop_edge["topo.last_seen"] = json!("2026-11-25T00:00:00Z");

    let (client, shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![dev, asn1, asn2],
        edges: vec![keep_edge, drop_edge],
        ..Default::default()
    })
    .await;

    let pruned = client
        .prune_stale_external("2026-11-25T06:00:00Z")
        .await
        .expect("prune");
    assert_eq!(pruned, 0);

    let removed = client
        .reconcile_egress_edges(
            &["sr:gw-01".to_string()],
            &["EGRESSES_TO|sr:gw-01|asn:64512||".to_string()],
        )
        .await
        .expect("reconcile");
    assert_eq!(removed, 1);

    let remaining: Vec<String> = shared
        .lock()
        .expect("lock")
        .edges
        .iter()
        .filter_map(|e| e["topo.link_key"].as_str().map(ToString::to_string))
        .collect();
    assert_eq!(remaining, vec!["EGRESSES_TO|sr:gw-01|asn:64512||"]);

    let _ = ExternalSnapshotWrite {
        generated_at: "2026-11-25T00:00:00Z".to_string(),
        ttl_secs: 900,
        discard_when_expired: false,
        nodes: vec![ExternalNodeWrite {
            id: "asn:64512".to_string(),
            kind: ExternalNodeKind::Asn,
            asn: Some(64_512),
            label: None,
            region: None,
            ip: None,
            rpki_state: None,
            rtbh_active: None,
            max_length: None,
            irr_status: None,
            metro: None,
            iata: None,
            country_code: None,
            outage_state: None,
            port_speed_mbps: None,
            ingestor: Some(EGRESS_STITCH_INGESTOR.to_string()),
            last_seen: "2026-11-25T00:00:00Z".to_string(),
            expires_at: None,
        }],
        edges: vec![ExternalEdgeWrite {
            src_id: "sr:gw-01".to_string(),
            dst_id: "asn:64512".to_string(),
            kind: ExternalEdgeKind::EgressesTo,
            border_asn: Some(64_512),
            as_boundary_confidence: None,
            avg_rtt_us: None,
            loss_pct: None,
            port_speed_mbps: Some(10_000),
            if_name: Some("eth0".to_string()),
            if_index: Some(1),
            egress_source: Some("manual".to_string()),
            egress_primary: Some(true),
            ingestor: Some(EGRESS_STITCH_INGESTOR.to_string()),
            last_seen: "2026-11-25T00:00:00Z".to_string(),
            ttl_secs: None,
            expires_at: None,
        }],
    };
    task.abort();
}

#[tokio::test]
async fn customer_cone_prefix_attached_multihomed_device_does_not_leak_secondary_isp() {
    let asn174 = ext_node("0x1", "asn:174", "ASN", Some(174));
    let asn64512 = ext_node("0x2", "asn:64512", "ASN", Some(64512));
    let asn64599 = ext_node("0x3", "asn:64599", "ASN", Some(64599));
    let saas_cust = ext_node("0x4", "saas:64512-cust", "SaasTarget", None);
    let saas_other = ext_node("0x5", "saas:other-isp", "SaasTarget", None);
    let pfx = json!({
        "uid": "0x6",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "198.51.100.0/24",
        "prefix.asn": 64512
    });
    let dev_prefix = json!({
        "uid": "0x7",
        "dgraph.type": ["Device"],
        "device.id": "sr:gw-via-prefix"
    });
    let dev_egress = json!({
        "uid": "0x8",
        "dgraph.type": ["Device"],
        "device.id": "sr:gw-via-egress"
    });

    let edges = vec![
        topo_edge("0x10", "AS_REL_PROVIDER", asn174, asn64512.clone()),
        topo_edge("0x11", "AS_REL_PROVIDER", asn64512.clone(), saas_cust),
        topo_edge("0x12", "EGRESSES_TO", dev_egress.clone(), asn64512.clone()),
        topo_edge("0x13", "EGRESSES_TO", dev_prefix.clone(), asn64599.clone()),
        topo_edge("0x14", "EGRESSES_TO", dev_egress, asn64599.clone()),
        topo_edge("0x15", "AS_REL_PROVIDER", asn64599.clone(), saas_other),
    ];

    let prefix_links = vec![json!({
        "uid": "0x6",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "198.51.100.0/24",
        "prefix.asn": 64512,
        "~iface.prefixes": [{"~device.interfaces": [dev_prefix]}]
    })];

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![asn64512, asn64599, pfx],
        edges,
        prefix_links,
        ..Default::default()
    })
    .await;

    let cone = client
        .query_customer_cone("asn:64512", 4, 50)
        .await
        .expect("customer cone");

    let dev_ids: Vec<&str> = cone
        .impacted_devices
        .iter()
        .map(|d| d.id.as_str())
        .collect();
    assert!(dev_ids.contains(&"sr:gw-via-prefix"));
    assert!(dev_ids.contains(&"sr:gw-via-egress"));

    let saas_ids: Vec<&str> = cone.saas_targets.iter().map(|t| t.id.as_str()).collect();
    assert_eq!(saas_ids, vec!["saas:64512-cust"]);

    assert!(
        cone.customer_asns.is_empty(),
        "unexpected customer ASNs leaked: {:?}",
        cone.customer_asns
    );
    assert!(
        cone.edges.iter().all(|e| e.dst_id != "asn:64599"
            && e.src_id != "asn:64599"
            && e.dst_id != "saas:other-isp"),
        "unexpected secondary ISP edges leaked: {:?}",
        cone.edges
    );

    task.abort();
}

#[tokio::test]
async fn shared_fate_spofs_asn_falls_back_to_min_incident_edge_port_speed_mbps() {
    let dev = json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:gw-01"});
    let asn = ext_node("0x2", "asn:64512", "ASN", Some(64512));
    let saas1 = ext_node("0x3", "saas:1", "SaasTarget", None);
    let saas2 = ext_node("0x4", "saas:2", "SaasTarget", None);

    let mut egress_10g = topo_edge("0x10", "EGRESSES_TO", dev, asn.clone());
    egress_10g["topo.port_speed_mbps"] = json!(10_000);

    let mut provider_100g = topo_edge("0x11", "AS_REL_PROVIDER", asn.clone(), saas1);
    provider_100g["topo.port_speed_mbps"] = json!(100_000);

    let mut provider_25g = topo_edge("0x12", "AS_REL_PROVIDER", asn, saas2);
    provider_25g["topo.port_speed_mbps"] = json!(25_000);

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        edges: vec![egress_10g, provider_100g, provider_25g],
        ..Default::default()
    })
    .await;

    let spofs = client.query_shared_fate_spofs(2, 10).await.expect("spofs");
    let asn_spof = spofs
        .iter()
        .find(|s| s.id == "asn:64512")
        .expect("asn spof");
    assert_eq!(asn_spof.port_speed_mbps, Some(10_000));
    assert_eq!(asn_spof.devices, vec!["sr:gw-01"]);

    task.abort();
}

#[tokio::test]
async fn egress_topology_ignores_external_border_handoffs_before_device_egresses_to() {
    let tr1 = ext_node("0x10", "transit:192.0.2.1", "TransitRouter", Some(64_500));
    let tr2 = ext_node("0x11", "transit:192.0.2.2", "TransitRouter", Some(64_501));
    let tr3 = ext_node("0x12", "transit:192.0.2.3", "TransitRouter", Some(64_502));
    let tr4 = ext_node("0x13", "transit:192.0.2.4", "TransitRouter", Some(64_503));
    let dev = json!({
        "uid": "0x1",
        "dgraph.type": ["Device"],
        "device.id": "sr:gw-01",
        "device.hostname": "edge-gw-01"
    });
    let asn = ext_node("0x2", "asn:64512", "ASN", Some(64_512));

    let mut egress = topo_edge("0x30", "EGRESSES_TO", dev, asn);
    egress["topo.egress_source"] = json!("manual");
    egress["topo.port_speed_mbps"] = json!(1_000);

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        edges: vec![
            topo_edge("0x20", "BORDER_HANDOFF", tr1.clone(), tr2.clone()),
            topo_edge("0x21", "BORDER_HANDOFF", tr2.clone(), tr3.clone()),
            topo_edge("0x22", "BORDER_HANDOFF", tr3.clone(), tr4.clone()),
            topo_edge("0x23", "BORDER_HANDOFF", tr1, tr3),
            egress,
        ],
        ..Default::default()
    })
    .await;

    let res = client
        .query_egress_topology(4, 3)
        .await
        .expect("egress topology");

    assert!(!res.truncated);
    assert_eq!(res.egress_devices.len(), 1);
    assert_eq!(res.egress_devices[0].id, "sr:gw-01");
    assert_eq!(res.egress_devices[0].egress_source, "manual");
    assert_eq!(res.egress_devices[0].port_speed_mbps, Some(1_000));
    assert_eq!(res.edges.len(), 1);
    assert_eq!(res.edges[0].kind, "EGRESSES_TO");

    task.abort();
}

#[tokio::test]
async fn egress_topology_returns_only_direct_upstream_asns_and_excludes_non_projected_kinds() {
    let dev = json!({
        "uid": "0x1",
        "dgraph.type": ["Device"],
        "device.id": "sr:edge-gw",
        "device.hostname": "edge-gw.example.net"
    });
    let asn64501 = ext_node("0x2", "asn:64501", "ASN", Some(64_501));
    let asn64502 = ext_node("0x3", "asn:64502", "ASN", Some(64_502));
    let asn64503 = ext_node("0x4", "asn:64503", "ASN", Some(64_503));
    let asn64520 = ext_node("0x5", "asn:64520", "ASN", Some(64_520));
    let ixp = ext_node("0x7", "ixp:14", "IXP", None);
    let saas = ext_node("0x8", "saas:app-1", "SaasTarget", None);
    let vantage = ext_node("0x9", "vantage:probe-1", "Vantage", None);

    let (client, _shared, task) = start_mock(MockExternalDgraph {
        edges: vec![
            topo_edge("0x10", "EGRESSES_TO", dev.clone(), asn64501.clone()),
            topo_edge("0x11", "EGRESSES_TO", dev, vantage),
            topo_edge(
                "0x12",
                "AS_REL_PROVIDER",
                asn64502.clone(),
                asn64501.clone(),
            ),
            topo_edge("0x13", "AS_REL_PROVIDER", asn64503, asn64502.clone()),
            topo_edge("0x14", "AS_REL_PEER", asn64520, asn64501),
            topo_edge("0x15", "IXP_MEMBER", asn64502.clone(), ixp),
            topo_edge("0x16", "ANYCAST_SERVES", asn64502, saas),
        ],
        ..Default::default()
    })
    .await;

    let res = client
        .query_egress_topology(4, 50)
        .await
        .expect("egress topology");

    let ext_ids: BTreeSet<&str> = res.external_nodes.iter().map(|n| n.id.as_str()).collect();
    assert_eq!(ext_ids, BTreeSet::from(["asn:64501"]));
    assert_eq!(res.edges.len(), 1);
    assert_eq!(res.edges[0].kind, "EGRESSES_TO");
    assert_eq!(res.edges[0].dst_id, "asn:64501");

    task.abort();
}

#[tokio::test]
async fn scan_and_delete_external_prune_items_paginates_and_detaches_prefixes() {
    let dev = json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:edge-01"});
    let asn_keep = ext_node("0x2", "asn:64500", "ASN", Some(64_500));
    let asn_drop = ext_node("0x3", "asn:64599", "ASN", Some(64_599));
    let vantage = ext_node("0x4", "vantage:probe-01", "Vantage", None);
    let pfx_drop = json!({
        "uid": "0x5",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "198.51.100.0/24",
        "prefix.asn": 64_599
    });
    let pfx_internal = json!({
        "uid": "0x6",
        "dgraph.type": ["Prefix"],
        "prefix.cidr": "10.0.0.0/24",
        "prefix.family": "ipv4"
    });
    let pfx_link = json!({
        "uid": "0x5",
        "prefix.cidr": "198.51.100.0/24",
        "~iface.prefixes": [{"uid": "0x20"}]
    });
    let pfx_internal_link = json!({
        "uid": "0x6",
        "prefix.cidr": "10.0.0.0/24",
        "~iface.prefixes": [{"uid": "0x20"}]
    });
    let edge_keep = topo_edge("0x10", "EGRESSES_TO", dev, asn_keep.clone());
    let edge_drop = topo_edge(
        "0x11",
        "AS_REL_PROVIDER",
        asn_drop.clone(),
        asn_keep.clone(),
    );
    let edge_canon = topo_edge(
        "0x12",
        "CANONICAL_TOPOLOGY",
        asn_keep.clone(),
        asn_drop.clone(),
    );

    let (client, shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![asn_keep, asn_drop, vantage, pfx_drop, pfx_internal],
        edges: vec![edge_keep, edge_drop, edge_canon],
        prefix_links: vec![pfx_link, pfx_internal_link],
        ..Default::default()
    })
    .await;

    // 1. Scan external edges with pagination (page_size = 1); internal CANONICAL_TOPOLOGY is skipped.
    let page1 = client
        .scan_external_prune_page(ExternalPrunePhase::ExternalEdges, 0, 1)
        .await
        .expect("edge page 1");
    assert_eq!(page1.items.len(), 1);
    assert_eq!(page1.items[0].uid, "0x10");
    assert_eq!(page1.items[0].src_is_internal, Some(true));
    assert!(page1.has_more);

    let page2 = client
        .scan_external_prune_page(ExternalPrunePhase::ExternalEdges, page1.next_after_uid, 2)
        .await
        .expect("edge page 2");
    assert_eq!(page2.items.len(), 1);
    assert_eq!(page2.items[0].uid, "0x11");
    assert_eq!(page2.items[0].kind.as_deref(), Some("AS_REL_PROVIDER"));
    assert!(!page2.has_more);

    // 2. Scan prefixes and verify attached interface UIDs are reported.
    let pfx_page = client
        .scan_external_prune_page(ExternalPrunePhase::Prefixes, 0, 10)
        .await
        .expect("prefix page");
    assert_eq!(pfx_page.items.len(), 1);
    assert_eq!(
        pfx_page.items[0].entity_id.as_deref(),
        Some("198.51.100.0/24")
    );
    assert_eq!(pfx_page.items[0].attached_iface_uids, vec!["0x20"]);

    // 3. Delete out-of-set prefix and verify iface.prefixes detach + prefix delete emitted together,
    // while a mapper-written internal prefix is ignored even if passed directly.
    let deleted_pfx = client
        .delete_external_prune_items(
            ExternalPrunePhase::Prefixes,
            &["0x5".to_string(), "0x6".to_string()],
        )
        .await
        .expect("delete prefix");
    assert_eq!(deleted_pfx, 1);

    let deleted_nodes = client
        .delete_external_prune_items(
            ExternalPrunePhase::ExternalNodes,
            &["0x3".to_string(), "0x4".to_string()],
        )
        .await
        .expect("delete nodes");
    assert_eq!(deleted_nodes, 2);

    // 4. Reject invalid UIDs without mutating Dgraph.
    assert!(
        client
            .delete_external_prune_items(
                ExternalPrunePhase::ExternalNodes,
                &["not-a-uid".to_string()]
            )
            .await
            .is_err()
    );

    let guard = shared.lock().expect("lock");
    assert!(
        guard
            .deletes
            .iter()
            .any(|d| d["uid"] == "0x20" && d["iface.prefixes"][0]["uid"] == "0x5"),
        "prefix delete must detach iface.prefixes first: {:?}",
        guard.deletes
    );
    assert!(
        guard.edges.iter().any(|e| e["uid"] == "0x12"),
        "internal CANONICAL_TOPOLOGY edge must never be deleted"
    );
    assert!(
        guard.nodes.iter().any(|n| n["uid"] == "0x6"),
        "mapper-written internal prefix node must never be deleted"
    );
    assert!(
        guard.prefix_links.iter().any(|p| p["uid"] == "0x6"),
        "mapper-written internal prefix attachment must never be detached"
    );

    task.abort();
}

/// A Horizon snapshot shard as `ExternalProjection` normalizes it: every
/// entity's lease is `generated_at + ttl`. The shard itself is stamped now so
/// it is still current when written; its entities carry the given times.
fn horizon_shard(
    generated_at: &str,
    expires_at: &str,
    asn_label: &str,
    rtt_us: i64,
) -> ExternalSnapshotWrite {
    let node = |id: &str, kind: ExternalNodeKind| ExternalNodeWrite {
        id: id.to_string(),
        kind,
        asn: Some(64_500),
        label: Some(format!("{id} label")),
        region: Some("region-a".to_string()),
        ip: Some("192.0.2.1".to_string()),
        rpki_state: Some("valid".to_string()),
        rtbh_active: Some(false),
        max_length: Some(24),
        irr_status: Some("registered".to_string()),
        metro: Some("metro-a".to_string()),
        iata: Some("AAA".to_string()),
        country_code: Some("ZZ".to_string()),
        outage_state: Some("healthy".to_string()),
        port_speed_mbps: Some(10_000),
        ingestor: None,
        last_seen: generated_at.to_string(),
        expires_at: Some(expires_at.to_string()),
    };
    let mut asn = node("asn:64500", ExternalNodeKind::Asn);
    asn.label = Some(asn_label.to_string());
    let edge = |src: &str, dst: &str, kind: ExternalEdgeKind| ExternalEdgeWrite {
        src_id: src.to_string(),
        dst_id: dst.to_string(),
        kind,
        border_asn: Some(64_500),
        as_boundary_confidence: Some(0.5),
        avg_rtt_us: Some(rtt_us),
        loss_pct: Some(0.0),
        port_speed_mbps: Some(10_000),
        if_name: Some("eth0".to_string()),
        if_index: Some(3),
        egress_source: Some("manual".to_string()),
        egress_primary: Some(true),
        ingestor: None,
        last_seen: generated_at.to_string(),
        ttl_secs: Some(900),
        expires_at: Some(expires_at.to_string()),
    };
    ExternalSnapshotWrite {
        generated_at: chrono::Utc::now().to_rfc3339(),
        ttl_secs: 900,
        discard_when_expired: true,
        nodes: vec![
            asn,
            node("transit:192.0.2.1", ExternalNodeKind::TransitRouter),
            node("198.51.100.0/24", ExternalNodeKind::Prefix),
        ],
        edges: vec![
            edge(
                "transit:192.0.2.1",
                "asn:64500",
                ExternalEdgeKind::BorderHandoff,
            ),
            edge("sr:gw-01", "asn:64500", ExternalEdgeKind::EgressesTo),
            edge(
                "transit:192.0.2.1",
                "asn:64511",
                ExternalEdgeKind::BorderHandoff,
            ),
        ],
    }
}

async fn start_with_gateway() -> (
    TopologyClient,
    Arc<Mutex<MockExternalDgraph>>,
    JoinHandle<()>,
) {
    start_mock(MockExternalDgraph {
        nodes: vec![json!({"uid": "0x1", "dgraph.type": ["Device"], "device.id": "sr:gw-01"})],
        ..Default::default()
    })
    .await
}

/// Takes the `set_json` objects recorded since the last call, keyed by the
/// identity of the entity each one wrote.
fn take_sets(shared: &Arc<Mutex<MockExternalDgraph>>) -> Vec<Value> {
    std::mem::take(&mut shared.lock().expect("lock").sets)
}

fn keys(obj: &Value) -> BTreeSet<&str> {
    obj.as_object()
        .expect("object")
        .keys()
        .map(String::as_str)
        .collect()
}

fn stored<'a>(guard: &'a MockExternalDgraph, pred: &str, id: &str) -> &'a Value {
    guard
        .nodes
        .iter()
        .chain(&guard.edges)
        .find(|e| e[pred] == id)
        .expect("stored entity")
}

#[tokio::test]
async fn reasserting_external_snapshot_writes_only_new_entities_and_changed_predicates() {
    let (client, shared, task) = start_with_gateway().await;

    let created = client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:00:00Z",
            "2026-11-25T00:15:00Z",
            "AS64500",
            1_000,
        ))
        .await
        .expect("create");
    assert_eq!(created.edges_skipped, 1);
    let creates = take_sets(&shared);
    assert_eq!(creates.len(), 5);
    {
        let guard = shared.lock().expect("lock");
        let asn = stored(&guard, "ext.id", "asn:64500");
        assert_eq!(asn["dgraph.type"], json!(["ASN"]));
        assert_eq!(asn["ext.kind"], "ASN");
        assert_eq!(asn["ext.ingestor"], "horizon_topology_v1");
        assert_eq!(asn["ext.stale"], false);
        assert_eq!(asn["ext.label"], "AS64500");
        assert_eq!(asn["ext.last_seen"], "2026-11-25T00:00:00Z");
        // The stored lease carries one full TTL of refresh slack.
        assert_eq!(asn["ext.expires_at"], "2026-11-25T00:30:00Z");
        let border = stored(
            &guard,
            "topo.link_key",
            "BORDER_HANDOFF|transit:192.0.2.1|asn:64500||",
        );
        assert_eq!(border["dgraph.type"], json!(["TopologyEdge"]));
        assert_eq!(border["topo.protocol"], "horizon");
        assert_eq!(border["topo.evidence_class"], "external");
        assert_eq!(border["topo.confidence_tier"], "observed");
        assert_eq!(border["topo.stale"], false);
        assert_eq!(border["topo.avg_rtt_us"], 1_000);
        assert_eq!(border["topo.src"].as_array().map(Vec::len), Some(1));
        assert_eq!(border["topo.expires_at"], "2026-11-25T00:30:00Z");
    }

    // The next shard a minute later asserts the same topology: one read per
    // chunk, no mutation at all.
    let queries_before = shared.lock().expect("lock").queries.len();
    let unchanged = client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:01:00Z",
            "2026-11-25T00:16:00Z",
            "AS64500",
            1_000,
        ))
        .await
        .expect("reassert");
    assert_eq!(unchanged.edges_skipped, 1);
    assert_eq!(take_sets(&shared), Vec::<Value>::new());
    assert_eq!(
        shared.lock().expect("lock").queries.len() - queries_before,
        2
    );

    // A changed label and a changed RTT rewrite exactly those predicates.
    client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:02:00Z",
            "2026-11-25T00:17:00Z",
            "AS64500 renamed",
            2_000,
        ))
        .await
        .expect("change");
    let sets = take_sets(&shared);
    let written: Vec<BTreeSet<&str>> = sets.iter().map(keys).collect();
    assert_eq!(
        written,
        vec![
            BTreeSet::from(["uid", "ext.label"]),
            BTreeSet::from(["uid", "topo.avg_rtt_us"]),
            BTreeSet::from(["uid", "topo.avg_rtt_us"]),
        ]
    );
    assert_eq!(sets[0]["ext.label"], "AS64500 renamed");
    task.abort();
}

#[tokio::test]
async fn external_lease_refreshes_only_once_due_and_never_moves_back() {
    let (client, shared, task) = start_with_gateway().await;
    let shard = |at: &str, exp: &str| horizon_shard(at, exp, "AS64500", 1_000);
    client
        .upsert_external_topology(&shard("2026-11-25T00:00:00Z", "2026-11-25T00:15:00Z"))
        .await
        .expect("create");
    take_sets(&shared);

    // An older shard delivered late moves nothing backwards.
    client
        .upsert_external_topology(&shard("2026-11-24T23:55:00Z", "2026-11-25T00:10:00Z"))
        .await
        .expect("late shard");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // Once a shard's own expiry reaches the stored lease, only the lease is
    // rewritten, again padded by the slack.
    client
        .upsert_external_topology(&shard("2026-11-25T00:15:00Z", "2026-11-25T00:30:00Z"))
        .await
        .expect("refresh");
    let sets = take_sets(&shared);
    assert_eq!(sets.len(), 5);
    for set in &sets {
        let lease: BTreeSet<&str> = keys(set)
            .into_iter()
            .filter(|k| *k != "uid")
            .map(|k| k.rsplit('.').next().expect("suffix"))
            .collect();
        assert_eq!(lease, BTreeSet::from(["expires_at", "last_seen"]), "{set}");
    }
    let guard = shared.lock().expect("lock");
    let asn = stored(&guard, "ext.id", "asn:64500");
    assert_eq!(asn["ext.expires_at"], "2026-11-25T00:45:00Z");
    assert_eq!(asn["ext.last_seen"], "2026-11-25T00:15:00Z");
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn snapshot_without_expires_at_refreshes_last_seen_before_default_ttl_prune() {
    let (client, shared, task) = start_with_gateway().await;
    let shard_without_expiry = |at: &str, ttl_secs: u64| {
        let mut shard = horizon_shard(at, at, "AS64500", 1_000);
        shard.ttl_secs = ttl_secs;
        for node in &mut shard.nodes {
            node.expires_at = None;
        }
        for edge in &mut shard.edges {
            edge.expires_at = None;
            edge.ttl_secs = None;
        }
        shard
    };

    client
        .upsert_external_topology(&shard_without_expiry("2026-11-25T00:00:00Z", 900))
        .await
        .expect("create");
    take_sets(&shared);

    let last_seen_only = |sets: &[Value]| {
        assert_eq!(sets.len(), 5);
        for set in sets {
            let lease: BTreeSet<&str> = keys(set)
                .into_iter()
                .filter(|k| *k != "uid")
                .map(|k| k.rsplit('.').next().expect("suffix"))
                .collect();
            assert_eq!(lease, BTreeSet::from(["last_seen"]), "{set}");
        }
    };

    // Inside the fallback refresh interval (< 300s), reassertion sends no write.
    client
        .upsert_external_topology(&shard_without_expiry("2026-11-25T00:04:00Z", 900))
        .await
        .expect("within refresh interval");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // At 300s (well before the 900s fallback prune cutoff), last_seen is rewritten.
    client
        .upsert_external_topology(&shard_without_expiry("2026-11-25T00:05:00Z", 900))
        .await
        .expect("fallback refresh");
    last_seen_only(&take_sets(&shared));

    // Prune after DEFAULT_EXTERNAL_TTL_SECS from T0 preserves the refreshed entities.
    let pruned = client
        .prune_stale_external("2026-11-25T00:15:01Z")
        .await
        .expect("prune after 900s");
    assert_eq!(pruned, 0);
    take_sets(&shared);

    // Even with a larger snapshot TTL (3600s), absence of expires_at still refreshes
    // before the 900s fallback prune window expires.
    client
        .upsert_external_topology(&shard_without_expiry("2026-11-25T00:10:00Z", 3_600))
        .await
        .expect("fallback refresh with large ttl");
    last_seen_only(&take_sets(&shared));

    let pruned_later = client
        .prune_stale_external("2026-11-25T00:20:01Z")
        .await
        .expect("prune after second 900s window");
    assert_eq!(pruned_later, 0);

    let guard = shared.lock().expect("lock");
    let asn = stored(&guard, "ext.id", "asn:64500");
    assert_eq!(asn["ext.last_seen"], "2026-11-25T00:10:00Z");
    assert!(asn.get("ext.expires_at").is_none());
    let border = stored(
        &guard,
        "topo.link_key",
        "BORDER_HANDOFF|transit:192.0.2.1|asn:64500||",
    );
    assert_eq!(border["topo.last_seen"], "2026-11-25T00:10:00Z");
    assert!(border.get("topo.expires_at").is_none());
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn volatile_edge_rtt_jitter_is_suppressed_until_material_or_lease_due() {
    let (client, shared, task) = start_with_gateway().await;
    client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:00:00Z",
            "2026-11-25T00:15:00Z",
            "AS64500",
            25_000,
        ))
        .await
        .expect("create");
    take_sets(&shared);

    // Routine microsecond jitter (< 1ms and < 10%) between lease refreshes
    // sends no mutation at all.
    client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:01:00Z",
            "2026-11-25T00:16:00Z",
            "AS64500",
            25_400,
        ))
        .await
        .expect("small rtt jitter");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // A material RTT spike (>= 1ms and >= 10%) writes immediately.
    client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:02:00Z",
            "2026-11-25T00:17:00Z",
            "AS64500",
            30_000,
        ))
        .await
        .expect("material rtt jump");
    let spike_sets = take_sets(&shared);
    assert_eq!(spike_sets.len(), 2);
    for set in &spike_sets {
        assert_eq!(keys(set), BTreeSet::from(["uid", "topo.avg_rtt_us"]));
        assert_eq!(set["topo.avg_rtt_us"], 30_000);
    }

    // Once the lease is due, even sub-threshold RTT drift flushes alongside
    // the lease refresh so stored telemetry stays current.
    client
        .upsert_external_topology(&horizon_shard(
            "2026-11-25T00:15:00Z",
            "2026-11-25T00:30:00Z",
            "AS64500",
            30_250,
        ))
        .await
        .expect("due lease flush");
    let lease_sets = take_sets(&shared);
    assert_eq!(lease_sets.len(), 5);
    let guard = shared.lock().expect("lock");
    let border = stored(
        &guard,
        "topo.link_key",
        "BORDER_HANDOFF|transit:192.0.2.1|asn:64500||",
    );
    assert_eq!(border["topo.avg_rtt_us"], 30_250);
    assert_eq!(border["topo.expires_at"], "2026-11-25T00:45:00Z");
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn volatile_edge_deadband_enforces_combined_rtt_thresholds_loss_pct_and_zero_transitions() {
    let (client, shared, task) = start_with_gateway().await;
    let shard_with_metrics = |at: &str, exp: &str, rtt_us: i64, loss_pct: f64| {
        let mut shard = horizon_shard(at, exp, "AS64500", rtt_us);
        for edge in &mut shard.edges {
            edge.loss_pct = Some(loss_pct);
        }
        shard
    };

    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:00:00Z",
            "2026-11-25T00:15:00Z",
            25_000,
            2.0,
        ))
        .await
        .expect("create");
    take_sets(&shared);

    // RTT diff >= 1ms (1_500us) but < 10% (6%) stays suppressed.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:01:00Z",
            "2026-11-25T00:16:00Z",
            26_500,
            2.0,
        ))
        .await
        .expect("rtt above abs but below rel");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // Material drop to 2_000us writes immediately.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:02:00Z",
            "2026-11-25T00:17:00Z",
            2_000,
            2.0,
        ))
        .await
        .expect("material rtt drop");
    let drop_sets = take_sets(&shared);
    assert_eq!(drop_sets.len(), 2);
    for set in &drop_sets {
        assert_eq!(keys(set), BTreeSet::from(["uid", "topo.avg_rtt_us"]));
        assert_eq!(set["topo.avg_rtt_us"], 2_000);
    }

    // RTT diff >= 10% (25%) but < 1ms (500us) stays suppressed.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:03:00Z",
            "2026-11-25T00:18:00Z",
            2_500,
            2.0,
        ))
        .await
        .expect("rtt above rel but below abs");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // Zero transitions on RTT always write, even below 1ms.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:04:00Z",
            "2026-11-25T00:19:00Z",
            0,
            2.0,
        ))
        .await
        .expect("rtt to zero");
    assert_eq!(take_sets(&shared).len(), 2);

    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:05:00Z",
            "2026-11-25T00:20:00Z",
            100,
            2.0,
        ))
        .await
        .expect("rtt from zero");
    let from_zero_sets = take_sets(&shared);
    assert_eq!(from_zero_sets.len(), 2);
    for set in &from_zero_sets {
        assert_eq!(keys(set), BTreeSet::from(["uid", "topo.avg_rtt_us"]));
        assert_eq!(set["topo.avg_rtt_us"], 100);
    }

    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:06:00Z",
            "2026-11-25T00:21:00Z",
            0,
            2.0,
        ))
        .await
        .expect("small rtt back to zero");
    assert_eq!(take_sets(&shared).len(), 2);

    // Loss jitter < 0.5 percentage points is suppressed.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:07:00Z",
            "2026-11-25T00:22:00Z",
            0,
            2.4,
        ))
        .await
        .expect("small loss jitter");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    // Material loss shift >= 0.5 percentage points writes immediately.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:08:00Z",
            "2026-11-25T00:23:00Z",
            0,
            2.6,
        ))
        .await
        .expect("material loss jump");
    let loss_sets = take_sets(&shared);
    assert_eq!(loss_sets.len(), 2);
    for set in &loss_sets {
        assert_eq!(keys(set), BTreeSet::from(["uid", "topo.loss_pct"]));
        assert_eq!(set["topo.loss_pct"], 2.6);
    }

    // Drop to 0.2% (material), then 0.2% -> 0.0% and 0.0% -> 0.1% zero
    // transitions write immediately.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:09:00Z",
            "2026-11-25T00:24:00Z",
            0,
            0.2,
        ))
        .await
        .expect("drop loss to 0.2");
    assert_eq!(take_sets(&shared).len(), 2);

    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:10:00Z",
            "2026-11-25T00:25:00Z",
            0,
            0.0,
        ))
        .await
        .expect("loss to zero");
    assert_eq!(take_sets(&shared).len(), 2);

    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:11:00Z",
            "2026-11-25T00:26:00Z",
            0,
            0.1,
        ))
        .await
        .expect("loss from zero");
    let loss_from_zero = take_sets(&shared);
    assert_eq!(loss_from_zero.len(), 2);
    for set in &loss_from_zero {
        assert_eq!(keys(set), BTreeSet::from(["uid", "topo.loss_pct"]));
        assert_eq!(set["topo.loss_pct"], 0.1);
    }

    // Sub-threshold loss drift (0.1% -> 0.3%) flushes when the lease becomes due.
    client
        .upsert_external_topology(&shard_with_metrics(
            "2026-11-25T00:15:00Z",
            "2026-11-25T00:30:00Z",
            0,
            0.3,
        ))
        .await
        .expect("due lease flushes sub-threshold loss");
    assert_eq!(take_sets(&shared).len(), 5);
    let guard = shared.lock().expect("lock");
    let border = stored(
        &guard,
        "topo.link_key",
        "BORDER_HANDOFF|transit:192.0.2.1|asn:64500||",
    );
    assert_eq!(border["topo.loss_pct"], 0.3);
    assert_eq!(border["topo.expires_at"], "2026-11-25T00:45:00Z");
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn external_upsert_batches_in_500_entity_chunks() {
    let (client, shared, task) = start_mock(MockExternalDgraph::default()).await;
    let make_nodes = |count: i64, offset: i64| -> Vec<ExternalNodeWrite> {
        (0..count)
            .map(|i| {
                let asn = 4_200_000_000i64 + offset + i;
                ExternalNodeWrite {
                    id: format!("asn:{asn}"),
                    kind: ExternalNodeKind::Asn,
                    asn: Some(asn),
                    label: Some(format!("AS{asn}")),
                    region: None,
                    ip: None,
                    rpki_state: None,
                    rtbh_active: None,
                    max_length: None,
                    irr_status: None,
                    metro: None,
                    iata: None,
                    country_code: None,
                    outage_state: None,
                    port_speed_mbps: None,
                    ingestor: None,
                    last_seen: "2026-11-25T00:00:00Z".to_string(),
                    expires_at: Some("2026-11-25T00:15:00Z".to_string()),
                }
            })
            .collect()
    };

    // Exactly 500 entities fit into 1 chunk (1 entity read + 1 commit write).
    let stats_500 = client
        .upsert_external_topology(&ExternalSnapshotWrite {
            generated_at: chrono::Utc::now().to_rfc3339(),
            ttl_secs: 900,
            discard_when_expired: true,
            nodes: make_nodes(500, 0),
            edges: Vec::new(),
        })
        .await
        .expect("upsert 500 nodes");
    assert_eq!(stats_500.nodes_upserted, 500);
    {
        let mut guard = shared.lock().expect("lock");
        let reads = guard.queries.iter().filter(|q| !q.is_empty()).count();
        let writes = guard.queries.iter().filter(|q| q.is_empty()).count();
        assert_eq!(reads, 1, "500 entities must be read in a single chunk");
        assert_eq!(writes, 1, "500 entities must commit in a single chunk");
        assert_eq!(guard.sets.len(), 500);
        guard.queries.clear();
        guard.sets.clear();
    }

    // 501 fresh entities split into 2 chunks (500 + 1).
    let stats_501 = client
        .upsert_external_topology(&ExternalSnapshotWrite {
            generated_at: chrono::Utc::now().to_rfc3339(),
            ttl_secs: 900,
            discard_when_expired: true,
            nodes: make_nodes(501, 1_000),
            edges: Vec::new(),
        })
        .await
        .expect("upsert 501 nodes");
    assert_eq!(stats_501.nodes_upserted, 501);
    {
        let guard = shared.lock().expect("lock");
        let reads = guard.queries.iter().filter(|q| !q.is_empty()).count();
        let writes = guard.queries.iter().filter(|q| q.is_empty()).count();
        assert_eq!(reads, 2, "501 entities must split into 2 read chunks");
        assert_eq!(writes, 2, "501 entities must commit in 2 write chunks");
        assert_eq!(guard.sets.len(), 501);
    }

    task.abort();
}

#[tokio::test]
async fn shard_past_its_ttl_is_acknowledged_without_reading_or_writing() {
    let (client, shared, task) = start_with_gateway().await;
    let mut shard = horizon_shard(
        "2026-11-25T00:00:00Z",
        "2026-11-25T00:15:00Z",
        "AS64500",
        1_000,
    );
    shard.generated_at = (chrono::Utc::now() - chrono::Duration::seconds(901)).to_rfc3339();

    let stats = client
        .upsert_external_topology(&shard)
        .await
        .expect("expired shard is acknowledged");
    assert_eq!(
        (
            stats.nodes_upserted,
            stats.edges_upserted,
            stats.edges_skipped
        ),
        (0, 0, 0)
    );
    let guard = shared.lock().expect("lock");
    assert_eq!(guard.queries, Vec::<String>::new());
    assert_eq!(guard.sets, Vec::<Value>::new());
    assert_eq!(guard.nodes.len(), 1);
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn shard_that_expires_while_its_chunk_is_read_submits_no_mutation() {
    let (client, shared, task) = start_with_gateway().await;
    shared.lock().expect("lock").latency = std::time::Duration::from_millis(1_500);
    let mut shard = horizon_shard(
        "2026-11-25T00:00:00Z",
        "2026-11-25T00:15:00Z",
        "AS64500",
        1_000,
    );
    // Valid when the first chunk is admitted, expired once its read returns.
    shard.ttl_secs = 1;

    let stats = client
        .upsert_external_topology(&shard)
        .await
        .expect("expired shard is acknowledged");
    assert_eq!(
        (
            stats.nodes_upserted,
            stats.edges_upserted,
            stats.edges_skipped
        ),
        (0, 0, 0)
    );
    let guard = shared.lock().expect("lock");
    assert_eq!(
        guard.queries.len(),
        1,
        "only the first chunk's read was sent"
    );
    assert_eq!(guard.sets, Vec::<Value>::new());
    assert!(guard.pending.is_empty(), "no mutation was submitted");
    assert_eq!(guard.nodes.len(), 1);
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn locally_generated_write_is_written_in_full_regardless_of_age() {
    let (client, shared, task) = start_with_gateway().await;
    let mut shard = horizon_shard(
        "2026-11-25T00:00:00Z",
        "2026-11-25T00:15:00Z",
        "AS64500",
        1_000,
    );
    shard.discard_when_expired = false;
    shard.generated_at = (chrono::Utc::now() - chrono::Duration::seconds(901)).to_rfc3339();

    let stats = client
        .upsert_external_topology(&shard)
        .await
        .expect("write");
    assert_eq!(
        (
            stats.nodes_upserted,
            stats.edges_upserted,
            stats.edges_skipped
        ),
        (3, 2, 1)
    );
    assert_eq!(take_sets(&shared).len(), 5);
    task.abort();
}

/// Sets every entity's observation time, keeping the shard's leases.
fn observed_at(mut shard: ExternalSnapshotWrite, at: &str) -> ExternalSnapshotWrite {
    for node in &mut shard.nodes {
        node.last_seen = at.to_string();
    }
    for edge in &mut shard.edges {
        edge.last_seen = at.to_string();
    }
    shard
}

#[tokio::test]
async fn due_lease_refresh_rewrites_last_seen_only_when_the_observation_advances() {
    let (client, shared, task) = start_with_gateway().await;
    let shard = |at: &str, exp: &str| horizon_shard(at, exp, "AS64500", 1_000);
    client
        .upsert_external_topology(&shard("2026-11-25T00:00:00Z", "2026-11-25T00:15:00Z"))
        .await
        .expect("create");
    take_sets(&shared);

    let expiry_only = |sets: &[Value]| {
        assert_eq!(sets.len(), 5);
        for set in sets {
            let lease: BTreeSet<&str> = keys(set)
                .into_iter()
                .filter(|k| *k != "uid")
                .map(|k| k.rsplit('.').next().expect("suffix"))
                .collect();
            assert_eq!(lease, BTreeSet::from(["expires_at"]), "{set}");
        }
    };

    // A shard generated later reasserts the unchanged observation; its lease
    // is due, so only the expiry moves.
    client
        .upsert_external_topology(&observed_at(
            shard("2026-11-25T00:15:00Z", "2026-11-25T00:30:00Z"),
            "2026-11-25T00:00:00Z",
        ))
        .await
        .expect("unchanged observation");
    expiry_only(&take_sets(&shared));

    // An older observation never replaces the stored one.
    client
        .upsert_external_topology(&observed_at(
            shard("2026-11-25T00:30:00Z", "2026-11-25T00:45:00Z"),
            "2026-11-24T23:59:00Z",
        ))
        .await
        .expect("older observation");
    expiry_only(&take_sets(&shared));

    let guard = shared.lock().expect("lock");
    let asn = stored(&guard, "ext.id", "asn:64500");
    assert_eq!(asn["ext.last_seen"], "2026-11-25T00:00:00Z");
    assert_eq!(asn["ext.expires_at"], "2026-11-25T01:00:00Z");
    let border = stored(
        &guard,
        "topo.link_key",
        "BORDER_HANDOFF|transit:192.0.2.1|asn:64500||",
    );
    assert_eq!(border["topo.last_seen"], "2026-11-25T00:00:00Z");
    assert_eq!(border["topo.expires_at"], "2026-11-25T01:00:00Z");
    drop(guard);
    task.abort();
}

#[tokio::test]
async fn status_patch_that_changes_nothing_sends_no_mutation() {
    let (client, shared, task) = start_mock(MockExternalDgraph {
        nodes: vec![json!({
            "uid": "0x2",
            "dgraph.type": ["ASN"],
            "ext.id": "asn:64501",
            "ext.stale": false,
            "ext.outage_state": "confirmed_outage",
            "ext.last_seen": "2026-11-25T00:00:00Z",
            "ext.expires_at": "2026-11-25T00:20:00Z"
        })],
        ..Default::default()
    })
    .await;
    let patch = |state: &str, at: &str, exp: &str| ExternalStatusPatch {
        entity_id: "asn:64501".to_string(),
        kind: None,
        outage_state: Some(state.to_string()),
        rpki_state: None,
        rtbh_active: None,
        last_seen: at.to_string(),
        expires_at: Some(exp.to_string()),
    };

    client
        .upsert_external_status(&patch(
            "confirmed_outage",
            "2026-11-25T00:01:00Z",
            "2026-11-25T00:16:00Z",
        ))
        .await
        .expect("unchanged patch");
    assert_eq!(take_sets(&shared), Vec::<Value>::new());

    client
        .upsert_external_status(&patch(
            "resolved",
            "2026-11-25T00:02:00Z",
            "2026-11-25T00:17:00Z",
        ))
        .await
        .expect("changed patch");
    let sets = take_sets(&shared);
    assert_eq!(
        sets,
        vec![json!({"uid": "0x2", "ext.outage_state": "resolved"})]
    );

    // A due lease with an unchanged observation time moves only the expiry.
    client
        .upsert_external_status(&patch(
            "resolved",
            "2026-11-25T00:00:00Z",
            "2026-11-25T00:20:00Z",
        ))
        .await
        .expect("due lease");
    assert_eq!(
        take_sets(&shared),
        vec![json!({"uid": "0x2", "ext.expires_at": "2026-11-25T00:40:00Z"})]
    );
    task.abort();
}
