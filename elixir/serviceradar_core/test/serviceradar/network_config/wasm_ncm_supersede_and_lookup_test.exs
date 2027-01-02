defmodule ServiceRadar.NetworkConfig.WasmNcmSupersedeAndLookupTest do
  use ExUnit.Case, async: true

  alias Serviceradar.Metric.V1.MetricBatch
  alias ServiceRadar.NetworkConfig.PluginIngestor
  alias ServiceRadar.NetworkConfig.PluginIngestor.DeviceLookup
  alias ServiceRadar.NetworkConfig.PluginIngestor.SupersedeCheck
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.Plugins.PluginPackage

  @body "interface GigabitEthernet0/1\n ip address 192.0.2.1 255.255.255.0\n"
  @sha256 :sha256 |> :crypto.hash(@body) |> Base.encode16(case: :lower)
  @attempt "0123456789abcdef0123456789abcdef"
  @pkg_id "00000000-0000-4000-8000-000000000701"
  @assign_id "00000000-0000-4000-8000-000000000702"

  defp ncm_key(kind) do
    "agent-artifacts/agent-01/#{@assign_id}/ncm-config/#{kind}/#{@attempt}"
  end

  defp ncm_batch(entries, extra_labels \\ %{}) do
    %{
      "status" => "OK",
      "labels" =>
        Map.merge(
          %{
            "kind" => "ncm_config_batch",
            "schema" => "serviceradar.ncm_config_batch.v1",
            "assignment_id" => @assign_id
          },
          extra_labels
        ),
      "details" => %{
        "schema" => "serviceradar.ncm_config_batch.v1",
        "complete" => true,
        "entries" => entries
      }
    }
  end

  defp attested_status do
    %{
      agent_id: "agent-01",
      plugin_provenance: %{
        "assignment_id" => @assign_id,
        "plugin_id" => "oxidized-ncm",
        "plugin_package_id" => @pkg_id
      }
    }
  end

  defp approved_pkg_loader do
    pkg = %PluginPackage{
      id: @pkg_id,
      plugin_id: "oxidized-ncm",
      status: :approved,
      approved_capabilities: ["artifact-staging:v1", "ncm-config-ingest:v1"],
      manifest: %{"capabilities" => ["artifact-staging:v1", "ncm-config-ingest:v1"]}
    }

    fn _prov, _actor -> {:ok, pkg} end
  end

  defmodule StubSrqlResolver do
    @moduledoc false
    def resolve([%{entity: "devices", query: query}], _opts) do
      send(self(), {:srql_query, query})

      if String.starts_with?(query, "(") do
        {:error, ["invalid parenthesized SRQL query"]}
      else
        {:ok, [%{rows: [%{"uid" => "sr:core-01.example.net", "ip" => "192.0.2.10"}]}]}
      end
    end
  end

  describe "DIRE device_lookup reconciliation and batch label isolation" do
    test "refuses conflicting or multi-match identifiers across all supplied tiers" do
      conflict_query = fn sql, _params ->
        cond do
          sql =~ "identifier_type = ANY" -> {:ok, %{rows: [["sr:device-a"]]}}
          sql =~ "hardware_serial" -> {:ok, %{rows: [["sr:device-b"]]}}
          true -> {:ok, %{rows: []}}
        end
      end

      assert {:error, :ncm_config_device_ambiguous} =
               DeviceLookup.resolve(
                 %{device_lookup: %{"external_device_id" => "ext-1", "serial" => "SN-2"}},
                 query_fn: conflict_query
               )

      multi_hostname_query = fn sql, _params ->
        cond do
          sql =~ "identifier_type = ANY" -> {:ok, %{rows: [["sr:device-a"]]}}
          sql =~ "lower(hostname)" -> {:ok, %{rows: [["sr:device-a"], ["sr:device-b"]]}}
          true -> {:ok, %{rows: []}}
        end
      end

      assert {:error, :ncm_config_device_ambiguous} =
               DeviceLookup.resolve(
                 %{
                   device_lookup: %{
                     "external_device_id" => "ext-1",
                     "hostname" => "dup-host.example.net"
                   }
                 },
                 query_fn: multi_hostname_query
               )

      consistent_query = fn sql, _params ->
        cond do
          sql =~ "identifier_type = ANY" -> {:ok, %{rows: [["sr:device-a"]]}}
          sql =~ "hardware_serial" -> {:ok, %{rows: [["sr:device-a"]]}}
          true -> {:ok, %{rows: []}}
        end
      end

      assert {:ok, "sr:device-a"} =
               DeviceLookup.resolve(
                 %{
                   device_lookup: %{
                     "external_device_id" => "ext-1",
                     "serial" => "SN-1",
                     "hostname" => "renamed.example.net"
                   }
                 },
                 query_fn: consistent_query
               )
    end

    test "batch-level device_uid label never overrides an entry's device_lookup" do
      key = ncm_key("running")

      entry = %{
        "device_lookup" => %{"serial" => "SN-ENTRY-99"},
        "config_kind" => "running",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      batch = ncm_batch([entry], %{"device_uid" => "sr:wrong-batch-level-uid"})
      parent = self()

      assert :ok =
               PluginIngestor.ingest(batch, attested_status(),
                 package_loader: approved_pkg_loader(),
                 device_resolver: fn %{"serial" => "SN-ENTRY-99"} ->
                   {:ok, "sr:entry-resolved"}
                 end,
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fn ^key -> {:ok, @body} end,
                 artifact_deleter: fn ^key -> :ok end,
                 submitter: fn attrs, _opts ->
                   send(parent, {:submitted_uid, attrs.device_uid})
                   {:ok, :created, %{id: "rev-entry"}, []}
                 end
               )

      assert_received {:submitted_uid, "sr:entry-resolved"}
    end
  end

  describe "native cut-over supersession and JetStream metric emission" do
    test "ties cut-over to capturing profile, matches valid SRQL, supports scoped_gnmi, and publishes MetricBatch" do
      profile_id = "00000000-0000-4000-8000-000000000801"
      other_profile_id = "00000000-0000-4000-8000-000000000802"

      gnmi_profile = %Profile{
        id: profile_id,
        name: "core-gnmi",
        enabled: true,
        target_query: "in:devices role:router",
        vendor_syntax: "arista_eos",
        transport: "gnmi",
        config_kinds: ["running"],
        gnmi_paths: ["/interfaces"],
        supersede_external_ncm: true
      }

      parent = self()

      assert {:ok, false} =
               SupersedeCheck.superseded?(
                 "sr:core-01.example.net",
                 :scoped_gnmi,
                 "wasm:oxidized-ncm",
                 capture_query_fn: fn _sql, _params -> {:ok, %{rows: [[other_profile_id]]}} end,
                 profiles_loader: fn -> {:ok, [gnmi_profile]} end,
                 srql_resolver: StubSrqlResolver
               )

      refute_received {:srql_query, _}

      assert {:ok, false} =
               SupersedeCheck.superseded?("sr:core-01.example.net", :running, "wasm:oxidized-ncm",
                 capture_query_fn: fn _sql, _params -> {:ok, %{rows: [[profile_id]]}} end,
                 profiles_loader: fn -> {:ok, [gnmi_profile]} end,
                 srql_resolver: StubSrqlResolver
               )

      request_fn = fn subject, body, _req_opts ->
        send(parent, {:published_metric, subject, MetricBatch.decode(body)})
        {:ok, %{body: Jason.encode!(%{"stream" => "metrics", "seq" => 1})}}
      end

      assert {:ok, true} =
               SupersedeCheck.superseded?(
                 "sr:core-01.example.net",
                 :scoped_gnmi,
                 "wasm:oxidized-ncm",
                 capture_query_fn: fn _sql, _params -> {:ok, %{rows: [[profile_id]]}} end,
                 profiles_loader: fn -> {:ok, [gnmi_profile]} end,
                 srql_resolver: StubSrqlResolver,
                 metric_publish_opts: [request: request_fn]
               )

      assert_received {:srql_query, "in:devices role:router"}

      assert_received {:published_metric, "metrics.ncm.external_ingest",
                       %MetricBatch{metrics: [metric]}}

      assert metric.name == "serviceradar.ncm.external_ingest.superseded"
      tags = Map.new(metric.tags, &{&1.key, &1.value})
      assert tags["device_uid"] == "sr:core-01.example.net"
      assert tags["config_kind"] == "scoped_gnmi"
      assert tags["source"] == "wasm:oxidized-ncm"

      key = ncm_key("scoped_gnmi")

      entry = %{
        "device_uid" => "sr:core-01.example.net",
        "config_kind" => "scoped_gnmi",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      assert :ok =
               PluginIngestor.ingest(ncm_batch([entry]), attested_status(),
                 package_loader: approved_pkg_loader(),
                 artifact_fetcher: fn ^key -> {:ok, @body} end,
                 artifact_deleter: fn ^key ->
                   send(parent, {:deleted, key})
                   :ok
                 end,
                 capture_query_fn: fn _sql, _params -> {:ok, %{rows: [[profile_id]]}} end,
                 profiles_loader: fn -> {:ok, [gnmi_profile]} end,
                 srql_resolver: StubSrqlResolver,
                 metric_publish_opts: [request: request_fn],
                 submitter: fn _attrs, _opts -> flunk("must not write superseded revision") end
               )

      assert_received {:deleted, ^key}
    end
  end
end
