defmodule ServiceRadarWebNG.Dashboards.FrameRunnerTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Dashboards.FrameRunner

  @moduletag :db_free

  defmodule MutatingSRQL do
    @moduledoc """
    Returns the same NUMBER of rows every call, with different values.

    This is the shape that defeated change detection: id, encoding, status, query
    and row count are all stable, so nothing the client could see moved.
    """
    def query("in:devices", opts) do
      limit = Map.fetch!(opts, :limit)
      n = :counters.add(counter(), 1, 1) && :counters.get(counter(), 1)

      {:ok,
       %{
         "results" => [%{"id" => 1, "last_seen" => "2026-09-23T00:00:#{:io_lib.format(~c"~2..0B", [rem(n, 60)])}Z"}],
         "pagination" => %{"limit" => limit}
       }}
    end

    def counter do
      case :persistent_term.get({__MODULE__, :counter}, nil) do
        nil ->
          ref = :counters.new(1, [])
          :persistent_term.put({__MODULE__, :counter}, ref)
          ref

        ref ->
          ref
      end
    end
  end

  defmodule FakeSRQL do
    @moduledoc false
    def query("in:devices", opts) do
      limit = Map.fetch!(opts, :limit)

      {:ok,
       %{
         "results" => Enum.map(1..limit, &%{"id" => &1}),
         "pagination" => %{"limit" => limit},
         "schema" => %{"columns" => ["id"]}
       }}
    end

    def query("bad", _opts), do: {:error, :bad_query}

    def query("in:security_findings", _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "id" => "finding-1",
             "metadata" => %{"service_radar" => %{"source_type" => "falco"}},
             "observables" => [%{"name" => "unused"}],
             "actor" => %{"name" => "unused"},
             "src_endpoint" => %{"ip" => "10.0.2.11"},
             "dst_endpoint" => %{"ip" => "192.0.2.20"},
             "raw_data" =>
               Jason.encode!(%{
                 "output_fields" => %{"k8s.node.name" => "k8s-cp3-worker1"},
                 "correlation" => %{"host_ip" => "10.0.2.11"}
               })
           }
         ]
       }}
    end

    def query("in:events falco-sidekick", _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "id" => "falco-1",
             "raw_data" => %{
               "custom_fields" => %{"serviceradar.agent_id" => "agent-k8s-cp3-worker1"},
               "templated_fields" => %{"k8s.node.name" => "k8s-cp3-worker1"}
             }
           }
         ]
       }}
    end

    def query("in:events bumblebee", _opts) do
      {:ok,
       %{
         "results" => [
           %{
             "id" => "bumblebee-1",
             "raw_data" => %{
               "metadata" => %{
                 "service_radar" => %{
                   "agent_id" => "agent-sr-test-pve04",
                   "device_uid" => "sr:2a4f3940-be57-4a79-b4a5-2a1ea096d02f"
                 }
               },
               "device" => %{"name" => "agent-sr-test-pve04"}
             }
           }
         ]
       }}
    end
  end

  defmodule FakeDeviceResolver do
    @moduledoc false

    def resolve(%{hostname: "k8s-cp3-worker1", ip: "10.0.2.11"}) do
      "sr:9a6211a0-46d9-4986-988d-01e14d886e40"
    end

    def resolve(_candidate), do: nil
  end

  defmodule FakeArrowSRQL do
    @moduledoc false

    def query(_query, _opts), do: {:error, :json_should_not_run}

    def query_arrow("in:devices", opts) do
      limit = Map.fetch!(opts, :limit)

      {:ok,
       %{
         payload: "arrow-ipc:#{limit}",
         schema: %{"columns" => ["id"]},
         pagination: %{"limit" => limit}
       }}
    end
  end

  defmodule FakeCursorSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      {:ok,
       %{
         "results" => [
           %{
             "query" => query,
             "cursor" => Map.get(opts, :cursor),
             "limit" => Map.get(opts, :limit)
           }
         ],
         "pagination" => %{
           "next_cursor" => "next-token",
           "prev_cursor" => Map.get(opts, :cursor),
           "limit" => Map.get(opts, :limit)
         }
       }}
    end
  end

  # Like FakeCursorSRQL but completes in one page (no next_cursor).
  # Used for tests that want to observe what cursor the first call receives
  # without triggering the auto-pagination loop.
  defmodule FakeOneShotCursorSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      {:ok,
       %{
         "results" => [
           %{
             "query" => query,
             "cursor" => Map.get(opts, :cursor),
             "limit" => Map.get(opts, :limit)
           }
         ],
         "pagination" => %{
           "limit" => Map.get(opts, :limit)
         }
       }}
    end
  end

  # Returns two pages: first page (no cursor) → 3 rows + next_cursor,
  # second page (cursor present) → 2 rows + no next_cursor.
  defmodule FakePaginatedSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      case Map.get(opts, :cursor) do
        nil ->
          {:ok,
           %{
             "results" => [
               %{"q" => query, "page" => 1, "n" => 1},
               %{"q" => query, "page" => 1, "n" => 2},
               %{"q" => query, "page" => 1, "n" => 3}
             ],
             "pagination" => %{"next_cursor" => "page-2", "limit" => Map.get(opts, :limit)}
           }}

        "page-2" ->
          {:ok,
           %{
             "results" => [%{"q" => query, "page" => 2, "n" => 1}, %{"q" => query, "page" => 2, "n" => 2}],
             "pagination" => %{"limit" => Map.get(opts, :limit)}
           }}
      end
    end
  end

  # Returns one page of 3 rows with a next_cursor, then errors on the second page.
  defmodule FakePartialErrorSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      case Map.get(opts, :cursor) do
        nil ->
          {:ok,
           %{
             "results" => [
               %{"q" => query, "page" => 1, "n" => 1},
               %{"q" => query, "page" => 1, "n" => 2},
               %{"q" => query, "page" => 1, "n" => 3}
             ],
             "pagination" => %{"next_cursor" => "page-2", "limit" => Map.get(opts, :limit)}
           }}

        "page-2" ->
          {:error, :srql_unavailable}
      end
    end
  end

  # Returns one page of 2 rows + next_cursor, then a zero-row page with another cursor.
  # The zero-row page must stop pagination rather than looping forever.
  defmodule FakeZeroRowPageSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      case Map.get(opts, :cursor) do
        nil ->
          {:ok,
           %{
             "results" => [%{"q" => query, "page" => 1, "n" => 1}, %{"q" => query, "page" => 1, "n" => 2}],
             "pagination" => %{"next_cursor" => "page-2", "limit" => Map.get(opts, :limit)}
           }}

        "page-2" ->
          {:ok,
           %{
             "results" => [],
             "pagination" => %{"next_cursor" => "page-3", "limit" => Map.get(opts, :limit)}
           }}
      end
    end
  end

  # Returns one page of 2 rows with next_cursor, then a non-list (bare map) response.
  defmodule FakeNonListPageSRQL do
    @moduledoc false

    def query(query, opts) when is_binary(query) do
      case Map.get(opts, :cursor) do
        nil ->
          {:ok,
           %{
             "results" => [%{"q" => query, "n" => 1}, %{"q" => query, "n" => 2}],
             "pagination" => %{"next_cursor" => "page-2", "limit" => Map.get(opts, :limit)}
           }}

        "page-2" ->
          {:ok, %{"error" => "unexpected_format"}}
      end
    end
  end

  defmodule FakeConcurrentSRQL do
    @moduledoc false

    def query("blocking:" <> id, %{scope: parent}) do
      send(parent, {:frame_started, id, self()})

      receive do
        {:continue_frame, ^id} ->
          {:ok, %{"results" => [%{"id" => id}]}}
      end
    end

    def query("never_returns", %{scope: parent}) do
      send(parent, {:frame_started, "timeout", self()})
      Process.sleep(:infinity)
    end
  end

  defmodule RealArrowFallbackSRQL do
    @moduledoc false

    def query_arrow(query, opts), do: ServiceRadarWebNG.SRQL.query_arrow(query, opts)

    def query(query, opts) do
      {:ok,
       %{
         "results" => [%{"type" => "authored", "query" => query, "scope" => Map.get(opts, :scope)}],
         "pagination" => %{"next_cursor" => nil, "previous_cursor" => nil}
       }}
    end
  end

  test "falls back to bounded JSON rows when Arrow IPC is not available" do
    frames = [
      %{
        "id" => "devices",
        "query" => "in:devices",
        "encoding" => "arrow_ipc",
        "limit" => 3
      }
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "ok",
               "requested_encoding" => "arrow_ipc",
               "encoding" => "json_rows",
               "limit" => 3,
               "schema" => %{"columns" => ["id"]},
               "results" => [%{"id" => 1}, %{"id" => 2}, %{"id" => 3}]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)
  end

  test "falls back to JSON rows when real SRQL.query_arrow/2 refuses Arrow for every dashboards entity name" do
    scope = %ServiceRadarWebNG.Accounts.Scope{user: nil, permissions: MapSet.new()}

    for entity <- ~w(dashboards dashboard authored_dashboards authored_dashboard) do
      query = "in:#{entity} limit:5"

      frames = [
        %{
          "id" => "dashboards",
          "query" => query,
          "encoding" => "arrow_ipc",
          "limit" => 5
        }
      ]

      assert [
               %{
                 "id" => "dashboards",
                 "status" => "ok",
                 "requested_encoding" => "arrow_ipc",
                 "encoding" => "json_rows",
                 "results" => [%{"type" => "authored", "query" => ^query, "scope" => ^scope}]
               }
             ] = FrameRunner.run(frames, scope, srql_module: RealArrowFallbackSRQL)
    end
  end

  test "returns Arrow IPC frame payloads when the SRQL module supports them" do
    frames = [
      %{
        "id" => "devices",
        "query" => "in:devices",
        "encoding" => "arrow_ipc",
        "limit" => 3
      }
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "ok",
               "requested_encoding" => "arrow_ipc",
               "encoding" => "arrow_ipc",
               "payload_encoding" => "base64",
               "payload" => payload,
               "byte_length" => 11,
               "results" => [],
               "schema" => %{"columns" => ["id"]},
               "pagination" => %{"limit" => 3}
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeArrowSRQL)

    assert Base.decode64!(payload) == "arrow-ipc:3"
  end

  test "returns per-frame errors without failing all frames" do
    frames = [
      %{"id" => "bad", "query" => "bad", "encoding" => "json_rows"},
      %{"id" => "ok", "query" => "in:devices", "encoding" => "json_rows", "limit" => 1}
    ]

    assert [
             %{"id" => "bad", "status" => "error", "error" => ":bad_query", "results" => []},
             %{"id" => "ok", "status" => "ok", "results" => [%{"id" => 1}]}
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)
  end

  test "runs frames concurrently while preserving manifest order" do
    parent = self()

    frames = [
      %{"id" => "first", "query" => "blocking:first", "encoding" => "json_rows", "limit" => 1},
      %{"id" => "second", "query" => "blocking:second", "encoding" => "json_rows", "limit" => 1}
    ]

    task =
      Task.async(fn ->
        FrameRunner.run(frames, parent, srql_module: FakeConcurrentSRQL, max_concurrency: 2)
      end)

    assert_receive {:frame_started, "first", first_pid}
    assert_receive {:frame_started, "second", second_pid}

    send(second_pid, {:continue_frame, "second"})
    send(first_pid, {:continue_frame, "first"})

    assert [
             %{"id" => "first", "status" => "ok", "results" => [%{"id" => "first"}]},
             %{"id" => "second", "status" => "ok", "results" => [%{"id" => "second"}]}
           ] = Task.await(task)
  end

  test "returns a timeout error frame for an individual slow frame" do
    parent = self()

    frames = [
      %{"id" => "slow", "query" => "never_returns", "encoding" => "json_rows", "limit" => 1},
      %{"id" => "ok", "query" => "blocking:ok", "encoding" => "json_rows", "limit" => 1}
    ]

    task =
      Task.async(fn ->
        FrameRunner.run(frames, parent,
          srql_module: FakeConcurrentSRQL,
          max_concurrency: 2,
          frame_timeout_ms: 25
        )
      end)

    assert_receive {:frame_started, "timeout", _slow_pid}
    assert_receive {:frame_started, "ok", ok_pid}

    send(ok_pid, {:continue_frame, "ok"})

    assert [
             %{
               "id" => "slow",
               "status" => "error",
               "error" => ":frame_timeout",
               "error_code" => "query_failed",
               "results" => []
             },
             %{"id" => "ok", "status" => "ok", "results" => [%{"id" => "ok"}]}
           ] = Task.await(task)
  end

  test "enriches event frames with resolved inventory device UIDs" do
    frames = [
      %{"id" => "findings", "query" => "in:security_findings", "encoding" => "json_rows", "limit" => 1}
    ]

    assert [
             %{
               "id" => "findings",
               "status" => "ok",
               "results" => [
                 %{
                   "id" => "finding-1",
                   "resolved_device_uid" => "sr:9a6211a0-46d9-4986-988d-01e14d886e40"
                 }
               ]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL, device_resolver: FakeDeviceResolver)
  end

  test "projects dashboard frame fields after event enrichment" do
    frames = [
      %{
        "id" => "findings",
        "query" => "in:security_findings",
        "encoding" => "json_rows",
        "limit" => 1,
        "fields" => ["id", "metadata"]
      }
    ]

    assert [
             %{
               "id" => "findings",
               "status" => "ok",
               "results" => [
                 %{
                   "id" => "finding-1",
                   "metadata" => %{"service_radar" => %{"source_type" => "falco"}},
                   "resolved_device_uid" => "sr:9a6211a0-46d9-4986-988d-01e14d886e40"
                 } = row
               ]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL, device_resolver: FakeDeviceResolver)

    refute Map.has_key?(row, "raw_data")
    refute Map.has_key?(row, "observables")
    refute Map.has_key?(row, "actor")
    refute Map.has_key?(row, "src_endpoint")
    refute Map.has_key?(row, "dst_endpoint")
  end

  test "uses Falcosidekick custom and templated fields for device resolution" do
    frames = [
      %{"id" => "falco", "query" => "in:events falco-sidekick", "encoding" => "json_rows", "limit" => 1}
    ]

    resolver = fn
      %{agent_id: "agent-k8s-cp3-worker1", hostname: "k8s-cp3-worker1"} ->
        "sr:falco-node"

      _candidate ->
        nil
    end

    assert [
             %{
               "id" => "falco",
               "status" => "ok",
               "results" => [
                 %{"id" => "falco-1", "resolved_device_uid" => "sr:falco-node"}
               ]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL, device_resolver: resolver)
  end

  test "uses map raw_data metadata from add-on events for device resolution" do
    frames = [
      %{"id" => "bumblebee", "query" => "in:events bumblebee", "encoding" => "json_rows", "limit" => 1}
    ]

    resolver = fn %{device_uid: device_uid} -> device_uid end

    assert [
             %{
               "id" => "bumblebee",
               "status" => "ok",
               "results" => [
                 %{
                   "id" => "bumblebee-1",
                   "resolved_device_uid" => "sr:2a4f3940-be57-4a79-b4a5-2a1ea096d02f"
                 }
               ]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL, device_resolver: resolver)
  end

  test "preserves explicit optional frame metadata" do
    frames = [
      %{"id" => "optional", "query" => "in:devices", "encoding" => "json_rows", "limit" => 1, "required" => false}
    ]

    assert [%{"id" => "optional", "required" => false}] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)
  end

  test "caps frame count; rows reflect what SRQL returns within the page size" do
    frames =
      for index <- 1..20 do
        %{"id" => "f#{index}", "query" => "in:devices", "encoding" => "json_rows", "limit" => 10_000}
      end

    results = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)

    # Max 12 frames processed regardless of how many are declared.
    assert length(results) == 12
    # FakeSRQL fills one page of @max_page_size rows with no next_cursor,
    # so each frame carries exactly one page worth of results.
    assert Enum.all?(results, &(length(&1["results"]) == 2_000))
  end

  test "forwards a frame cursor into the SRQL query opts" do
    frames = [
      %{
        "id" => "results",
        "query" => "in:composite_results sort:device_uid:asc limit:200",
        "encoding" => "json_rows",
        "limit" => 200,
        "cursor" => "page-two"
      }
    ]

    assert [
             %{
               "id" => "results",
               "status" => "ok",
               "results" => [%{"cursor" => "page-two", "limit" => 200}],
               "pagination" => %{"next_cursor" => "next-token", "prev_cursor" => "page-two"}
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeCursorSRQL)
  end

  test "omits cursor from SRQL opts when the frame does not name one" do
    frames = [
      %{"id" => "results", "query" => "in:composite_results limit:200", "encoding" => "json_rows", "limit" => 200}
    ]

    assert [
             %{
               "results" => [%{"cursor" => nil, "limit" => 200}]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeOneShotCursorSRQL)
  end

  test "auto-paginates frames that have no explicit cursor" do
    frames = [
      %{"id" => "devices", "query" => "in:devices type:camera", "encoding" => "json_rows", "limit" => 10}
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "ok",
               "results" => results
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakePaginatedSRQL)

    assert length(results) == 5
    assert Enum.count(results, &(&1["page"] == 1)) == 3
    assert Enum.count(results, &(&1["page"] == 2)) == 2
  end

  test "returns partial status and truncated flag when mid-pagination SRQL error occurs" do
    frames = [
      %{"id" => "devices", "query" => "in:devices type:camera", "encoding" => "json_rows", "limit" => 10}
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "partial",
               "truncated" => true,
               "results" => results
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakePartialErrorSRQL)

    assert length(results) == 3
    assert Enum.all?(results, &(&1["page"] == 1))
  end

  test "stops pagination when SRQL returns zero rows with a next_cursor" do
    frames = [
      %{"id" => "devices", "query" => "in:devices", "encoding" => "json_rows", "limit" => 100}
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "ok",
               "results" => results
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeZeroRowPageSRQL)

    assert length(results) == 2
    assert Enum.all?(results, &(&1["page"] == 1))
  end

  test "returns partial status and truncated flag when mid-pagination non-list response occurs after rows are accumulated" do
    frames = [
      %{"id" => "devices", "query" => "in:devices", "encoding" => "json_rows", "limit" => 100}
    ]

    assert [
             %{
               "id" => "devices",
               "status" => "partial",
               "truncated" => true,
               "results" => results
             }
           ] = FrameRunner.run(frames, :scope, srql_module: FakeNonListPageSRQL)

    assert length(results) == 2
  end

  test "security findings source probes are optional and carry explicit time windows and class fields" do
    manifest_path =
      Path.expand("../../../priv/dashboard-packages/security-findings/manifest.json", __DIR__)

    manifest = manifest_path |> File.read!() |> Jason.decode!()

    source_probe_ids =
      manifest["data_frames"]
      |> Enum.filter(fn frame -> String.ends_with?(frame["id"], "_latest") end)
      |> Enum.map(& &1["id"])

    assert source_probe_ids == [
             "trivy_findings_latest",
             "trivy_scan_latest",
             "bumblebee_findings_latest",
             "bumblebee_scan_latest",
             "falco_findings_latest",
             "endpoint_inventory_findings_latest",
             "powerdns_dns_latest"
           ]

    assert Enum.all?(manifest["data_frames"], fn frame ->
             id = frame["id"]
             query = frame["query"]
             fields = frame["fields"] || []

             assert query =~ ~r/\btime:last_(24h|7d)\b/,
                    "expected explicit time window on #{id}, got: #{inspect(query)}"

             assert "class_uid" in fields,
                    "expected class_uid in projected fields for #{id}"

             if Enum.member?(source_probe_ids, id) do
               frame["required"] == false
             else
               true
             end
           end)
  end

  test "falls back to non-canonical device.uid as hostname during event enrichment" do
    defmodule NonCanonicalDeviceSRQL do
      @moduledoc false
      def query("in:security_findings time:last_7d", _opts) do
        {:ok,
         %{
           "results" => [
             %{
               "id" => "anomaly-1",
               "device" => %{"uid" => "pve01"}
             }
           ]
         }}
      end
    end

    resolver = fn
      %{hostname: "pve01"} -> "sr:4594b246-696c-4292-ba5c-f4a86614beb7"
      _ -> nil
    end

    frames = [
      %{
        "id" => "findings",
        "query" => "in:security_findings time:last_7d",
        "encoding" => "json_rows",
        "limit" => 1
      }
    ]

    assert [
             %{
               "id" => "findings",
               "status" => "ok",
               "results" => [
                 %{
                   "id" => "anomaly-1",
                   "resolved_device_uid" => "sr:4594b246-696c-4292-ba5c-f4a86614beb7"
                 }
               ]
             }
           ] = FrameRunner.run(frames, :scope, srql_module: NonCanonicalDeviceSRQL, device_resolver: resolver)
  end

  describe "frame freshness identity" do
    test "a frame carrying fresh rows is stamped with refreshed_at, checked_at and content_hash" do
      frames = [%{"id" => "devices", "query" => "in:devices", "limit" => 2}]

      [frame] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)

      assert frame["status"] == "ok"
      assert is_binary(frame["refreshed_at"]), "fresh rows must carry refreshed_at"
      assert is_binary(frame["checked_at"]), "every frame must carry checked_at"
      assert is_binary(frame["content_hash"]), "fresh rows must carry content_hash"
      assert {:ok, _, _} = DateTime.from_iso8601(frame["refreshed_at"])
    end

    test "content_hash moves when row VALUES change even though nothing else does" do
      # The production defect: the SDK's frameDigest reads id, encoding, row_count,
      # refreshed_at, generated_at, status and query — never row data. With none of
      # those moving, a json_rows digest was a constant and refreshes were discarded.
      frames = [%{"id" => "devices", "query" => "in:devices", "limit" => 1}]

      [first] = FrameRunner.run(frames, :scope, srql_module: MutatingSRQL)
      [second] = FrameRunner.run(frames, :scope, srql_module: MutatingSRQL)

      # Everything the old digest could see is identical...
      assert first["id"] == second["id"]
      assert first["encoding"] == second["encoding"]
      assert first["status"] == second["status"]
      assert first["query"] == second["query"]
      assert length(first["results"]) == length(second["results"])

      # ...but the rows differ, so the hash must differ.
      refute first["results"] == second["results"]

      refute first["content_hash"] == second["content_hash"],
             "content_hash must distinguish frames whose rows changed"
    end

    test "an errored frame is checked but not stamped fresh" do
      # It has no rows of its own to timestamp. The channel may merge the previous
      # frame's rows in and is responsible for carrying that frame's refreshed_at —
      # stamping "now" here would report stale rows as fresh.
      frames = [%{"id" => "broken", "query" => "bad"}]

      [frame] = FrameRunner.run(frames, :scope, srql_module: FakeSRQL)

      assert frame["status"] == "error"
      assert is_binary(frame["checked_at"]), "a failed check is still a check"

      refute Map.has_key?(frame, "refreshed_at"),
             "an errored frame must not claim freshly-refreshed rows"
    end
  end

  describe "cursor direction" do
    defmodule DirectionSRQL do
      @moduledoc false
      def query("in:devices", opts) do
        {:ok, %{"results" => [%{"direction" => Map.get(opts, :direction)}], "pagination" => %{}}}
      end
    end

    test "a backward page request reaches SRQL as a direction" do
      # srql_query_opts/3 never passed :direction while SRQL.query/2 reads it, so
      # prev() re-fetched the NEXT page.
      frames = [%{"id" => "devices", "query" => "in:devices", "cursor" => "c1", "direction" => "prev"}]

      [frame] = FrameRunner.run(frames, :scope, srql_module: DirectionSRQL)

      assert [%{"direction" => "prev"}] = frame["results"]
    end

    test "omitting a direction leaves it unset, as before" do
      frames = [%{"id" => "devices", "query" => "in:devices", "cursor" => "c1"}]

      [frame] = FrameRunner.run(frames, :scope, srql_module: DirectionSRQL)

      assert [%{"direction" => nil}] = frame["results"]
    end
  end

  describe "nested field projection" do
    defmodule NestedRowSRQL do
      @moduledoc false
      def query("in:devices", _opts) do
        {:ok,
         %{
           "results" => [
             %{
               "uid" => "device-1",
               "hostname" => "cam-01.example.com",
               "ip" => "192.0.2.10",
               "dotted.name" => "top-level value",
               "metadata" => %{
                 "site" => "site-a",
                 "flag" => true,
                 "sweep_count" => 7,
                 "nested" => %{"deep" => "kept", "other" => "dropped"}
               },
               "switch_port_attachment" => %{"switch_hostname" => "sw-01.example.com", "port" => "1/0/1"}
             }
           ],
           "pagination" => %{"limit" => 1}
         }}
      end
    end

    defmodule VolatileMetadataSRQL do
      @moduledoc """
      Every call returns the same site and a different sweep counter, the shape of
      a metadata column with one key rewritten on every sweep.
      """
      def query("in:devices", _opts) do
        n = :counters.add(counter(), 1, 1) && :counters.get(counter(), 1)

        {:ok,
         %{
           "results" => [%{"uid" => "device-1", "metadata" => %{"site" => "site-a", "sweep_count" => n}}],
           "pagination" => %{"limit" => 1}
         }}
      end

      def counter do
        case :persistent_term.get({__MODULE__, :counter}, nil) do
          nil ->
            ref = :counters.new(1, [])
            :persistent_term.put({__MODULE__, :counter}, ref)
            ref

          ref ->
            ref
        end
      end
    end

    test "a dotted field keeps only that key, at the same nesting" do
      frame = project(["uid", "metadata.site", "metadata.flag", "switch_port_attachment.switch_hostname"])

      assert frame["status"] == "ok"

      assert frame["results"] == [
               %{
                 "uid" => "device-1",
                 "metadata" => %{"site" => "site-a", "flag" => true},
                 "switch_port_attachment" => %{"switch_hostname" => "sw-01.example.com"}
               }
             ]
    end

    test "a path deeper than one level keeps its full nesting" do
      assert project(["metadata.nested.deep"])["results"] == [%{"metadata" => %{"nested" => %{"deep" => "kept"}}}]
    end

    test "a path that does not resolve is omitted and leaves no empty parent" do
      frame = project(["uid", "metadata.missing", "hostname.part", "absent.key", "metadata."])

      assert frame["results"] == [%{"uid" => "device-1"}]
    end

    test "the whole column wins over a dotted child, in either order" do
      [%{"metadata" => whole}] = project(["metadata"])["results"]

      assert project(["metadata.site", "metadata"])["results"] == [%{"metadata" => whole}]
      assert project(["metadata", "metadata.site"])["results"] == [%{"metadata" => whole}]
      assert Map.has_key?(whole, "sweep_count")
    end

    test "an exact top-level key containing a dot still projects whole" do
      assert project(["dotted.name"])["results"] == [%{"dotted.name" => "top-level value"}]
    end

    test "content_hash ignores a changing key the frame did not ask for" do
      narrow_first = project(["uid", "metadata.site"], VolatileMetadataSRQL)
      narrow_second = project(["uid", "metadata.site"], VolatileMetadataSRQL)

      assert narrow_first["content_hash"] == narrow_second["content_hash"]

      wide_first = project(["uid", "metadata"], VolatileMetadataSRQL)
      wide_second = project(["uid", "metadata"], VolatileMetadataSRQL)

      refute wide_first["results"] == wide_second["results"]

      refute wide_first["content_hash"] == wide_second["content_hash"],
             "the whole column carries the moving key, so its hash must move"
    end
  end

  describe "georeferenced in:devices dashboard frame projection" do
    defmodule TranslatedDeviceGeoSRQL do
      @moduledoc false

      alias ServiceRadarSRQL.Native
      alias ServiceRadarWebNG.SRQL.Results

      @columns [
        "uid",
        "hostname",
        "ip",
        "is_available",
        "location",
        "latitude",
        "longitude",
        "site_code",
        "site_name",
        "location_source",
        "location_pinned",
        "has_location"
      ]

      @rows [
        [
          "sr:bb-eq-1",
          "bb-eq-1.example.net",
          "192.0.2.10",
          true,
          %{"type" => "Point", "coordinates" => [30.125, 0.0]},
          0.0,
          30.125,
          "EQ1",
          "Equatorial POP",
          "manual",
          true,
          true
        ]
      ]

      def query(query_text, _opts) do
        {:ok, json} = Native.translate(query_text, 500, nil, nil, nil)
        translation = json |> Jason.decode!() |> Map.put("_redact", false)
        result = %Postgrex.Result{columns: @columns, rows: @rows, num_rows: 1}
        Results.build_response(translation, result)
      end

      def query_arrow(query_text, _opts) do
        {:ok, json} = Native.translate(query_text, 500, nil, nil, nil)
        translation = Jason.decode!(json)
        result = %Postgrex.Result{columns: @columns, rows: @rows, num_rows: 1}

        with {:ok, payload} <- Results.encode_result_arrow(result, query_text, & &1) do
          {:ok,
           %{
             payload: payload,
             schema: %{"columns" => @columns},
             pagination: Map.get(translation, "pagination", %{})
           }}
        end
      end
    end

    test "translated in:devices SQL projects geo columns for both JSON dashboard frames and Arrow IPC" do
      query = "in:devices has_location:true limit:500"
      assert {:ok, translated_json} = ServiceRadarSRQL.Native.translate(query, 500, nil, nil, nil)
      assert %{"sql" => sql} = Jason.decode!(translated_json)

      for alias_name <- ~w(location latitude longitude site_code site_name location_source location_pinned has_location) do
        assert sql =~ ~s(AS "#{alias_name}")
      end

      fields = ~w(uid hostname ip is_available site_code site_name latitude longitude location_source location_pinned)

      [json_frame] =
        FrameRunner.run(
          [
            %{
              "id" => "devices",
              "query" => query,
              "encoding" => "json_rows",
              "limit" => 500,
              "fields" => fields
            }
          ],
          :scope,
          srql_module: TranslatedDeviceGeoSRQL
        )

      assert json_frame["status"] == "ok"

      assert json_frame["results"] == [
               %{
                 "uid" => "sr:bb-eq-1",
                 "hostname" => "bb-eq-1.example.net",
                 "ip" => "192.0.2.10",
                 "is_available" => true,
                 "site_code" => "EQ1",
                 "site_name" => "Equatorial POP",
                 "latitude" => 0.0,
                 "longitude" => 30.125,
                 "location_source" => "manual",
                 "location_pinned" => true
               }
             ]

      [arrow_frame] =
        FrameRunner.run(
          [
            %{
              "id" => "devices",
              "query" => query,
              "encoding" => "arrow_ipc",
              "limit" => 500
            }
          ],
          :scope,
          srql_module: TranslatedDeviceGeoSRQL
        )

      assert arrow_frame["status"] == "ok"
      assert arrow_frame["encoding"] == "arrow_ipc"
      assert <<"ARROW1", _::binary>> = Base.decode64!(arrow_frame["payload"])

      assert Enum.all?(
               ~w(location latitude longitude site_code site_name location_source location_pinned has_location),
               &(&1 in arrow_frame["schema"]["columns"])
             )
    end
  end

  defp project(fields, srql_module \\ __MODULE__.NestedRowSRQL) do
    frames = [%{"id" => "devices", "query" => "in:devices", "limit" => 1, "fields" => fields}]
    [frame] = FrameRunner.run(frames, :scope, srql_module: srql_module)
    frame
  end
end
