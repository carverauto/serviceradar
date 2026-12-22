defmodule ServiceRadar.Edge.Projectors.WasmPluginResultTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.Projectors.WasmPluginResult
  alias Serviceradar.Edge.V1.EdgeOutputContractRef
  alias Serviceradar.Edge.V1.EdgeProducerContext
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.PluginContractPayloadV1
  alias Serviceradar.Edge.V1.PluginResultProvenanceV1
  alias Serviceradar.Edge.V1.WasmPluginResultBatchV1
  alias Serviceradar.Edge.V1.WasmPluginResultItemV1
  alias ServiceRadar.Infrastructure.Partition

  @moduletag :db_free

  @event_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000201")
  @assignment_id Ecto.UUID.dump!("3c9a1f7e-2b4d-4e8a-9c1b-5d6e7f8a9b01")
  @assignment_uuid "3c9a1f7e-2b4d-4e8a-9c1b-5d6e7f8a9b01"
  @network_scope_id Ecto.UUID.dump!("00000000-0000-4000-8000-000000000203")

  @testdata Path.expand("../../../../../../proto/edge/v1/testdata", __DIR__)
  @inventory_stream_fixtures ~w(
    plugin_inventory_stream_part1_body.bin
    plugin_inventory_stream_part2_body.bin
  )
  for file <- @inventory_stream_fixtures, do: @external_resource(Path.join(@testdata, file))

  defp record_from_body(body) do
    %WasmPluginResultBatchV1{results: results} = WasmPluginResultBatchV1.decode(body)
    %{build_record(results) | payload: body}
  end

  defp build_record(results, provenance_overrides \\ %{}) do
    provenance =
      struct(
        PluginResultProvenanceV1,
        Map.merge(
          %{
            assignment_id: @assignment_uuid,
            plugin_id: "axis-camera",
            plugin_package_id: "pkg-axis-camera-v2",
            plugin_version: "2.4.0",
            content_hash: String.duplicate("ab", 32)
          },
          provenance_overrides
        )
      )

    batch = %WasmPluginResultBatchV1{provenance: provenance, results: results}
    body = WasmPluginResultBatchV1.encode(batch)

    %EdgeRecordV1{
      event_id: @event_id,
      network_scope_id: @network_scope_id,
      payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
      compression: :EDGE_RECORD_COMPRESSION_NONE,
      projected_row_count: length(results),
      payload: body,
      output_contract: %EdgeOutputContractRef{
        contract_id: "serviceradar.plugin_results.batch",
        contract_version: 1
      },
      producer_context: %EdgeProducerContext{
        origin_principal_id: "agent-camera-edge-1",
        producer_assignment_id: @assignment_id,
        authority_epoch: 1
      }
    }
  end

  defp inventory_batch_item(descriptors, opts \\ []) do
    schema = Keyword.get(opts, :schema, "serviceradar.camera_descriptor.v1")
    schema_version = Keyword.get(opts, :schema_version, 1)

    entries =
      Enum.map(descriptors, fn
        raw when is_binary(raw) ->
          %PluginContractPayloadV1{
            schema: schema,
            schema_version: schema_version,
            payload_json: raw
          }

        map when is_map(map) ->
          %PluginContractPayloadV1{
            schema: schema,
            schema_version: schema_version,
            payload_json: Jason.encode!(map)
          }
      end)

    %WasmPluginResultItemV1{
      schema_version: 1,
      status: :PLUGIN_RESULT_STATUS_OK,
      summary: "inventory batch (#{length(entries)} camera descriptors)",
      observed_at_unix_nano: DateTime.to_unix(~U[2026-12-21 12:00:00Z], :nanosecond),
      service_name: "AXIS Camera Fleet",
      service_type: "plugin-inventory-batch",
      labels: %{
        "assignment_id" => @assignment_uuid,
        "plugin_id" => "axis-camera",
        "agent_id" => "agent-camera-edge-1",
        "generation" => "gen-synthetic-1"
      },
      camera_descriptors: entries
    }
  end

  defp publish_opts(extra \\ []) do
    Keyword.merge(
      [
        check_grant_fn: fn _assignment_id, _agent_id, _contract_id, _scope_id, _epoch -> :ok end,
        partition_lookup_fn: fn _scope_id -> {:ok, %Partition{slug: "default"}} end,
        agent_lookup_fn: fn _agent_id -> {:ok, nil} end
      ],
      extra
    )
  end

  test "projects multi-batch camera descriptors through StreamAddressReduction and Camera.InventoryIngestor" do
    parent = self()

    source_upsert = fn attrs, _actor ->
      send(parent, {:source_upsert, attrs})
      {:ok, %{id: Ecto.UUID.generate()}}
    end

    profile_upsert = fn attrs, _actor ->
      send(parent, {:profile_upsert, attrs})
      {:ok, attrs}
    end

    inventory_opts = [
      source_upsert: source_upsert,
      profile_upsert: profile_upsert,
      resolve_device_uid: fn _descriptor, _status, _actor -> nil end,
      device_sync: fn _descriptor, status, _observed_at, _actor ->
        send(parent, {:device_sync_status, status})
        :ok
      end
    ]

    for batch_idx <- 0..1 do
      descriptors =
        for i <- 1..25 do
          cam_num = batch_idx * 25 + i
          octet = rem(cam_num, 240) + 10

          %{
            "device_uid" => "sr:camera-stream-#{cam_num}",
            "vendor" => "axis",
            "camera_id" => "cam-stream-#{cam_num}",
            "display_name" => "Synthetic Stream Camera #{cam_num}",
            # Forged assignment id must be ignored in favor of host provenance.
            "discovery_assignment_id" => "99999999-9999-4999-8999-999999999999",
            "assigned_agent_id" => "agent-forged-#{cam_num}",
            "agentId" => "agent-forged-camel-#{cam_num}",
            "assigned_gateway_id" => "gateway-forged-#{cam_num}",
            "gatewayId" => "gateway-forged-camel-#{cam_num}",
            # Secret-bearing stream URL and bearer path alias must be reduced before persistence.
            "source_url" =>
              "rtsp://viewer:SecretPass#{cam_num}@192.0.2.#{octet}:554/axis-media/media.amp?token=tok#{cam_num}",
            "metadata" => %{
              "rtsp_alias" => "ForbiddenAlias#{cam_num}",
              "api_hint" => "https://admin:TopSecret@192.0.2.#{octet}/vapix"
            },
            "stream_profiles" => [
              %{
                "profile_name" => "main",
                "vendor_profile_id" => "main-h264",
                "source_url_override" => "rtsps://192.0.2.#{octet}:7441/BearerToken#{cam_num}",
                "rtsp_transport" => "tcp",
                "codec_hint" => "h264",
                "metadata" => %{
                  "rtsps_alias" => "BearerToken#{cam_num}",
                  "width" => 1920
                }
              }
            ]
          }
        end

      record = build_record([inventory_batch_item(descriptors)])
      assert {:ok, decoded} = WasmPluginResult.decode(record)

      assert :ok =
               WasmPluginResult.publish(
                 record,
                 decoded,
                 publish_opts(inventory_ingestor_opts: inventory_opts)
               )
    end

    sources =
      for _ <- 1..50 do
        assert_receive {:source_upsert, attrs}
        attrs
      end

    profiles =
      for _ <- 1..50 do
        assert_receive {:profile_upsert, attrs}
        attrs
      end

    assert length(sources) == 50

    for _ <- 1..50 do
      assert_receive {:device_sync_status, %{available: nil}}
    end

    assert length(profiles) == 50

    for source <- sources do
      assert source.discovery_assignment_id == @assignment_uuid
      assert source.assigned_agent_id == "agent-camera-edge-1"
      refute Map.has_key?(source, :assigned_gateway_id)
      refute Map.has_key?(source, :availability_status)
      refute Map.has_key?(source, :availability_reason)
      refute Map.has_key?(source, :source_url)
      refute Map.has_key?(source.metadata, "rtsp_alias")
      refute inspect(source) =~ "SecretPass"
      refute inspect(source) =~ "TopSecret"
      refute inspect(source) =~ "ForbiddenAlias"
      refute inspect(source) =~ "axis-media/media.amp"
      assert source.metadata["api_hint"] =~ ~r/^https:\/\/192\.0\.2\.\d+\/vapix$/
    end

    for profile <- profiles do
      assert profile.profile_name == "main"
      assert profile.source_origin =~ ~r/^rtsps:\/\/192\.0\.2\.\d+:7441$/
      assert profile.metadata == %{"width" => 1920}
      refute Map.has_key?(profile, :source_url_override)
      refute inspect(profile) =~ "BearerToken"
    end
  end

  test "projects the record bodies the agent host spools for streamed inventory batches" do
    parent = self()

    inventory_opts = [
      source_upsert: fn attrs, _actor ->
        send(parent, {:source_upsert, attrs})
        {:ok, %{id: Ecto.UUID.generate()}}
      end,
      profile_upsert: fn attrs, _actor ->
        send(parent, {:profile_upsert, attrs})
        {:ok, attrs}
      end,
      resolve_device_uid: fn _descriptor, _status, _actor -> nil end,
      device_sync: fn _descriptor, _status, _observed_at, _actor -> :ok end
    ]

    for file <- @inventory_stream_fixtures do
      record = @testdata |> Path.join(file) |> File.read!() |> record_from_body()
      assert {:ok, decoded} = WasmPluginResult.decode(record)

      assert :ok =
               WasmPluginResult.publish(
                 record,
                 decoded,
                 publish_opts(inventory_ingestor_opts: inventory_opts)
               )
    end

    sources =
      for _ <- 1..4 do
        assert_receive {:source_upsert, attrs}
        attrs
      end

    profiles =
      for _ <- 1..4 do
        assert_receive {:profile_upsert, attrs}
        attrs
      end

    refute_received {:source_upsert, _}

    assert Enum.map(sources, &{&1.device_uid, &1.vendor_camera_id}) == [
             {"sr:camera-fixture-01", "fixture-cam-01"},
             {"sr:camera-fixture-02", "fixture-cam-02"},
             {"sr:camera-fixture-03", "fixture-cam-03"},
             {"sr:camera-fixture-04", "fixture-cam-04"}
           ]

    for source <- sources do
      assert source.discovery_assignment_id == @assignment_uuid
      assert source.assigned_agent_id == "agent-camera-edge-1"
      refute Map.has_key?(source, :assigned_gateway_id)
      refute Map.has_key?(source, :availability_status)
    end

    assert Enum.map(profiles, & &1.source_origin) == [
             "rtsps://192.0.2.21:7441",
             "rtsps://192.0.2.22:7441",
             "rtsps://192.0.2.23:7441",
             "rtsps://192.0.2.24:7441"
           ]

    for profile <- profiles do
      assert profile.profile_name == "main"
      refute inspect(profile) =~ "FixtureToken"
    end
  end

  test "refuses inventory batch items with empty, unknown-schema, or malformed camera_descriptors" do
    cases = [
      inventory_batch_item([]),
      inventory_batch_item([~s({"camera_id":"cam-1"})], schema: "serviceradar.other.v1"),
      inventory_batch_item([~s({"camera_id":"cam-1"})], schema: ""),
      inventory_batch_item([~s({"camera_id":"cam-1"})], schema_version: 2),
      inventory_batch_item(["not-json"]),
      inventory_batch_item([~s(["not-an-object"])])
    ]

    for item <- cases do
      record = build_record([item])
      assert {:ok, decoded} = WasmPluginResult.decode(record)

      assert {:refused, :invalid_camera_inventory_payload} =
               WasmPluginResult.publish(record, decoded, publish_opts())
    end
  end

  test "enforces OutputGrants.check_current refusal before ingesting streamed inventory batches" do
    parent = self()

    record =
      build_record([
        inventory_batch_item([
          %{
            "device_uid" => "sr:camera-revoked-1",
            "vendor" => "axis",
            "camera_id" => "cam-revoked-1"
          }
        ])
      ])

    assert {:ok, decoded} = WasmPluginResult.decode(record)

    opts =
      publish_opts(
        check_grant_fn: fn _, _, _, _, _ -> {:error, :output_grant_not_current} end,
        inventory_ingestor_opts: [
          source_upsert: fn attrs, _actor ->
            send(parent, {:unexpected_upsert, attrs})
            {:ok, %{id: Ecto.UUID.generate()}}
          end
        ]
      )

    assert {:refused, :output_grant_not_current} =
             WasmPluginResult.publish(record, decoded, opts)

    refute_received {:unexpected_upsert, _}
  end

  test "committed skips artifact cleanup for streamed inventory batch items" do
    parent = self()

    record =
      build_record([
        inventory_batch_item([
          %{"device_uid" => "sr:camera-1", "vendor" => "axis", "camera_id" => "cam-1"}
        ])
      ])

    assert {:ok, decoded} = WasmPluginResult.decode(record)

    assert :ok =
             WasmPluginResult.committed(record, decoded, %{
               primary?: true,
               projector_opts: [
                 cleanup_artifacts_fn: fn payload, _status ->
                   send(parent, {:cleanup_called, payload})
                   :ok
                 end
               ]
             })

    refute_received {:cleanup_called, _}
  end
end
