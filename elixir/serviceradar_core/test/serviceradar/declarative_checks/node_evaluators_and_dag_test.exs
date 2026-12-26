defmodule ServiceRadar.DeclarativeChecks.NodeEvaluatorsAndDagTest do
  use ExUnit.Case, async: true

  alias Ash.Error.Forbidden
  alias ServiceRadar.DeclarativeChecks.DAGEngine
  alias ServiceRadar.DeclarativeChecks.Evaluation
  alias ServiceRadar.DeclarativeChecks.NodeEvaluators
  alias ServiceRadar.DeclarativeChecks.SRQLQueryNode
  alias ServiceRadar.DeclarativeChecks.TestRunner
  alias ServiceRadar.DeclarativeChecks.VerdictEventWriter

  describe "NodeEvaluators pure transforms and verdict logic (2.1)" do
    test "interpolate preserves scalar types on exact placeholders and blocks URL/host injection" do
      inputs = %{"warn_ms" => 250, "path_suffix" => "healthz"}

      target = %{
        "ip" => "192.0.2.10",
        "hostname" => "edge-gw.example.com",
        "tags" => %{"site" => "lab"}
      }

      assert {:ok, 250} = NodeEvaluators.interpolate("{{inputs.warn_ms}}", inputs, target)

      assert {:ok, %{"url" => "https://edge-gw.example.com/healthz"}} =
               NodeEvaluators.interpolate(
                 %{"url" => "https://{{target.hostname}}/{{inputs.path_suffix}}"},
                 inputs,
                 target
               )

      assert {:error, _} =
               NodeEvaluators.interpolate(
                 %{"url" => "https://{{target.hostname}}/ok"},
                 inputs,
                 %{"hostname" => "bad.example.com\r\nX-Injected: 1"}
               )

      assert {:error, _} =
               NodeEvaluators.interpolate(
                 %{"url" => "file:///etc/passwd"},
                 inputs,
                 target
               )
    end

    test "extract_field supports bounded JSONPath, headers, linear-time regex, and field casts" do
      upstream_http = %{
        payload: %{
          "body" => Jason.encode!(%{"checks" => [%{"latency_ms" => 42.5}]}),
          "headers" => %{"X-Backend-Status" => "ready"}
        }
      }

      assert {:ok, %{status: :healthy, value: 42.5, payload: %{"db_ms" => 42.5}}} =
               NodeEvaluators.evaluate_extract_field(
                 %{
                   "source_type" => "jsonpath",
                   "expression" => "$.checks[0].latency_ms",
                   "output_key" => "db_ms"
                 },
                 upstream_http
               )

      assert {:ok, %{status: :healthy, value: "ready"}} =
               NodeEvaluators.evaluate_extract_field(
                 %{"source_type" => "header", "expression" => "x-backend-status"},
                 upstream_http
               )

      assert {:ok, %{status: :healthy, value: 18}} =
               NodeEvaluators.evaluate_extract_field(
                 %{
                   "source_type" => "regex",
                   "expression" => "queue_depth=([0-9]+)",
                   "cast" => "integer"
                 },
                 %{payload: %{"body" => "ok queue_depth=18 active=true"}}
               )

      assert {:error, msg} =
               NodeEvaluators.evaluate_extract_field(
                 %{"source_type" => "regex", "expression" => "(a+)\\1"},
                 %{payload: %{"body" => "aaaa"}}
               )

      assert msg =~ "unsafe regex"
    end

    test "threshold_assert evaluates warn, crit, and fail_closed_field deterministically" do
      cfg = %{
        "field" => "utilization_percent",
        "warn" => %{"op" => ">=", "value" => 85},
        "crit" => %{"op" => ">=", "value" => 95},
        "fail_closed_field" => "hard_cap_active"
      }

      assert {:ok, %{status: :healthy}} =
               NodeEvaluators.evaluate_threshold_assert(cfg, %{
                 payload: %{"utilization_percent" => 62.0, "hard_cap_active" => false}
               })

      assert {:ok, %{status: :degraded}} =
               NodeEvaluators.evaluate_threshold_assert(cfg, %{
                 payload: %{"utilization_percent" => 89.0, "hard_cap_active" => false}
               })

      assert {:ok, %{status: :down}} =
               NodeEvaluators.evaluate_threshold_assert(cfg, %{
                 payload: %{"utilization_percent" => 70.0, "hard_cap_active" => true}
               })
    end

    test "decision_table enforces max_age_seconds staleness -> unknown and trailing catch-all" do
      now = ~U[2026-11-18 05:00:00Z]
      fresh_at = ~U[2026-11-18 04:59:30Z]
      stale_at = ~U[2026-11-18 04:40:00Z]

      dt_cfg = %{
        "inputs" => [
          %{"key" => "edge_http", "source_node_id" => "http_1", "max_age_seconds" => 120},
          %{"key" => "core_srql", "source_node_id" => "srql_1", "max_age_seconds" => 120}
        ],
        "rules" => [
          %{
            "match" => %{"edge_http" => "healthy", "core_srql" => "healthy"},
            "status" => "healthy",
            "verdict" => "verified_healthy"
          },
          %{
            "match" => %{"edge_http" => "down", "core_srql" => "healthy"},
            "status" => "degraded",
            "verdict" => "edge_path_blocked"
          },
          %{
            "match" => %{"edge_http" => "*", "core_srql" => "*"},
            "status" => "unknown",
            "verdict" => "stale_or_indeterminate"
          }
        ]
      }

      fresh_map = %{
        "http_1" => %{status: :down, observed_at: fresh_at},
        "srql_1" => %{status: :healthy, observed_at: fresh_at}
      }

      assert {:ok, %{status: :degraded, verdict: "edge_path_blocked"}} =
               NodeEvaluators.evaluate_decision_table(dt_cfg, fresh_map, now: now)

      stale_map = %{
        "http_1" => %{status: :healthy, observed_at: stale_at},
        "srql_1" => %{status: :healthy, observed_at: fresh_at}
      }

      assert {:ok,
              %{
                status: :unknown,
                verdict: "stale_or_indeterminate",
                resolved_inputs: resolved_inputs
              }} = NodeEvaluators.evaluate_decision_table(dt_cfg, stale_map, now: now)

      assert resolved_inputs["edge_http"]["stale"] == true
      assert resolved_inputs["edge_http"]["value"] == "unknown"
    end
  end

  describe "SRQLQueryNode read-only and bound enforcement (2.2)" do
    test "rejects limit > 1_000, timeout_ms > 10_000, and raw SQL, and maps valid query rows" do
      assert {:error, {:srql_limit_exceeded, 5_000, 1_000}} =
               SRQLQueryNode.evaluate(%{"query" => "in:devices", "limit" => 5_000})

      assert {:error, {:srql_timeout_exceeded, 99_000, 10_000}} =
               SRQLQueryNode.evaluate(%{"query" => "in:devices", "timeout_ms" => 99_000})

      assert {:error, :forbidden_raw_sql} =
               SRQLQueryNode.evaluate(%{"query" => "SELECT * FROM ocsf_devices"})

      runner = fn query, opts ->
        send(self(), {:srql_executed, query, opts})
        {:ok, %{rows: [%{"uid" => "sr:dev-1", "error_count" => 7}]}}
      end

      assert {:ok, out} =
               SRQLQueryNode.evaluate(
                 %{
                   "query" => "in:devices",
                   "limit" => 25,
                   "timeout_ms" => 3_000,
                   "result_mode" => "first_row"
                 },
                 srql_runner: runner
               )

      assert_received {:srql_executed, "in:devices", [limit: 25, timeout: 3_000]}
      assert out.value == %{"uid" => "sr:dev-1", "error_count" => 7}
      assert out.payload["row_count"] == 1
    end
  end

  describe "TestRunner ephemeral execution & secret redaction (3.5)" do
    test "enforces declarative_checks.evaluate and scrubs secret values from traces without side effects" do
      synthetic_marker = "example-ephemeral-token-marker"

      doc = %{
        "schema_version" => 1,
        "slug" => "ephemeral-redaction-check",
        "name" => "Ephemeral Redaction Check",
        "state" => "draft",
        "nodes" => [
          %{
            "id" => "http_1",
            "kind" => "http_request",
            "config" => %{"url" => "https://example.com/api"}
          },
          %{
            "id" => "assert_1",
            "kind" => "threshold_assert",
            "config" => %{
              "field" => "status_code",
              "crit" => %{"op" => "!=", "value" => 200}
            }
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        "edges" => [
          %{"id" => "e1", "source" => "http_1", "target" => "assert_1"},
          %{"id" => "e2", "source" => "assert_1", "target" => "out_1"}
        ]
      }

      viewer_scope = %{
        user: %{id: "viewer-1", role: :viewer},
        permissions: MapSet.new(["declarative_checks.view"])
      }

      eval_scope = %{
        user: %{id: "op-1", role: :operator},
        permissions: MapSet.new(["declarative_checks.view", "declarative_checks.evaluate"])
      }

      assert {:error, %Forbidden{}} = TestRunner.run_ephemeral(doc, %{}, scope: viewer_scope)

      assert {:ok, res} =
               TestRunner.run_ephemeral(
                 doc,
                 %{
                   "edge_observations" => %{
                     "http_1" => %{
                       "status" => "down",
                       "observed_at" => DateTime.to_iso8601(DateTime.utc_now()),
                       "payload" => %{
                         "status_code" => 500,
                         "debug_echo" => "Authorization echoed #{synthetic_marker}"
                       }
                     }
                   }
                 },
                 scope: eval_scope,
                 skip_srql_nif?: true,
                 secret_values_to_scrub: [synthetic_marker]
               )

      assert res["ephemeral"] == true
      assert res["status"] == "down"
      encoded = Jason.encode!(res)
      refute encoded =~ synthetic_marker
      assert encoded =~ "[REDACTED]"
    end

    test "DAGEngine bounds persisted node_snapshots to <= 16 KB" do
      huge_text = String.duplicate("x", 40_000)

      doc = %{
        "schema_version" => 1,
        "slug" => "snapshot-bound-check",
        "name" => "Snapshot Bound Check",
        "state" => "enabled",
        "nodes" => [
          %{
            "id" => "http_1",
            "kind" => "http_request",
            "config" => %{"url" => "https://example.com/large"}
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        "edges" => [%{"id" => "e1", "source" => "http_1", "target" => "out_1"}]
      }

      assert {:ok, eval_res} =
               DAGEngine.evaluate_target(
                 doc,
                 %{"target_key" => "singleton"},
                 edge_observations: %{
                   "singleton" => %{
                     "http_1" => %{
                       status: :healthy,
                       observed_at: DateTime.utc_now(),
                       payload: %{"body" => huge_text}
                     }
                   }
                 }
               )

      assert byte_size(Jason.encode!(eval_res.node_snapshots)) <= 16_384
    end
  end

  describe "stored results of checks that query rows" do
    test "a scheduled pass stores the row count and compared value, not the rows" do
      check = %{
        slug: "stored-rows-check",
        name: "Stored Rows Check",
        target_binding: %{"mode" => "singleton"},
        nodes: [
          %{"id" => "q_1", "kind" => "srql_query", "config" => %{"query" => "in:devices"}},
          %{
            "id" => "pick_1",
            "kind" => "extract_field",
            "config" => %{
              "source_type" => "srql_field",
              "field" => "error_count",
              "output_key" => "errors"
            }
          },
          %{
            "id" => "assert_1",
            "kind" => "threshold_assert",
            "config" => %{"field" => "errors", "crit" => %{"op" => ">", "value" => 5}}
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        edges: [
          %{"id" => "e1", "source" => "q_1", "target" => "pick_1"},
          %{"id" => "e2", "source" => "pick_1", "target" => "assert_1"},
          %{"id" => "e3", "source" => "assert_1", "target" => "out_1"}
        ]
      }

      rows = [
        %{"hostname" => "first-row.example.com", "error_count" => 7},
        %{"hostname" => "second-row.example.com", "error_count" => 1}
      ]

      test_pid = self()

      persister = fn _check, eval_rows, _kind, _evaluated_at ->
        send(test_pid, {:stored, eval_rows})
        {:ok, []}
      end

      assert {:ok, %{evaluated: 1}} =
               Evaluation.run(check,
                 srql_runner: fn _query, _opts -> {:ok, %{rows: rows}} end,
                 instance_persister: persister
               )

      assert_received {:stored, [stored]}

      # The later nodes still read the row while the check runs.
      assert stored.status == :down

      assert stored.node_snapshots["q_1"]["output"]["payload"]["row_count"] == 2
      assert stored.node_snapshots["pick_1"]["output"]["payload"]["errors"] == 7
      assert stored.node_snapshots["assert_1"]["output"]["value"] == 7

      encoded = Jason.encode!(stored.node_snapshots)
      refute encoded =~ "first-row.example.com"
      refute encoded =~ "second-row.example.com"
    end

    test "a row passed on by a transform or named in an error is not stored" do
      doc = %{
        "nodes" => [
          %{
            "id" => "q_1",
            "kind" => "srql_query",
            "config" => %{"query" => "in:devices", "result_mode" => "first_row"}
          },
          %{
            "id" => "pick_1",
            "kind" => "extract_field",
            "config" => %{
              "source_type" => "jsonpath",
              "expression" => "$.rows",
              "output_key" => "picked"
            }
          },
          %{
            "id" => "cast_1",
            "kind" => "extract_field",
            "config" => %{
              "source_type" => "jsonpath",
              "expression" => "$.first_row",
              "cast" => "integer"
            }
          },
          %{
            "id" => "assert_1",
            "kind" => "threshold_assert",
            "config" => %{"field" => "absent", "crit" => %{"op" => ">", "value" => 5}}
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        "edges" => [
          %{"id" => "e1", "source" => "q_1", "target" => "pick_1"},
          %{"id" => "e2", "source" => "q_1", "target" => "cast_1"},
          %{"id" => "e3", "source" => "q_1", "target" => "assert_1"},
          %{"id" => "e4", "source" => "assert_1", "target" => "out_1"}
        ]
      }

      runner = fn _query, _opts ->
        {:ok, %{rows: [%{"hostname" => "only-row.example.com"}]}}
      end

      assert {:ok, result} = DAGEngine.evaluate_target(doc, %{}, srql_runner: runner)

      assert result.node_snapshots["pick_1"]["status"] == "healthy"
      assert result.node_snapshots["cast_1"]["error"] =~ "cannot cast"
      assert result.node_snapshots["assert_1"]["error"] =~ "expected numeric value"
      assert result.summary =~ "expected numeric value"

      refute Jason.encode!(result.node_snapshots) =~ "only-row.example.com"
      refute result.summary =~ "only-row.example.com"
    end

    test "a node given a whole row where a scalar belongs finishes without naming the row" do
      hostname = "whole-row.example.com"
      runner = fn _query, _opts -> {:ok, %{rows: [%{"hostname" => hostname}]}} end

      evaluate = fn kind, config ->
        doc = %{
          "nodes" => [
            %{"id" => "q_1", "kind" => "srql_query", "config" => %{"query" => "in:devices"}},
            %{"id" => "node_1", "kind" => kind, "config" => config},
            %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
          ],
          "edges" => [
            %{"id" => "e1", "source" => "q_1", "target" => "node_1"},
            %{"id" => "e2", "source" => "node_1", "target" => "out_1"}
          ]
        }

        assert {:ok, result} = DAGEngine.evaluate_target(doc, %{}, srql_runner: runner)
        refute Jason.encode!(result.node_snapshots) =~ hostname
        refute result.summary =~ hostname
        result
      end

      equality =
        evaluate.("threshold_assert", %{
          "field" => "first_row",
          "crit" => %{"op" => "==", "value" => "expected"}
        })

      assert equality.status == :unknown
      assert equality.summary =~ "incompatible comparator '=='"

      membership =
        evaluate.("threshold_assert", %{
          "field" => "rows",
          "crit" => %{"op" => "in", "value" => ["expected"]}
        })

      assert membership.status == :unknown
      assert membership.summary =~ "incompatible comparator 'in'"

      no_match =
        evaluate.("threshold_assert", %{
          "field" => "first_row",
          "fail_closed_field" => "hard_cap_active"
        })

      assert no_match.status == :healthy
      assert no_match.summary =~ "within thresholds"

      cast =
        evaluate.("extract_field", %{
          "source_type" => "jsonpath",
          "expression" => "$.first_row",
          "cast" => "string"
        })

      assert cast.status == :unknown
      assert cast.node_snapshots["node_1"]["error"] =~ "cannot cast"

      decision =
        evaluate.("decision_table", %{
          "inputs" => [%{"key" => "device", "source_node_id" => "q_1", "field" => "first_row"}],
          "rules" => [
            %{
              "match" => %{"device" => "unknown"},
              "status" => "degraded",
              "verdict" => "no_reading"
            },
            %{"match" => %{"device" => "*"}, "status" => "healthy", "verdict" => "other"}
          ]
        })

      assert decision.verdict == "no_reading"

      assert decision.node_snapshots["node_1"]["output"]["resolved_inputs"]["device"]["reason"] ==
               "non_scalar_value"
    end

    test "a membership candidate with no text form makes the comparison unknown" do
      candidates = [%{"state" => "down"}]

      assert {:error, message} = NodeEvaluators.compare_values("in", "down", candidates)
      assert message == "incompatible comparator 'in' for \"down\" and a list"

      config = %{"field" => "state", "crit" => %{"op" => "in", "value" => candidates}}

      assert {:error, ^message} =
               NodeEvaluators.evaluate_threshold_assert(config, %{payload: %{"state" => "down"}})

      for mixed <- [["down", %{"state" => "down"}], [%{"state" => "down"}, "down"]] do
        assert {:error, "incompatible comparator 'in' for \"down\" and a list"} =
                 NodeEvaluators.compare_values("in", "down", mixed)
      end

      assert {:ok, true} = NodeEvaluators.compare_values("in", "down", ["up", "down"])
      assert {:ok, false} = NodeEvaluators.compare_values("in", "down", ["up"])
    end
  end

  describe "Evaluation paged fan-out, departure pruning, and transition events (2.4)" do
    test "pages srql_devices, prunes departed instances, and emits OCSF transition events only on change" do
      check = %{
        id: "00000000-0000-0000-0000-000000000101",
        slug: "paged-device-srql-check",
        name: "Paged Device SRQL Check",
        state: :enabled,
        target_binding: %{"mode" => "srql_devices", "scope_query" => "in:devices"},
        alert_policy: %{"emit_ocsf_transition" => true, "open_on_statuses" => ["down"]},
        nodes: [
          %{
            "id" => "q_1",
            "kind" => "srql_query",
            "config" => %{"query" => "in:devices", "limit" => 10}
          },
          %{
            "id" => "assert_1",
            "kind" => "threshold_assert",
            "config" => %{"field" => "row_count", "crit" => %{"op" => "==", "value" => 0}}
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        edges: [
          %{"id" => "e1", "source" => "q_1", "target" => "assert_1"},
          %{"id" => "e2", "source" => "assert_1", "target" => "out_1"}
        ]
      }

      {:ok, store} =
        Agent.start_link(fn ->
          %{
            "device:sr:departed" => %{
              check_id: check.id,
              target_key: "device:sr:departed",
              device_uid: "sr:departed",
              verdict: "healthy",
              status: :healthy,
              evaluated_at: ~U[2026-11-18 04:00:00Z],
              changed_at: ~U[2026-11-18 04:00:00Z]
            },
            "device:sr:staying" => %{
              check_id: check.id,
              target_key: "device:sr:staying",
              device_uid: "sr:staying",
              verdict: "healthy",
              status: :healthy,
              evaluated_at: ~U[2026-11-18 04:00:00Z],
              changed_at: ~U[2026-11-18 04:00:00Z]
            }
          }
        end)

      check_with_target =
        put_in(
          check,
          [:nodes, Access.at(0), "config", "query"],
          "in:devices uid:\"{{target.uid}}\""
        )

      smart_runner = fn q, _opts ->
        if String.contains?(q, "sr:new-down") do
          {:ok, %{rows: []}}
        else
          {:ok, %{rows: [%{"uid" => "sr:staying"}]}}
        end
      end

      test_pid = self()

      persister = fn _chk, eval_rows, _kind, evaluated_at ->
        transitions =
          Enum.flat_map(eval_rows, fn row ->
            prior = Agent.get(store, &Map.get(&1, row.target_key))
            changed? = is_nil(prior) or prior.status != row.status or prior.verdict != row.verdict

            Agent.update(store, fn m ->
              Map.put(m, row.target_key, Map.put(row, :evaluated_at, evaluated_at))
            end)

            if changed? do
              [
                %{
                  target_key: row.target_key,
                  device_uid: row.device_uid,
                  from_verdict: prior && prior.verdict,
                  to_verdict: row.verdict,
                  from_status: prior && prior.status,
                  to_status: row.status,
                  summary: row.summary,
                  evaluated_at: evaluated_at
                }
              ]
            else
              []
            end
          end)

        {:ok, transitions}
      end

      pruner = fn _chk, started_at ->
        departed =
          Agent.get(store, fn m ->
            for {tk, v} <- m, DateTime.before?(v.evaluated_at, started_at), do: tk
          end)

        Agent.update(store, &Map.drop(&1, departed))
        {length(departed), departed}
      end

      deactivator = fn service_names ->
        send(test_pid, {:deactivated_services, service_names})
      end

      publish_fn = fn attrs, pub_opts ->
        send(test_pid, {:ocsf_published, pub_opts[:family], attrs})
        {:ok, "evt-1"}
      end

      assert {:ok, summary} =
               Evaluation.run(
                 check_with_target,
                 now: ~U[2026-11-18 05:00:00Z],
                 device_pages_loader: fn _q -> [["sr:staying"], ["sr:new-down"]] end,
                 live_devices_loader: fn _uids ->
                   %{
                     "sr:staying" => %{uid: "sr:staying", hostname: "staying.example.com"},
                     "sr:new-down" => %{uid: "sr:new-down", hostname: "down.example.com"}
                   }
                 end,
                 srql_runner: smart_runner,
                 instance_persister: persister,
                 instance_pruner: pruner,
                 service_state_deactivator: deactivator,
                 event_publisher: publish_fn
               )

      assert summary.evaluated == 2
      assert summary.removed == 1

      assert_received {:deactivated_services, ["paged-device-srql-check/device:sr:departed"]}

      # Only sr:new-down transitioned (nil -> down); sr:staying stayed healthy -> healthy so no OCSF spam!
      assert length(summary.transitions) == 1
      assert_received {:ocsf_published, :declarative_check, ocsf_attrs}
      assert ocsf_attrs.log_name == "declarative_check.health.state_change"
      assert ocsf_attrs.unmapped["target_key"] == "device:sr:new-down"
      assert ocsf_attrs.unmapped["to_status"] == "down"
      refute_received {:ocsf_published, _, _}
    end

    test "singleton first_row srql_query attributes observed host device and readable summary" do
      uid = "sr:5f1fc86e-e32c-4e49-981d-5881c013942c"

      check = %{
        id: "chk-proxmox-ds",
        slug: "proxmox-datastore-capacity",
        name: "Proxmox Datastore Capacity",
        target_binding: %{"mode" => "singleton"},
        nodes: [
          %{
            "id" => "fullest_datastore",
            "kind" => "srql_query",
            "config" => %{
              "query" =>
                "in:virtualization_datastores time:last_1h sort:used_percent:desc limit:1",
              "limit" => 1,
              "result_mode" => "first_row"
            }
          },
          %{
            "id" => "assert_used",
            "kind" => "threshold_assert",
            "config" => %{
              "field" => "first_row.payload.used_percent",
              "warn" => %{"op" => ">=", "value" => 80},
              "crit" => %{"op" => ">=", "value" => 90}
            }
          },
          %{
            "id" => "out_1",
            "kind" => "alert_output",
            "config" => %{
              "verdict_map" => %{
                "degraded" => "datastore_filling",
                "down" => "datastore_nearly_full",
                "healthy" => "datastores_have_headroom"
              }
            }
          }
        ],
        edges: [
          %{"source" => "fullest_datastore", "target" => "assert_used"},
          %{"source" => "assert_used", "target" => "out_1"}
        ]
      }

      row = %{
        "payload" => %{
          "device_uid" => uid,
          "host_device_uid" => uid,
          "host_name" => "pve02",
          "cluster_name" => "farm01",
          "storage" => "local-zfs",
          "used_percent" => 90
        }
      }

      assert {:ok, res} =
               DAGEngine.evaluate_target(
                 check,
                 %{"target_key" => "singleton"},
                 srql_runner: fn _q, _opts -> {:ok, %{rows: [row]}} end
               )

      assert res.status == :down
      assert res.verdict == "datastore_nearly_full"
      # Bound device_uid stays nil on :singleton so DIRE merges never rewrite target_key.
      assert is_nil(res.device_uid)
      assert res.observed_device_uid == uid

      assert res.target_context == %{
               hostname: "pve02",
               cluster_name: "farm01",
               resource_name: "local-zfs"
             }

      transition = %{
        target_key: res.target_key,
        device_uid: res.device_uid || res.observed_device_uid,
        target_context: res.target_context,
        from_verdict: "datastore_filling",
        to_verdict: res.verdict,
        from_status: :degraded,
        to_status: res.status,
        summary: res.summary
      }

      attrs = VerdictEventWriter.event_attrs(check, transition)
      assert attrs.device == %{"uid" => uid, "hostname" => "pve02"}
      assert attrs.unmapped["device_uid"] == uid
      assert attrs.unmapped["target_key"] == "singleton"
      assert attrs.unmapped["observed_host"] == "pve02"
      assert attrs.unmapped["observed_cluster"] == "farm01"
      assert attrs.unmapped["observed_resource"] == "local-zfs"

      assert attrs.message =~
               "Declarative check Proxmox Datastore Capacity (pve02 · local-zfs, farm01) changed from datastore_filling to datastore_nearly_full"

      assert attrs.message =~ "used_percent=90 matched critical threshold"
    end

    test "multi-query singleton attributes only the unhealthy query and withholds ambiguous devices" do
      guest_uid = "sr:11111111-2222-3333-4444-555555555555"
      other_uid = "sr:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

      check = %{
        id: "chk-paused",
        slug: "proxmox-paused-guests",
        name: "Proxmox Paused Guests",
        target_binding: %{"mode" => "singleton"},
        nodes: [
          %{
            "id" => "fresh_guests",
            "kind" => "srql_query",
            "config" => %{
              "query" => "in:virtualization_guests time:last_1h limit:1",
              "limit" => 1,
              "result_mode" => "count"
            }
          },
          %{
            "id" => "paused_guests",
            "kind" => "srql_query",
            "config" => %{
              "query" => "in:virtualization_guests status:paused time:last_1h",
              "limit" => 100,
              "result_mode" => "count"
            }
          },
          %{
            "id" => "assert_fresh",
            "kind" => "threshold_assert",
            "config" => %{"field" => "count", "crit" => %{"op" => "<", "value" => 1}}
          },
          %{
            "id" => "assert_paused",
            "kind" => "threshold_assert",
            "config" => %{"field" => "count", "crit" => %{"op" => ">=", "value" => 1}}
          },
          %{
            "id" => "decide",
            "kind" => "decision_table",
            "config" => %{
              "inputs" => [
                %{"key" => "fresh", "field" => "status"},
                %{"key" => "paused", "field" => "status"}
              ],
              "rules" => [
                %{
                  "id" => "paused",
                  "match" => %{"paused" => "down"},
                  "status" => "down",
                  "verdict" => "guests_paused",
                  "summary" => "Paused guest detected"
                },
                %{
                  "id" => "ok",
                  "match" => %{"fresh" => "healthy", "paused" => "healthy"},
                  "status" => "healthy",
                  "verdict" => "no_paused_guests",
                  "summary" => "Healthy"
                }
              ]
            }
          },
          %{"id" => "out_1", "kind" => "alert_output", "config" => %{}}
        ],
        edges: [
          %{"source" => "fresh_guests", "target" => "assert_fresh"},
          %{"source" => "paused_guests", "target" => "assert_paused"},
          %{"source" => "assert_fresh", "target" => "decide", "target_handle" => "in:fresh"},
          %{"source" => "assert_paused", "target" => "decide", "target_handle" => "in:paused"},
          %{"source" => "decide", "target" => "out_1"}
        ]
      }

      one_paused_runner = fn q, _opts ->
        if String.contains?(q, "status:paused") do
          {:ok,
           %{
             rows: [
               %{
                 "payload" => %{
                   "device_uid" => guest_uid,
                   "host_name" => "pve02",
                   "name" => "k8s-cp2-worker1"
                 }
               }
             ]
           }}
        else
          {:ok,
           %{
             rows: [
               %{
                 "payload" => %{
                   "device_uid" => other_uid,
                   "host_name" => "pve01",
                   "name" => "unrelated-vm"
                 }
               }
             ]
           }}
        end
      end

      assert {:ok, single_res} =
               DAGEngine.evaluate_target(
                 check,
                 %{"target_key" => "singleton"},
                 srql_runner: one_paused_runner
               )

      assert single_res.observed_device_uid == guest_uid
      assert single_res.target_context == %{hostname: "pve02", resource_name: "k8s-cp2-worker1"}

      two_paused_runner = fn q, _opts ->
        if String.contains?(q, "status:paused") do
          {:ok,
           %{
             rows: [
               %{"payload" => %{"device_uid" => guest_uid, "host_name" => "pve02"}},
               %{"payload" => %{"device_uid" => other_uid, "host_name" => "pve03"}}
             ]
           }}
        else
          {:ok, %{rows: [%{"payload" => %{"device_uid" => other_uid}}]}}
        end
      end

      assert {:ok, multi_res} =
               DAGEngine.evaluate_target(
                 check,
                 %{"target_key" => "singleton"},
                 srql_runner: two_paused_runner
               )

      assert is_nil(multi_res.observed_device_uid)
      assert multi_res.target_context == %{}
    end
  end
end
