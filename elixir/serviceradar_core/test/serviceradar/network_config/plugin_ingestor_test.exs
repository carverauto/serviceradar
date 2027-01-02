defmodule ServiceRadar.NetworkConfig.PluginIngestorTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.PluginIngestor

  @body "interface GigabitEthernet0/1\n ip address 192.0.2.1 255.255.255.0\n"
  @sha256 :sha256 |> :crypto.hash(@body) |> Base.encode16(case: :lower)
  @object_key "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/1001"
  @status %{agent_id: "agent-01"}

  defp payload(artifact \\ %{"object_key" => @object_key, "sha256" => @sha256}) do
    %{
      "status" => "OK",
      "labels" => %{
        "source" => "opentext-nom",
        "kind" => "running_config",
        "assignment_id" => "assign-01",
        "device_uid" => "sr:host01.example.com"
      },
      "details" =>
        Jason.encode!(%{
          "kind" => "running_config",
          "config_kind" => "running",
          "device_uid" => "sr:host01.example.com",
          "content_hash" => @sha256,
          "artifact" => artifact
        })
    }
  end

  defp fetcher(result), do: [artifact_fetcher: fn @object_key -> result end]

  test "supports running-config results that reference a staged artifact" do
    assert PluginIngestor.supports?(payload())
    assert PluginIngestor.supports?(payload(nil))
    refute PluginIngestor.supports?(%{"labels" => %{"source" => "opentext-nom"}})
  end

  test "does not claim unrelated plugin results" do
    advisory = %{
      "status" => "OK",
      "labels" => %{"source" => "advisory-feed"},
      "details" => Jason.encode!(%{"advisories" => []})
    }

    refute PluginIngestor.supports?(advisory, @status)
  end

  test "extracts the artifact reference and never a body" do
    assert {:ok, ref} = PluginIngestor.extract(payload())
    assert ref.device_uid == "sr:host01.example.com"
    assert ref.object_key == @object_key
    assert ref.sha256 == @sha256
    assert ref.config_kind == :running
    refute Map.has_key?(ref, :body)
    refute Map.has_key?(ref, :facts)
  end

  test "fetches the body from the artifact and verifies its hash" do
    {:ok, ref} = PluginIngestor.extract(payload())

    assert {:ok, @body} = PluginIngestor.fetch_body(ref, @status, fetcher({:ok, {nil, @body}}))
    assert {:ok, @body} = PluginIngestor.fetch_body(ref, @status, fetcher({:ok, @body}))
  end

  test "rejects an artifact whose bytes do not match the recorded hash" do
    {:ok, ref} = PluginIngestor.extract(payload())

    assert {:error, :running_config_artifact_hash_mismatch} =
             PluginIngestor.fetch_body(ref, @status, fetcher({:ok, "tampered\n"}))
  end

  test "surfaces a failed artifact download" do
    {:ok, ref} = PluginIngestor.extract(payload())

    assert {:error, {:running_config_artifact_fetch_failed, :unavailable}} =
             PluginIngestor.fetch_body(ref, @status, fetcher({:error, :unavailable}))
  end

  test "refuses an object key outside the reporting agent's artifact prefix" do
    {:ok, ref} = PluginIngestor.extract(payload())
    never = [artifact_fetcher: fn _key -> flunk("must not fetch another agent's object") end]

    assert {:error, :running_config_artifact_key_not_owned} =
             PluginIngestor.fetch_body(ref, %{agent_id: "agent-02"}, never)

    assert {:error, :running_config_artifact_agent_unknown} =
             PluginIngestor.fetch_body(ref, %{}, never)

    traversal = %{ref | object_key: "agent-artifacts/agent-01/../agent-02/secret"}

    assert {:error, :running_config_artifact_key_invalid} =
             PluginIngestor.fetch_body(traversal, @status, never)
  end

  test "cleans every owned reference after an earlier batch download fails" do
    second_key = "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/1002"
    {:ok, first} = PluginIngestor.extract(payload())

    batch = %{
      "labels" => %{"kind" => "running_config", "assignment_id" => "assign-01"},
      "details" => %{
        "running_configs" => [
          %{
            "device_uid" => first.device_uid,
            "artifact" => %{"object_key" => @object_key, "sha256" => @sha256}
          },
          %{"artifact" => %{"object_key" => second_key}}
        ]
      }
    }

    assert {:error, {:running_config_artifact_fetch_failed, :unavailable}} =
             PluginIngestor.ingest(batch, @status,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fn @object_key -> {:error, :unavailable} end,
               artifact_deleter: fn key ->
                 send(self(), {:deleted, key})
                 :ok
               end
             )

    assert_received {:deleted, @object_key}
    assert_received {:deleted, ^second_key}
  end

  test "cleans malformed results, hash failures and fetch exceptions on non-deferred path" do
    malformed = put_in(payload(), ["labels", "device_uid"], nil)
    malformed = Map.put(malformed, "details", %{"artifact" => %{"object_key" => @object_key}})

    refused_cases = [
      {malformed, fn _ -> flunk("malformed result must not fetch") end, :missing_running_config},
      {payload(), fn _ -> {:ok, "tampered"} end, :running_config_artifact_hash_mismatch}
    ]

    for {input, fetch, reason} <- refused_cases do
      assert {:refused, ^reason, _meta} =
               PluginIngestor.ingest(input, @status,
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fetch,
                 artifact_deleter: fn key ->
                   send(self(), {:deleted, key})
                   :ok
                 end
               )

      assert_received {:deleted, @object_key}
    end

    assert {:error, :running_config_ingest_failed} =
             PluginIngestor.ingest(payload(), @status,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fn _ -> raise "download unavailable" end,
               artifact_deleter: fn key ->
                 send(self(), {:deleted, key})
                 :ok
               end
             )

    assert_received {:deleted, @object_key}
  end

  test "defer_artifact_cleanup preserves staged references on retryable and refused outcomes" do
    assert {:error, {:running_config_artifact_fetch_failed, :timeout}} =
             PluginIngestor.ingest(payload(), @status,
               defer_artifact_cleanup: true,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fn _ -> {:error, :timeout} end,
               artifact_deleter: fn key ->
                 send(self(), {:deleted, key})
                 :ok
               end
             )

    refute_received {:deleted, @object_key}

    assert {:refused, :running_config_artifact_hash_mismatch, _meta} =
             PluginIngestor.ingest(payload(), @status,
               defer_artifact_cleanup: true,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fn _ -> {:ok, "tampered"} end,
               artifact_deleter: fn key ->
                 send(self(), {:deleted, key})
                 :ok
               end
             )

    refute_received {:deleted, @object_key}
  end

  test "a refused entry does not hide a later retryable entry in the same result" do
    second_key = "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/1002"

    batch = %{
      "labels" => %{"kind" => "running_config", "assignment_id" => "assign-01"},
      "details" => %{
        "running_configs" => [
          %{
            "device_uid" => "sr:host01.example.com",
            "artifact" => %{"object_key" => @object_key, "sha256" => @sha256}
          },
          %{
            "device_uid" => "sr:host02.example.com",
            "artifact" => %{"object_key" => second_key, "sha256" => @sha256}
          }
        ]
      }
    }

    fetcher = fn
      @object_key -> {:ok, "tampered"}
      ^second_key -> {:error, :timeout}
    end

    assert {:error, {:running_config_artifact_fetch_failed, :timeout}} =
             PluginIngestor.ingest(batch, @status,
               defer_artifact_cleanup: true,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fetcher
             )

    reversed = update_in(batch, ["details", "running_configs"], &Enum.reverse/1)

    assert {:error, {:running_config_artifact_fetch_failed, :timeout}} =
             PluginIngestor.ingest(reversed, @status,
               defer_artifact_cleanup: true,
               supersede_checker: fn _uid, _kind -> false end,
               artifact_fetcher: fetcher
             )
  end

  test "an incomplete staging result deletes references without ingesting them" do
    {:ok, ref} = PluginIngestor.extract(payload())

    batch = %{
      "labels" => %{"kind" => "running_config", "assignment_id" => "assign-01"},
      "details" => %{
        "complete" => false,
        "running_configs" => [
          %{
            "device_uid" => ref.device_uid,
            "artifact" => %{"object_key" => @object_key, "sha256" => @sha256}
          }
        ]
      }
    }

    assert {:refused, :running_config_result_incomplete, _meta} =
             PluginIngestor.ingest(batch, @status,
               artifact_fetcher: fn _ -> flunk("must not ingest partial staging") end,
               artifact_deleter: fn key ->
                 send(self(), {:deleted, key})
                 :ok
               end
             )

    assert_received {:deleted, @object_key}
  end

  test "cleans pre-upgrade legacy device keys staged before canonicalization" do
    for device <- ["01001", "abc"] do
      key = "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/#{device}"

      assert :ok =
               PluginIngestor.discard_artifacts(
                 payload(%{"object_key" => key, "sha256" => @sha256}),
                 @status,
                 artifact_deleter: fn ^key ->
                   send(self(), {:deleted, key})
                   :ok
                 end
               )

      assert_received {:deleted, ^key}
    end
  end

  test "cleanup cannot delete another agent's or another provider's artifact" do
    for key <- [
          "agent-artifacts/agent-02/assign-01/opentext-nom/running-config/1001",
          "agent-artifacts/agent-01/assign-02/opentext-nom/running-config/1001",
          "agent-artifacts/agent-01/assign-01/other-plugin/report/1001",
          "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/../1001",
          "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/01001/" <>
            String.duplicate("a", 32),
          "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/1001/" <>
            String.duplicate("A", 32)
        ] do
      assert {:error, :running_config_artifact_cleanup_failed} =
               PluginIngestor.ingest(
                 payload(%{"object_key" => key, "sha256" => @sha256}),
                 @status,
                 artifact_fetcher: fn _ -> flunk("must not fetch unowned config") end,
                 artifact_deleter: fn _ -> flunk("must not delete unowned config") end
               )
    end
  end

  test "cleanup continues after delete failure and reports failure" do
    second_key = "agent-artifacts/agent-01/assign-01/opentext-nom/running-config/1002"

    assert {:error, :running_config_artifact_cleanup_failed} =
             PluginIngestor.discard_artifacts(
               [payload(), payload(%{"object_key" => second_key})],
               @status,
               artifact_deleter: fn
                 @object_key ->
                   {:error, :unavailable}

                 key ->
                   send(self(), {:deleted, key})
                   :ok
               end
             )

    assert_received {:deleted, ^second_key}
  end

  test "a delayed result deletes only its attempt and requires host-attested assignment identity" do
    old_key = @object_key <> "/" <> String.duplicate("a", 32)
    newer_key = @object_key <> "/" <> String.duplicate("b", 32)
    input = payload(%{"object_key" => old_key, "sha256" => @sha256})

    assert :ok =
             PluginIngestor.discard_artifacts(input, @status,
               artifact_deleter: fn key ->
                 assert key == old_key
                 refute key == newer_key
                 :ok
               end
             )

    unattested = update_in(input, ["labels"], &Map.delete(&1, "assignment_id"))
    {:ok, ref} = PluginIngestor.extract(unattested)

    assert {:error, :running_config_artifact_assignment_not_owned} =
             PluginIngestor.fetch_body(ref, @status,
               artifact_fetcher: fn _ -> flunk("must not fetch without attested assignment") end
             )

    assert {:error, :running_config_artifact_cleanup_failed} =
             PluginIngestor.discard_artifacts(unattested, @status,
               artifact_deleter: fn _ -> flunk("must not delete without attested assignment") end
             )
  end

  describe "serviceradar.ncm_config_batch.v1" do
    @attempt "0123456789abcdef0123456789abcdef"

    defp ncm_batch_key(kind, attempt \\ @attempt) do
      "agent-artifacts/agent-01/assign-01/ncm-config/#{kind}/#{attempt}"
    end

    defp ncm_batch(entries, extra \\ %{}) do
      %{
        "status" => "OK",
        "labels" => %{
          "kind" => "ncm_config_batch",
          "schema" => "serviceradar.ncm_config_batch.v1",
          "assignment_id" => "assign-01",
          "source" => "ncm-chasm"
        },
        "details" =>
          Map.merge(
            %{
              "schema" => "serviceradar.ncm_config_batch.v1",
              "complete" => true,
              "entries" => entries
            },
            extra
          )
      }
    end

    defp ncm_status(extra \\ %{}) do
      Map.merge(
        %{
          agent_id: "agent-01",
          plugin_provenance: %{
            "assignment_id" => "assign-01",
            "plugin_id" => "oxidized-ncm"
          },
          plugin_capabilities: ["artifact-staging:v1", "ncm-config-ingest:v1"]
        },
        extra
      )
    end

    test "authorizes canonical ncm-config keys for running, startup, and scoped_gnmi and rejects invalid ones" do
      for kind <- ["running", "startup", "scoped_gnmi"] do
        key = ncm_batch_key(kind)

        entry = %{
          "device_uid" => "sr:leaf-01.example.net",
          "config_kind" => kind,
          "artifact" => %{"object_key" => key, "sha256" => @sha256}
        }

        assert {:ok, ref} =
                 PluginIngestor.extract(
                   %{"labels" => %{"assignment_id" => "assign-01"}, "details" => entry},
                   ncm_status()
                 )

        assert {:ok, @body} =
                 PluginIngestor.fetch_body(ref, ncm_status(),
                   artifact_fetcher: fn ^key -> {:ok, @body} end
                 )
      end

      for bad_key <- [
            ncm_batch_key("candidate"),
            ncm_batch_key("running", String.duplicate("A", 32)),
            "agent-artifacts/agent-02/assign-01/ncm-config/running/#{@attempt}",
            "agent-artifacts/agent-01/assign-02/ncm-config/running/#{@attempt}",
            "agent-artifacts/agent-01/assign-01/ncm-config/../running/#{@attempt}"
          ] do
        bad_entry = %{
          "device_uid" => "sr:leaf-01.example.net",
          "config_kind" => "running",
          "artifact" => %{"object_key" => bad_key, "sha256" => @sha256}
        }

        assert {:error, :running_config_artifact_cleanup_failed} =
                 PluginIngestor.ingest(ncm_batch([bad_entry]), ncm_status(),
                   artifact_fetcher: fn _ -> flunk("must not fetch unauthorized key") end,
                   artifact_deleter: fn _ -> flunk("must not delete unauthorized key") end
                 )
      end
    end

    test "derives host-attested source, ignores guest source claim, and forwards full metadata" do
      key = ncm_batch_key("startup")
      retrieved_at = "2027-01-02T00:00:00Z"

      entry = %{
        "device_uid" => "sr:leaf-01.example.net",
        "source" => "ncm-chasm",
        "config_kind" => "startup",
        "config_format" => "cli_text",
        "vendor_syntax" => "arista_eos",
        "retrieved_at" => retrieved_at,
        "external_revision_id" => "998123",
        "secrets_masked" => true,
        "includes_implicit_defaults" => true,
        "yang_models" => [],
        "scope_paths" => [],
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      parent = self()

      assert :ok =
               PluginIngestor.ingest(ncm_batch([entry]), ncm_status(),
                 artifact_fetcher: fn ^key -> {:ok, @body} end,
                 artifact_deleter: fn ^key ->
                   send(parent, {:deleted, key})
                   :ok
                 end,
                 supersede_checker: fn _uid, _kind -> false end,
                 submitter: fn attrs, _opts ->
                   send(parent, {:submitted, attrs})
                   {:ok, :created, %{id: "rev-1"}, []}
                 end
               )

      assert_received {:submitted, attrs}
      assert attrs.source == "wasm:oxidized-ncm"
      assert attrs.transport_used == "external_ncm"
      assert attrs.device_uid == "sr:leaf-01.example.net"
      assert attrs.config_kind == :startup
      assert attrs.config_format == "cli_text"
      assert attrs.vendor_syntax == "arista_eos"
      assert attrs.external_revision_id == "998123"
      assert attrs.secrets_masked == true
      assert attrs.retrieved_at == ~U[2027-01-02 00:00:00Z]
      assert attrs.metadata["includes_implicit_defaults"] == true
      assert attrs.metadata["plugin_id"] == "oxidized-ncm"
      assert attrs.body == @body
      assert_received {:deleted, ^key}
    end

    test "refuses ncm_config_batch when ncm-config-ingest:v1 or artifact-staging:v1 is missing" do
      key = ncm_batch_key("running")

      entry = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      assert {:refused, :ncm_config_capability_missing, _meta} =
               PluginIngestor.ingest(
                 ncm_batch([entry]),
                 ncm_status(%{plugin_capabilities: ["artifact-staging:v1"]}),
                 artifact_fetcher: fn _ -> flunk("must not fetch without capability") end,
                 artifact_deleter: fn ^key -> :ok end
               )

      assert {:refused, :ncm_config_capability_missing, _meta} =
               PluginIngestor.ingest(ncm_batch([entry]), ncm_status(),
                 capability_checker: fn _plugin_id, _status -> {:error, :not_approved} end,
                 artifact_fetcher: fn _ -> flunk("must not fetch when checker denies") end,
                 artifact_deleter: fn ^key -> :ok end
               )
    end

    test "resolves device_lookup via device_resolver and fails closed when unmatched or ambiguous" do
      key = ncm_batch_key("running")

      entry = %{
        "device_lookup" => %{
          "external_source" => "opentext-nom",
          "external_device_id" => "1042",
          "hostname" => "leaf-01.example.net"
        },
        "config_kind" => "running",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      assert :ok =
               PluginIngestor.ingest(ncm_batch([entry]), ncm_status(),
                 device_resolver: fn lookup ->
                   assert lookup["external_device_id"] == "1042"
                   {:ok, "sr:resolved-01.example.net"}
                 end,
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fn ^key -> {:ok, @body} end,
                 artifact_deleter: fn ^key -> :ok end,
                 submitter: fn attrs, _opts ->
                   assert attrs.device_uid == "sr:resolved-01.example.net"
                   {:ok, :created, %{id: "rev-2"}, []}
                 end
               )

      for err <- [:ncm_config_device_not_found, :ncm_config_device_ambiguous] do
        assert {:refused, ^err, _meta} =
                 PluginIngestor.ingest(ncm_batch([entry]), ncm_status(),
                   device_resolver: fn _lookup -> {:error, err} end,
                   artifact_fetcher: fn _ -> flunk("must not fetch for unresolved device") end,
                   artifact_deleter: fn ^key -> :ok end
                 )
      end
    end

    test "settles superseded external configs, deletes staged artifact, and emits telemetry" do
      key = ncm_batch_key("running")
      parent = self()
      handler_id = "ncm-supersede-test-#{System.unique_integer([:positive])}"

      :telemetry.attach(
        handler_id,
        [:serviceradar, :ncm, :external_ingest, :superseded],
        fn event, measurements, metadata, _cfg ->
          send(parent, {:telemetry, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      entry = %{
        "device_uid" => "sr:core-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      assert :ok =
               PluginIngestor.ingest(ncm_batch([entry]), ncm_status(),
                 supersede_checker: fn "sr:core-01.example.net", :running -> true end,
                 artifact_fetcher: fn _ -> flunk("must not fetch superseded artifact") end,
                 artifact_deleter: fn ^key ->
                   send(parent, {:deleted, key})
                   :ok
                 end,
                 submitter: fn _attrs, _opts -> flunk("must not write superseded revision") end
               )

      assert_received {:deleted, ^key}

      assert_received {:telemetry, [:serviceradar, :ncm, :external_ingest, :superseded],
                       %{count: 1}, meta}

      assert meta.device_uid == "sr:core-01.example.net"
      assert meta.config_kind == "running"
      assert meta.source == "wasm:oxidized-ncm"
    end

    test "refuses incomplete ncm_config_batch and preserves committed refs for cleanup" do
      key1 = ncm_batch_key("running", String.duplicate("a", 32))
      key2 = ncm_batch_key("startup", String.duplicate("b", 32))

      entries = [
        %{
          "device_uid" => "sr:leaf-01.example.net",
          "config_kind" => "running",
          "artifact" => %{"object_key" => key1, "sha256" => @sha256}
        },
        %{
          "device_uid" => "sr:leaf-01.example.net",
          "config_kind" => "startup",
          "artifact" => %{"object_key" => key2, "sha256" => @sha256}
        }
      ]

      assert {:refused, :running_config_result_incomplete, _meta} =
               PluginIngestor.ingest(ncm_batch(entries, %{"complete" => false}), ncm_status(),
                 artifact_fetcher: fn _ -> flunk("must not fetch incomplete batch") end,
                 artifact_deleter: fn key ->
                   send(self(), {:deleted, key})
                   :ok
                 end
               )

      assert_received {:deleted, ^key1}
      assert_received {:deleted, ^key2}
    end
  end
end
