mod support;

use srql::query::{QueryDirection, QueryRequest};
use support::{read_json, with_srql_harness};

type BodyValidator = Box<dyn Fn(&serde_json::Value) + Send + Sync>;

struct TestCase<'a> {
    query: &'a str,
    expected_count: usize,
    validator: Option<BodyValidator>,
}

#[tokio::test(flavor = "multi_thread")]
async fn comprehensive_queries_match_fixtures() {
    let test_cases = vec![
        TestCase {
            query: "in:anomaly_episodes device_uid:sample-counter detector:drift status:open peak_severity_id:4 time:last_1h",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let episode = &body["results"][0];
                assert_eq!(episode["episode_uid"], "step-example");
                assert_eq!(episode["severity_id"], 1);
                assert!(episode.get("last_payload").is_none());
            })),
        },
        TestCase {
            // Exact lookup includes old evidence, with a stable tie-break for simultaneous observations.
            query: "in:anomaly_transitions episode_uid:step-example",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let rows = &body["results"];
                assert_eq!(rows[0]["transition"], "update");
                assert_eq!(rows[1]["score"], 3.25);
                assert!(rows[1].get("evidence").is_none());
                assert!(rows[1].get("internal").is_none());
            })),
        },
        TestCase {
            query: "in:cpu device_id:sysmon-compat.example.com core_id:0 usage_percent:>70 time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["usage_percent"], 75.0);
                assert_eq!(row["frequency_hz"], 2000000000.0);
                assert_eq!(row["core_id"], 0);
            })),
        },
        TestCase {
            query: "in:memory device_id:sysmon-compat.example.com time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["usage_percent"], 25.0);
                assert_eq!(row["used_bytes"], 1024);
                assert_eq!(row["available_bytes"], 3072);
            })),
        },
        TestCase {
            query: "in:disk device_id:sysmon-compat.example.com mount_point:/data time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["mount_point"], "/data");
                assert_eq!(row["usage_percent"], 95.0);
                assert_eq!(row["available_bytes"], 100);
            })),
        },
        TestCase {
            query: "in:processes device_id:sysmon-compat.example.com name:worker pid:123 time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["cpu_usage"], 12.5);
                assert_eq!(row["memory_usage"], 4096);
                assert_eq!(row["status"], "running");
            })),
        },
        TestCase {
            query: "in:cpu device_id:sysmon-compat.example.com time:last_10m stats:avg(usage_percent)",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["avg_usage_percent"], 75.0)
            })),
        },
        TestCase {
            query: "in:memory device_id:sysmon-compat.example.com time:last_10m stats:avg(used_bytes) as average by device_id",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["average"].as_f64(), Some(1024.0))
            })),
        },
        TestCase {
            query: "in:processes device_id:sysmon-compat.example.com time:last_10m stats:avg(memory_usage) as average by device_id",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["average"].as_f64(), Some(4096.0))
            })),
        },
        TestCase {
            query: "in:gateways status:active",
            expected_count: 2,
            validator: None,
        },
        TestCase {
            query: "in:services service_type:ssh",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["service_name"], "ssh")
            })),
        },
        TestCase {
            query: "in:logs severity_text:ERROR",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["body"], "Connection failed")
            })),
        },
        TestCase {
            query: "in:logs time:last_10m sort:timestamp:desc",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["body"], "Application started");
            })),
        },
        TestCase {
            query: "in:logs device_id:\"device-alpha\" time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["body"], "Application started");
                assert_eq!(body["results"][0]["source_device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:logs source_ip:\"198.51.100.42\" time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["body"], "Application started");
                assert_eq!(body["results"][0]["source_ip"], "198.51.100.42");
            })),
        },
        TestCase {
            query: "in:events device_id:\"device-alpha\" class_uid:4001 time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["message"], "Device scoped event");
                assert_eq!(body["results"][0]["source_device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:otel_traces service.name:api-service",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["name"], "handle_request")
            })),
        },
        TestCase {
            query: "in:endpoint_packages device_id:device-alpha package_manager:dpkg name:nginx current:true sort:name:asc",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["name"], "nginx");
                assert_eq!(result["device_uid"], "device-alpha");
                assert_eq!(result["device_id"], "device-alpha");
                assert_eq!(result["package_manager"], "dpkg");
                assert_eq!(result["current"], true);
                assert_eq!(result["package_id"], "aaaaaaaa-1111-4111-8111-111111111111");
                assert_eq!(result["has_package"]["relation"], "HAS_PACKAGE");
                assert_eq!(result["has_package"]["device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:endpoint_package_catalog canonical_purl:pkg:deb/nginx@1.24.0-2ubuntu7 cpe:cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:* source_scope:host",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["name"], "nginx");
                assert_eq!(result["package_id"], "aaaaaaaa-1111-4111-8111-111111111111");
                assert_eq!(result["canonical_purl"], "pkg:deb/nginx@1.24.0-2ubuntu7");
                assert_eq!(result["source_scope"], "host");
            })),
        },
        TestCase {
            query: "in:security_findings class_uid:2002 device_id:device-alpha canonical_purl:pkg:deb/nginx@1.24.0-2ubuntu7 cpe:cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:* cve:CVE-2026-0001",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["class_uid"], 2002);
                assert_eq!(result["source_device_uid"], "device-alpha");
                assert_eq!(result["metadata"]["primary_domain"], "security");
                assert_eq!(
                    result["metadata"]["vulnerability_finding"]["package"]["purl_canonical"],
                    "pkg:deb/nginx@1.24.0-2ubuntu7"
                );
            })),
        },
        TestCase {
            query: "in:endpoint_packages rollup_stats:current_counts package_manager:dpkg name:nginx",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["rollup_type"], "current_counts");
                assert_eq!(result["name"], "nginx");
                assert_eq!(result["package_manager"], "dpkg");
                assert_eq!(result["host_count"], 1);
            })),
        },
        TestCase {
            query: "in:endpoint_packages rollup_stats:current_cpe_counts cpe:cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:*",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["rollup_type"], "current_cpe_counts");
                assert_eq!(result["cpe"], "cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:*");
                assert_eq!(result["host_count"], 1);
            })),
        },
        TestCase {
            query: "in:endpoint_packages time:last_2h rollup_stats:package_counts_hourly package_manager:dpkg name:nginx",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["rollup_type"], "package_counts_hourly");
                assert_eq!(result["name"], "nginx");
                assert_eq!(result["host_count"], 1);
                assert_eq!(result["sample_count"], 1);
            })),
        },
        TestCase {
            // The 10:00 bucket covers 10:00-11:00 and overlaps a window starting at
            // 10:30; the 09:00 and 12:00 buckets lie wholly outside it.
            query: "in:endpoint_packages time:[2026-01-05T10:30:00Z,2026-01-05T11:15:00Z] rollup_stats:package_counts_hourly name:overlap-probe",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let bucket = body["results"][0]["bucket"].as_str().unwrap_or_default();
                assert!(
                    bucket.starts_with("2026-01-05T10:00:00"),
                    "expected the overlapping 10:00 bucket, got {bucket}"
                );
            })),
        },
        TestCase {
            // Only the 10:05 bucket (10:05-10:10) overlaps 10:07:30-10:12:00.
            query: "in:services time:[2026-01-05T10:07:30Z,2026-01-05T10:12:00Z] rollup_stats:availability service_name:overlap-probe",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["total"], 1, "body: {body}");
            })),
        },
        TestCase {
            // Only the 10:05 bucket (10:05-10:10) overlaps 10:07:30-10:12:00.
            query: "in:traces time:[2026-01-05T10:07:30Z,2026-01-05T10:12:00Z] rollup_stats:summary service_name:overlap-probe",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["total"], 1, "body: {body}");
            })),
        },
        TestCase {
            // Only the 10:00 bucket (10:00-11:00) overlaps 10:30-11:15.
            query: "in:traces time:[2026-01-05T10:30:00Z,2026-01-05T11:15:00Z] rollup_stats:red service_name:overlap-probe",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["total"], 1, "body: {body}");
            })),
        },
        TestCase {
            query: "in:logs time:[2026-01-05T10:07:30Z,2026-01-05T10:12:00Z] rollup_stats:severity service_name:overlap-probe",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["total"], 1, "body: {body}");
            })),
        },
        TestCase {
            query: "in:endpoint_inventory_status device_id:device-alpha current:true freshness:fresh package_set_hash:sha256:current-package-set",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["agent_id"], "agent-1");
                assert_eq!(result["device_uid"], "device-alpha");
                assert_eq!(result["package_set_hash"], "sha256:current-package-set");
                assert_eq!(result["unchanged_scan_count"], 0);
                assert_eq!(result["freshness_verdict"], "fresh");
                assert_eq!(result["freshness"]["verdict"], "fresh");
            })),
        },
        TestCase {
            query: "in:cve_matches cve:CVE-2026-0001",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["device_uid"], "device-alpha");
                assert_eq!(result["package_name"], "nginx");
                assert_eq!(result["assessment"], "confirmed");
                assert_eq!(result["disposition"], "affected");
                assert_eq!(result["authority"], "Ubuntu");
                assert_eq!(result["freshness"], "fresh");
                assert_eq!(result["actionable"], true);
                assert_eq!(result["kev"], true);
                assert_eq!(result["epss_score"], 0.84);
            })),
        },
        TestCase {
            // With no lifecycle filter this is an audit/state-row count, not an
            // exposure count: confirmed, candidate, and resolved all contribute.
            query: "in:cve_matches stats:count() as n",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["n"], 3);
            })),
        },
        TestCase {
            query: "in:cve_matches status:active assessment:confirmed disposition:affected stats:count() as n",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["n"], 1);
            })),
        },
        TestCase {
            // last_seen_at is when an active assessment was last confirmed: the
            // device's latest evaluation when that is later than the row's last
            // change. Resolved rows keep their own time.
            query: "in:endpoint_vulnerability_assessments time:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["device_uid"], "device-alpha");
                assert_ne!(result["last_seen_at"], result["last_changed_at"]);
            })),
        },
        TestCase {
            query: "in:endpoint_vulnerability_assessments sort:last_seen:desc",
            expected_count: 3,
            validator: Some(Box::new(|body| {
                let devices = body["results"]
                    .as_array()
                    .expect("results")
                    .iter()
                    .map(|row| row["device_uid"].as_str().expect("device_uid"))
                    .collect::<Vec<_>>();
                assert_eq!(devices, ["device-alpha", "device-gamma", "device-beta"]);
                let beta = &body["results"][2];
                assert_ne!(beta["last_seen_at"], beta["last_changed_at"]);
                assert_eq!(beta["last_changed_at"], beta["resolved_at"]);
            })),
        },
        TestCase {
            // last_changed_at is the row's last write; resolving beta two days
            // ago is later than its last confirmation three days ago.
            query: "in:endpoint_vulnerability_assessments sort:last_changed:asc",
            expected_count: 3,
            validator: Some(Box::new(|body| {
                let devices = body["results"]
                    .as_array()
                    .expect("results")
                    .iter()
                    .map(|row| row["device_uid"].as_str().expect("device_uid"))
                    .collect::<Vec<_>>();
                assert_eq!(devices, ["device-beta", "device-gamma", "device-alpha"]);
            })),
        },
        TestCase {
            query: "in:endpoint_vulnerability_assessments status:resolved",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["device_uid"], "device-beta");
                assert_eq!(result["assessment"], "confirmed");
                assert_eq!(result["disposition"], "fixed");
                assert_eq!(result["actionable"], false);
            })),
        },
        TestCase {
            query: "in:package_vulnerabilities assessment:candidate freshness:unknown",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let result = &body["results"][0];
                assert_eq!(result["device_uid"], "device-gamma");
                assert_eq!(result["disposition"], "unknown");
                assert_eq!(result["actionable"], false);
            })),
        },
        TestCase {
            query: "in:endpoint_vulnerability_assessments authority_generation:7",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:endpoint_vulnerability_assessments authority_as_of:>2020-01-01T00:00:00Z",
            expected_count: 2,
            validator: None,
        },
        TestCase {
            query: "in:endpoint_vulnerability_assessments !authority_generation:999 !authority_as_of:1999-01-01T00:00:00Z",
            expected_count: 3,
            validator: None,
        },
        TestCase {
            // NULL historical refs are distinct from the excluded UUID and must survive NotEq.
            query: "in:endpoint_vulnerability_assessments !scan_ref:99999999-9999-4999-8999-999999999999",
            expected_count: 3,
            validator: None,
        },
        TestCase {
            query: "in:endpoint_packages cve:CVE-2026-0001 current:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["name"], "nginx");
                assert_eq!(body["results"][0]["device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:endpoint_packages kev:true current:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["name"], "nginx");
                assert_eq!(body["results"][0]["device_uid"], "device-alpha");
            })),
        },
        TestCase {
            query: "in:devices kev:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha");
            })),
        },
        TestCase {
            // Inventory spans both devices even though only alpha has a confirmed assessment.
            query: r#"in:packages cpe:"cpe:2.3:a:nginx:nginx:1.24.0:*:*:*:*:*:*:*" current:true"#,
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let mut packages: Vec<_> = body["results"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| {
                        (
                            row["device_uid"].as_str().unwrap(),
                            row["purl"].as_str().unwrap(),
                        )
                    })
                    .collect();
                packages.sort_unstable();
                assert_eq!(
                    packages,
                    vec![
                        ("device-alpha", "pkg:deb/nginx@1.24.0-2ubuntu7"),
                        ("device-gamma", "pkg:deb/nginx@1.24.0-2ubuntu7"),
                    ]
                );
            })),
        },
        // Device Query Tests
        TestCase {
            // device-delta is 8 days old, so last_7d should exclude it.
            // device-alpha (30m), device-beta (3h), device-gamma (2h) should be included.
            // include_inactive:true keeps inactive device-beta visible.
            query: "in:devices include_inactive:true time:last_7d",
            expected_count: 3,
            validator: None,
        },
        TestCase {
            // Only device-alpha (30m) is within the last hour.
            query: "in:devices time:last_1h",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            // Sort by last_seen desc. device-alpha (30m) > gamma (2h) > beta (3h) > delta (8d)
            query: "in:devices include_inactive:true sort:last_seen:desc",
            expected_count: 4,
            validator: Some(Box::new(|body| {
                let results = body["results"].as_array().unwrap();
                assert_eq!(results[0]["uid"], "device-alpha");
                assert_eq!(results[1]["uid"], "device-gamma");
                assert_eq!(results[2]["uid"], "device-beta");
                assert_eq!(results[3]["uid"], "device-delta");
            })),
        },
        TestCase {
            // Sort by last_seen asc. delta (8d) < beta (3h) < gamma (2h) < alpha (30m)
            query: "in:devices include_inactive:true sort:last_seen:asc",
            expected_count: 4,
            validator: Some(Box::new(|body| {
                let results = body["results"].as_array().unwrap();
                assert_eq!(results[0]["uid"], "device-delta");
                assert_eq!(results[1]["uid"], "device-beta");
                assert_eq!(results[2]["uid"], "device-gamma");
                assert_eq!(results[3]["uid"], "device-alpha");
            })),
        },
        TestCase {
            // Default order is the canonical availability rank, then IP: alpha and delta
            // (available, by IP), then gamma (unknown, though its last boolean is true).
            query: "in:devices",
            expected_count: 3,
            validator: Some(Box::new(|body| {
                let ids: Vec<&str> = body["results"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| row["uid"].as_str().unwrap())
                    .collect();
                assert_eq!(ids, vec!["device-alpha", "device-delta", "device-gamma"]);
            })),
        },
        TestCase {
            // Unknown is reported only through `availability`; the device keeps its last
            // decided boolean.
            query: "in:devices availability:unknown",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["uid"], "device-gamma");
                assert_eq!(row["availability"], "unknown");
                assert_eq!(row["is_available"], true);
            })),
        },
        TestCase {
            query: "in:devices availability:available sort:uid:asc",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let ids: Vec<&str> = body["results"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| row["uid"].as_str().unwrap())
                    .collect();
                assert_eq!(ids, vec!["device-alpha", "device-delta"]);
            })),
        },
        TestCase {
            // Reachable from one of its two probing agents.
            query: "in:devices agent_reachability:partial",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["uid"], "device-alpha");
                assert_eq!(row["agents_up"], 1);
                assert_eq!(row["agents_total"], 2);
            })),
        },
        TestCase {
            // Reached by an agent expected to be blocked; decided by its controller.
            query: "in:devices availability_policy:violation",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["uid"], "device-delta");
                assert_eq!(row["availability_source"], "wifi_map");
                assert_eq!(row["availability_class"], "managing_controller");
                assert_eq!(row["availability_conflict"], true);
            })),
        },
        TestCase {
            // is_available:true -> alpha, gamma, delta
            query: "in:devices is_available:true",
            expected_count: 3,
            validator: None,
        },
        TestCase {
            // is_available:false -> beta (inactive, so include_inactive is needed)
            query: "in:devices include_inactive:true is_available:false",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-beta")
            })),
        },
        TestCase {
            // is_active:false -> beta remains queryable but is out of service
            query: "in:devices is_active:false",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-beta");
                assert_eq!(body["results"][0]["is_active"], false);
            })),
        },
        TestCase {
            // device-retired (45m) is live but marked source_retired, so only
            // include_retired:true lists it beside alpha (30m).
            query: "in:devices include_retired:true time:last_1h",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let mut rows: Vec<_> = body["results"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|row| {
                        (
                            row["uid"].as_str().unwrap(),
                            row["source_retired_at"].is_string(),
                        )
                    })
                    .collect();
                rows.sort_unstable();
                assert_eq!(
                    rows,
                    vec![("device-alpha", false), ("device-retired", true)]
                );
            })),
        },
        TestCase {
            // A source_retired: filter replaces the default and selects the marked records.
            query: "in:devices source_retired:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-retired")
            })),
        },
        TestCase {
            // A count hides the marked record as well: alpha, gamma and delta are active.
            query: "in:devices stats:count() as total",
            expected_count: 1,
            validator: Some(Box::new(|body| assert_eq!(body["results"][0]["total"], 3))),
        },
        TestCase {
            query: "in:devices include_retired:true stats:count() as total",
            expected_count: 1,
            validator: Some(Box::new(|body| assert_eq!(body["results"][0]["total"], 4))),
        },
        TestCase {
            // Per-agent latest availability: agent-1 sees alpha and beta as reachable.
            query: "in:devices include_inactive:true available_from_agent:agent-1 sort:uid:asc",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let results = body["results"].as_array().unwrap();
                let ids: Vec<&str> = results.iter().map(|r| r["uid"].as_str().unwrap()).collect();
                assert_eq!(ids, vec!["device-alpha", "device-beta"]);
            })),
        },
        TestCase {
            // Per-agent latest availability: agent-2 cannot reach alpha.
            query: "in:devices unavailable_from_agent:agent-2",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            query: "in:devices availability_source_agent_id:agent-1",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            query: "in:devices primary_availability_source:agent-1",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            query: "in:devices availability_source_fresh_within:last_1h",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            query: "in:devices availability_source_stale_after:last_10m",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        // JSONB path queries for os field
        TestCase {
            // os.name:IOS-XE -> device-alpha only
            query: "in:devices os.name:IOS-XE",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        TestCase {
            // os.name with LIKE pattern -> match devices with "OS" in os name
            // IOS-XE, NX-OS, PAN-OS, IOS all contain "OS"
            query: "in:devices include_inactive:true os.name:%OS%",
            expected_count: 4,
            validator: None,
        },
        TestCase {
            // os.version:17.9.3 -> device-alpha only
            query: "in:devices os.version:17.9.3",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["uid"], "device-alpha")
            })),
        },
        // JSONB path queries for metadata field
        TestCase {
            // metadata.site:dfw-edge -> device-alpha and device-beta
            query: "in:devices include_inactive:true metadata.site:dfw-edge",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let results = body["results"].as_array().unwrap();
                let ids: Vec<&str> = results.iter().map(|r| r["uid"].as_str().unwrap()).collect();
                assert!(ids.contains(&"device-alpha"));
                assert!(ids.contains(&"device-beta"));
            })),
        },
        TestCase {
            // metadata.packet_loss_bucket:low -> device-alpha and device-delta
            query: "in:devices metadata.packet_loss_bucket:low",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let results = body["results"].as_array().unwrap();
                let ids: Vec<&str> = results.iter().map(|r| r["uid"].as_str().unwrap()).collect();
                assert!(ids.contains(&"device-alpha"));
                assert!(ids.contains(&"device-delta"));
            })),
        },
        // Combined JSONB and scalar filters
        TestCase {
            // os.name with LIKE and is_available:true
            query: "in:devices os.name:%OS% is_available:true",
            expected_count: 3, // alpha, gamma, delta (beta is not available)
            validator: None,
        },
        // -- identity reconciliation diagnostics (GitHub #4229) ------------
        TestCase {
            query: "in:merge_audit device_id:identity-src",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["to_device_id"], "identity-mid");
                assert_eq!(body["results"][0]["reason"], "duplicate_mac");
                // The allowlist keeps declared keys and drops everything else.
                assert_eq!(
                    body["results"][0]["details"]["source"],
                    "scheduled_reconciliation"
                );
                assert!(
                    body["results"][0]["details"]["secret_token"].is_null(),
                    "details allowlist leaked an undeclared key: {}",
                    body["results"][0]["details"]
                );
            })),
        },
        TestCase {
            // The unmerge row between comp-a and comp-b is hidden by default.
            query: "in:merge_audit device_id:identity-comp-a",
            expected_count: 0,
            validator: None,
        },
        TestCase {
            query: "in:merge_audit device_id:identity-comp-a include_unmerge:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["reason"], "unmerge");
            })),
        },
        TestCase {
            // Three hops forward: src -> mid -> survivor is two edges.
            query: "in:merge_audit chain:identity-src",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let rows = body["results"].as_array().unwrap();
                assert!(rows.iter().all(|row| row["direction"] == "merged_into"));
                let deepest = rows.iter().max_by_key(|row| row["depth"].as_i64()).unwrap();
                assert_eq!(deepest["to_device_id"], "identity-survivor");
                assert_eq!(deepest["depth"], 2);
                assert_eq!(rows[0]["truncated"], false);
            })),
        },
        TestCase {
            // Backward from the survivor: what came into it.
            query: "in:merge_audit chain:identity-survivor",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let rows = body["results"].as_array().unwrap();
                assert!(rows.iter().all(|row| row["direction"] == "merged_from"));
            })),
        },
        TestCase {
            // Four merge rows between the same two devices, in both directions.
            // A walk without a visited-set guard does not terminate on this, and
            // one keyed on (event_id, direction) returns each row twice.
            query: "in:merge_audit chain:identity-osc-a",
            expected_count: 4,
            validator: Some(Box::new(|body| {
                let rows = body["results"].as_array().unwrap();
                assert!(
                    rows.iter().all(|row| row["depth"].as_i64().unwrap() <= 2),
                    "oscillating pair should not accumulate depth: {}",
                    body["results"]
                );
                let ids: std::collections::HashSet<_> =
                    rows.iter().map(|row| row["event_id"].clone()).collect();
                assert_eq!(
                    ids.len(),
                    rows.len(),
                    "each audit row must appear once, not once per direction"
                );
            })),
        },
        TestCase {
            query: "in:device_revival_audit device_uid:identity-revived",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                // The tombstone the revival destroyed is what makes this useful.
                assert_eq!(
                    body["results"][0]["previous_deleted_reason"],
                    "phantom apipa address"
                );
                assert_eq!(body["results"][0]["previous_deleted_by"], "operator");
                assert_eq!(
                    body["results"][0]["revived_by_application"],
                    "serviceradar-core"
                );
            })),
        },
        TestCase {
            // `sweep-b` was acknowledged under another hostname, so it counts again.
            query: "in:deleted_device_sightings observer_kind:sweep acknowledged:false sort:last_seen_at:desc",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let rows = &body["results"];
                assert_eq!(rows[0]["observer_ref"], "sweep-b");
                assert_eq!(rows[1]["observer_ref"], "sweep-a");
                assert_eq!(rows[1]["seen_count"], 5);
                assert_eq!(rows[1]["device_name"], "Identity Source");
                assert_eq!(rows[1]["deleted_by"], "operator");
            })),
        },
        TestCase {
            query: "in:deleted_device_sightings mac:02:00:5e:00:53:0a",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["acknowledged"], true);
                assert_eq!(row["acknowledged_by"], "operator@example.com");
            })),
        },
        TestCase {
            query: "in:deleted_device_sightings device_uid:identity-src time:last_24h",
            expected_count: 2,
            validator: None,
        },
        TestCase {
            query: "in:device_identifiers device_id:identity-survivor identifier_type:mac",
            expected_count: 3,
            validator: Some(Box::new(|body| {
                let rows = body["results"].as_array().unwrap();
                let corroborated = rows
                    .iter()
                    .filter(|row| row["matches_current_facts"] == true)
                    .count();
                // The current `mac` column AND the interface MAC both count;
                // the third value is only history.
                assert_eq!(corroborated, 2, "rows: {}", body["results"]);
                assert!(
                    rows.iter()
                        .any(|row| row["identifier_value"] == "AABBCCDEAD01"
                            && row["matches_current_facts"] == false),
                    "a historical MAC must still be returned, marked false"
                );
                assert!(
                    rows.iter()
                        .all(|row| row["metadata"]["secret_token"].is_null()),
                    "metadata allowlist leaked an undeclared key"
                );
            })),
        },
        TestCase {
            query: "in:device_identifiers device_id:identity-survivor identifier_type:armis_device_id",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                // Null, not false. Reporting an external system's key as false
                // would assert it is stale, which is a different and wrong claim.
                assert!(
                    body["results"][0]["matches_current_facts"].is_null(),
                    "an armis_device_id has no comparable current fact: {}",
                    body["results"][0]
                );
            })),
        },
        TestCase {
            query: "in:device_identifiers value:AABBCC00DEAD",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                // The owner is tombstoned; the identifier row still surfaces,
                // carrying the owner's tombstone.
                assert_eq!(body["results"][0]["device_id"], "identity-src");
                assert_eq!(body["results"][0]["owner_deleted"], true);
                assert_eq!(
                    body["results"][0]["owner_deleted_reason"],
                    "merged into identity-survivor"
                );
            })),
        },
        TestCase {
            // A live owner, and a MAC written with colons on the device but
            // without them on the identifier: the projection normalises both
            // sides, so this is the case that proves it does. Hung off the
            // pre-existing device-alpha because every identity fixture device is
            // tombstoned to stay out of the shared device totals.
            query: "in:device_identifiers device_id:device-alpha identifier_type:mac",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["matches_current_facts"], true);
                assert_eq!(body["results"][0]["owner_deleted"], false);
                assert_eq!(body["results"][0]["owner_hostname"], "alpha-edge");
            })),
        },
        TestCase {
            // A -- B -- C: A-B is direct evidence, B-C is transitive from A,
            // and there is no A-C edge because they share no identifier.
            query: "in:identity_evidence_edges device:identity-comp-a",
            expected_count: 2,
            validator: Some(Box::new(|body| {
                let rows = body["results"].as_array().unwrap();

                let direct: Vec<_> = rows.iter().filter(|row| row["direct"] == true).collect();
                assert_eq!(direct.len(), 1, "rows: {}", body["results"]);
                assert_eq!(direct[0]["device_b"], "identity-comp-b");
                assert_eq!(direct[0]["depth"], 1);

                let transitive: Vec<_> = rows.iter().filter(|row| row["direct"] == false).collect();
                assert_eq!(transitive.len(), 1);
                assert_eq!(transitive[0]["device_a"], "identity-comp-b");
                assert_eq!(transitive[0]["device_b"], "identity-comp-c");

                assert!(
                    !rows.iter().any(|row| {
                        row["device_a"] == "identity-comp-a" && row["device_b"] == "identity-comp-c"
                    }),
                    "A and C share no identifier and must not be joined by an edge"
                );

                // comp-c lives in partition edge-west; the B-C edge crosses.
                assert_eq!(transitive[0]["cross_partition"], true);
                assert_eq!(direct[0]["cross_partition"], false);
            })),
        },
        TestCase {
            query: "in:identity_reconciliation_runs merge_cap_reached:true",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                assert_eq!(body["results"][0]["merges"], 200);
                assert_eq!(body["results"][0]["max_merges_configured"], 200);
                assert_eq!(body["results"][0]["largest_blocked_component"], 5);
                assert_eq!(body["results"][0]["blocked_components"], 4);
                let blocked = &body["results"][0]["blocked_component_devices"];
                assert_eq!(blocked[0]["device_ids"][0], "identity-comp-a");
            })),
        },
        TestCase {
            query: "in:dire_runs blocked_unchanged:>0",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                // Guard refusals are reported apart from errors, and the succession pass's
                // counts are recorded rather than only logged.
                let row = &body["results"][0];
                assert_eq!(row["blocked_merges"], 2);
                assert_eq!(row["blocked_unchanged"], 3);
                assert_eq!(row["errors"], 1);
                assert_eq!(row["succession_merges"], 1);
                assert_eq!(row["succession_reviews"], 1);
                assert_eq!(row["successions_skipped"], 0);
                assert_eq!(row["successions_deferred"], 0);
                assert_eq!(row["max_successions_configured"], 200);
            })),
        },
        TestCase {
            query: "in:identity_decisions device:identity-comp-a",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["decision_kind"], "policy_block");
                assert_eq!(row["reason"], "mac_only_conflict");
                assert_eq!(row["occurrence_count"], 3);
                assert_eq!(row["device_count"], 2);
                assert_eq!(row["device_uids"][1], "identity-comp-b");
                assert!(
                    row.get("decision_key").is_none(),
                    "internal key leaked: {row}"
                );
            })),
        },
        TestCase {
            query: "in:dire_decisions kind:ip_conflict subject:192.0.2.44",
            expected_count: 1,
            validator: None,
        },
        TestCase {
            // A device named by both tasks: `status:open` keeps only the unresolved one.
            query: "in:deduplication_tasks status:open device:identity-comp-b",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["category"], "policy_block");
                assert_eq!(row["occurrence_count"], 3);
                assert!(row["resolved_at"].is_null());
                assert!(
                    row.get("candidate_key").is_none(),
                    "internal key leaked: {row}"
                );
            })),
        },
        TestCase {
            query: "in:dedup_tasks status:distinct",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                let row = &body["results"][0];
                assert_eq!(row["resolved_by"], "operator@example.com");
                assert_eq!(row["resolution_note"], "different chassis");
            })),
        },
        TestCase {
            query: "in:dire_runs status:failed",
            expected_count: 1,
            validator: Some(Box::new(|body| {
                // A run that raised leaves a record rather than nothing at all.
                assert!(
                    body["results"][0]["error_summary"]
                        .as_str()
                        .unwrap()
                        .contains("serialization_failure")
                );
            })),
        },
    ];

    with_srql_harness(|harness| async move {
        for case in test_cases {
            let request = QueryRequest {
                query: case.query.to_string(),
                limit: None,
                cursor: None,
                direction: QueryDirection::Next,
                mode: None,
                permitted_signals: None,
            };

            let response = harness.query(request).await;
            let (status, body) = read_json(response).await;

            assert_eq!(
                status,
                http::StatusCode::OK,
                "unexpected error for query '{}': {}",
                case.query,
                body
            );
            let rows = body["results"].as_array().unwrap_or_else(|| {
                panic!(
                    "'results' field is not an array or is missing. Body: {}",
                    body
                )
            });
            assert_eq!(
                rows.len(),
                case.expected_count,
                "Failed query count check: {}",
                case.query
            );
            if let Some(validate) = &case.validator {
                validate(&body);
            }
        }
    })
    .await;
}

#[tokio::test(flavor = "multi_thread")]
async fn ncm_capture_chronology_stanza_drift_and_pagination() {
    with_srql_harness(|harness| async move {
        // 1. Paginate across tied-timestamp captures and verify complete, non-duplicated rows.
        let mut seen_captures = std::collections::HashSet::new();
        let mut cursor: Option<String> = None;
        for _ in 0..4 {
            let response = harness
                .query(QueryRequest {
                    query: "in:network_config_revisions changed:true".to_string(),
                    limit: Some(1),
                    cursor: cursor.clone(),
                    direction: QueryDirection::Next,
                    mode: None,
                    permitted_signals: None,
                })
                .await;
            let (status, body) = read_json(response).await;
            assert_eq!(status, http::StatusCode::OK, "revisions page failed: {body}");
            let rows = body["results"].as_array().expect("results array");
            for row in rows {
                let cid = row["capture_id"].as_str().expect("capture_id").to_string();
                assert!(
                    seen_captures.insert(cid.clone()),
                    "duplicate capture_id {cid} returned across pages"
                );
            }
            cursor = body["pagination"]["next_cursor"]
                .as_str()
                .map(str::to_string);
            if cursor.is_none() || rows.is_empty() {
                break;
            }
        }
        assert_eq!(seen_captures.len(), 2, "expected both tied-timestamp captures");

        // 2. Paginate stanza drift across tied timestamps and identical stanza keys under
        //    different parent stanzas, verifying modified/unchanged/removed classifications.
        let mut collected = Vec::new();
        let mut seen_stanza_rows = std::collections::HashSet::new();
        let mut stanza_cursor: Option<String> = None;
        for _ in 0..6 {
            let response = harness
                .query(QueryRequest {
                    query: "in:network_config_stanzas stanza_kind:address_family".to_string(),
                    limit: Some(1),
                    cursor: stanza_cursor.clone(),
                    direction: QueryDirection::Next,
                    mode: None,
                    permitted_signals: None,
                })
                .await;
            let (status, body) = read_json(response).await;
            assert_eq!(status, http::StatusCode::OK, "stanzas page failed: {body}");
            let rows = body["results"].as_array().expect("results array");
            for row in rows {
                let key = (
                    row["capture_id"].as_str().unwrap().to_string(),
                    row["parent_stanza_key"].as_str().unwrap_or("").to_string(),
                    row["stanza_key"].as_str().unwrap().to_string(),
                );
                assert!(
                    seen_stanza_rows.insert(key.clone()),
                    "duplicate stanza row {key:?} across pages"
                );
                collected.push(row.clone());
            }
            stanza_cursor = body["pagination"]["next_cursor"]
                .as_str()
                .map(str::to_string);
            if stanza_cursor.is_none() || rows.is_empty() {
                break;
            }
        }

        assert_eq!(collected.len(), 3, "expected 3 stanza drift rows across both captures");
        let r1_64496 = collected
            .iter()
            .find(|r| {
                r["device_uid"] == "sr:ncm-r1" && r["parent_stanza_key"] == "router_bgp:64496"
            })
            .expect("modified router_bgp:64496 address_family");
        assert_eq!(r1_64496["change_type"], "modified");
        assert_eq!(r1_64496["changed"], true);

        let r1_64497 = collected
            .iter()
            .find(|r| {
                r["device_uid"] == "sr:ncm-r1" && r["parent_stanza_key"] == "router_bgp:64497"
            })
            .expect("unchanged router_bgp:64497 address_family");
        assert_eq!(r1_64497["change_type"], "unchanged");
        assert_eq!(r1_64497["changed"], false);

        let r2_64497 = collected
            .iter()
            .find(|r| {
                r["device_uid"] == "sr:ncm-r2" && r["parent_stanza_key"] == "router_bgp:64497"
            })
            .expect("removed router_bgp:64497 address_family");
        assert_eq!(r2_64497["change_type"], "removed");
        assert_eq!(r2_64497["changed"], true);
        assert!(r2_64497["body_hash"].is_null());
        assert_eq!(r2_64497["previous_body_hash"], "af-r2-old");

        for (query, expected_len) in [
            ("in:network_config_revisions text:%modified%", 1usize),
            ("in:network_config_revisions text:%synth-raw-only-rev%", 0usize),
            ("in:network_config_stanzas text:%updated%", 1usize),
            ("in:network_config_stanzas text:%synth-raw-only-stanza%", 0usize),
        ] {
            let response = harness
                .query(QueryRequest {
                    query: query.to_string(),
                    limit: Some(10),
                    cursor: None,
                    direction: QueryDirection::Next,
                    mode: None,
                    permitted_signals: None,
                })
                .await;
            let (status, body) = read_json(response).await;
            assert_eq!(status, http::StatusCode::OK, "text query failed: {query} -> {body}");
            let rows = body["results"].as_array().expect("results array");
            assert_eq!(
                rows.len(),
                expected_len,
                "unexpected row count for {query}: {body}"
            );
        }
    })
    .await;
}
