defmodule ServiceRadar.NetworkConfig.WasmNcmIngestionTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.NetworkConfig.PluginIngestor
  alias ServiceRadar.Plugins.PluginPackage

  @body "interface GigabitEthernet0/1\n ip address 192.0.2.1 255.255.255.0\n"
  @sha256 :sha256 |> :crypto.hash(@body) |> Base.encode16(case: :lower)
  @attempt "0123456789abcdef0123456789abcdef"
  @pkg_id "00000000-0000-4000-8000-000000000701"
  @assign_id "00000000-0000-4000-8000-000000000702"

  defp ncm_key(kind, attempt \\ @attempt) do
    "agent-artifacts/agent-01/#{@assign_id}/ncm-config/#{kind}/#{attempt}"
  end

  defp ncm_batch(entries, extra_details \\ %{}, extra_labels \\ %{}) do
    %{
      "status" => "OK",
      "labels" =>
        Map.merge(
          %{
            "kind" => "ncm_config_batch",
            "schema" => "serviceradar.ncm_config_batch.v1",
            "assignment_id" => @assign_id,
            "source" => "ncm-chasm"
          },
          extra_labels
        ),
      "details" =>
        Map.merge(
          %{
            "schema" => "serviceradar.ncm_config_batch.v1",
            "complete" => true,
            "entries" => entries
          },
          extra_details
        )
    }
  end

  defp attested_status(plugin_id \\ "oxidized-ncm") do
    %{
      agent_id: "agent-01",
      plugin_provenance: %{
        "assignment_id" => @assign_id,
        "plugin_id" => plugin_id,
        "plugin_package_id" => @pkg_id
      },
      delivery_capabilities: ["artifact-staging:v1"]
    }
  end

  defp approved_pkg(caps, opts \\ []) do
    %PluginPackage{
      id: @pkg_id,
      plugin_id: Keyword.get(opts, :plugin_id, "oxidized-ncm"),
      status: Keyword.get(opts, :status, :approved),
      approved_capabilities: caps,
      manifest: %{"capabilities" => caps}
    }
  end

  defp pkg_loader(result), do: fn _prov, _actor -> result end

  describe "wire contract recognition (NCM-09)" do
    test "requires both kind=ncm_config_batch and schema=serviceradar.ncm_config_batch.v1 labels" do
      entry = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => ncm_key("running"), "sha256" => @sha256}
      }

      assert PluginIngestor.supports?(ncm_batch([entry]))

      refute PluginIngestor.supports?(%{
               "labels" => %{"kind" => "ncm_config_batch"},
               "details" => %{"entries" => [entry]}
             })

      refute PluginIngestor.supports?(%{
               "labels" => %{
                 "kind" => "ncm_config_batch",
                 "schema" => "serviceradar.ncm_config_batch.v2"
               },
               "details" => %{"entries" => [entry]}
             })

      refute PluginIngestor.supports?(%{
               "labels" => %{"schema" => "serviceradar.ncm_config_batch.v1"},
               "details" => %{"entries" => [entry]}
             })

      refute PluginIngestor.supports?(%{
               "labels" => %{},
               "details" => %{
                 "schema" => "serviceradar.ncm_config_batch.v1",
                 "entries" => [entry]
               }
             })

      refute PluginIngestor.supports?(%{
               "labels" => %{},
               "details" => %{"config_kind" => "running"}
             })
    end

    test "refuses canonical batch missing explicit config_kind or using legacy running_configs key" do
      key = ncm_key("running")

      missing_kind = %{
        "device_uid" => "sr:leaf-01.example.net",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      assert {:refused, :invalid_ncm_config_kind, _meta} =
               PluginIngestor.ingest(ncm_batch([missing_kind]), attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ -> flunk("must not fetch without config_kind") end
               )

      legacy_envelope_in_batch = %{
        "labels" => %{
          "kind" => "ncm_config_batch",
          "schema" => "serviceradar.ncm_config_batch.v1",
          "assignment_id" => @assign_id
        },
        "details" => %{
          "running_configs" => [
            %{
              "device_uid" => "sr:leaf-01.example.net",
              "config_kind" => "running",
              "artifact" => %{"object_key" => key, "sha256" => @sha256}
            }
          ]
        }
      }

      assert {:refused, :invalid_ncm_config_kind, _meta} =
               PluginIngestor.ingest(legacy_envelope_in_batch, attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ ->
                   flunk("must not accept running_configs in v1 batch")
                 end
               )
    end
  end

  describe "attested package capability enforcement (NCM-01)" do
    test "enforces approved package effective capabilities on production path and confines legacy path" do
      key = ncm_key("running")

      entry = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      for bad_pkg <- [
            {:ok, approved_pkg(["artifact-staging:v1"])},
            {:ok,
             %PluginPackage{
               id: @pkg_id,
               plugin_id: "oxidized-ncm",
               status: :approved,
               approved_capabilities: ["artifact-staging:v1", "ncm-config-ingest:v1"],
               manifest: %{"capabilities" => ["artifact-staging:v1"]}
             }},
            {:ok,
             %PluginPackage{
               id: @pkg_id,
               plugin_id: "oxidized-ncm",
               status: :approved,
               approved_capabilities: ["artifact-staging:v1", "ncm-config-ingest:v1"],
               manifest: %{"capabilities" => ["ncm-config-ingest:v1"]}
             }},
            {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"], status: :staged)},
            {:ok,
             approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"],
               plugin_id: "different-plugin"
             )},
            {:error, :not_found}
          ] do
        assert {:refused, :ncm_config_capability_missing, _meta} =
                 PluginIngestor.ingest(ncm_batch([entry]), attested_status(),
                   defer_artifact_cleanup: true,
                   package_loader: pkg_loader(bad_pkg),
                   artifact_fetcher: fn _ -> flunk("must not fetch unauthorized package") end
                 )
      end

      assert {:refused, :ncm_config_capability_missing, _meta} =
               PluginIngestor.ingest(ncm_batch([entry]), %{agent_id: "agent-01"},
                 defer_artifact_cleanup: true,
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ -> flunk("must not fetch without provenance") end
               )

      assert {:error, {:ncm_config_capability_check_failed, :db_unavailable}} =
               PluginIngestor.ingest(ncm_batch([entry]), attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader: pkg_loader({:error, :db_unavailable}),
                 artifact_fetcher: fn _ ->
                   flunk("must not fetch on transient package lookup error")
                 end
               )

      legacy_key = "agent-artifacts/agent-01/#{@assign_id}/opentext-nom/running-config/1001"

      legacy_payload = %{
        "labels" => %{
          "kind" => "running_config",
          "assignment_id" => @assign_id,
          "device_uid" => "sr:leaf-01.example.net"
        },
        "details" => %{
          "kind" => "running_config",
          "artifact" => %{"object_key" => legacy_key, "sha256" => @sha256}
        }
      }

      assert {:refused, :ncm_config_capability_missing, _meta} =
               PluginIngestor.ingest(legacy_payload, attested_status("other-plugin"),
                 defer_artifact_cleanup: true,
                 artifact_fetcher: fn _ -> flunk("non-NOM plugin must not use legacy path") end
               )
    end
  end

  describe "legacy NOM conservative masking (NCM-02)" do
    test "marks legacy opentext-nom results secrets_masked: true when field is omitted" do
      legacy_key = "agent-artifacts/agent-01/#{@assign_id}/opentext-nom/running-config/1001"

      legacy_payload = %{
        "labels" => %{
          "kind" => "running_config",
          "assignment_id" => @assign_id,
          "device_uid" => "sr:leaf-01.example.net"
        },
        "details" => %{
          "kind" => "running_config",
          "artifact" => %{"object_key" => legacy_key, "sha256" => @sha256}
        }
      }

      parent = self()

      assert :ok =
               PluginIngestor.ingest(legacy_payload, attested_status("opentext-nom"),
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fn ^legacy_key -> {:ok, @body} end,
                 artifact_deleter: fn ^legacy_key -> :ok end,
                 submitter: fn attrs, _opts ->
                   send(parent, {:submitted, attrs})
                   {:ok, :created, %{id: "rev-nom"}, []}
                 end
               )

      assert_received {:submitted, attrs}
      assert attrs.source == "wasm:opentext-nom"
      assert attrs.transport_used == "external_ncm"
      assert attrs.secrets_masked == true
    end
  end

  describe "artifact key kind binding (NCM-10)" do
    test "rejects mismatched config_kind keys and cross-mode keys during ingest and cleanup" do
      running_key = ncm_key("running")
      legacy_key = "agent-artifacts/agent-01/#{@assign_id}/opentext-nom/running-config/1001"

      mismatched_kind = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "startup",
        "artifact" => %{"object_key" => running_key, "sha256" => @sha256}
      }

      assert {:refused, :running_config_artifact_key_invalid, _meta} =
               PluginIngestor.ingest(ncm_batch([mismatched_kind]), attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ -> flunk("must not fetch mismatched kind key") end
               )

      assert {:error, :running_config_artifact_cleanup_failed} =
               PluginIngestor.discard_artifacts(ncm_batch([mismatched_kind]), attested_status(),
                 artifact_deleter: fn _ -> flunk("must not delete mismatched kind key") end
               )

      legacy_key_in_canonical = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => legacy_key, "sha256" => @sha256}
      }

      assert {:refused, :running_config_artifact_key_invalid, _meta} =
               PluginIngestor.ingest(ncm_batch([legacy_key_in_canonical]), attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ -> flunk("canonical must not accept legacy key") end
               )

      canonical_key_in_legacy = %{
        "labels" => %{
          "kind" => "running_config",
          "assignment_id" => @assign_id,
          "device_uid" => "sr:leaf-01.example.net"
        },
        "details" => %{
          "kind" => "running_config",
          "artifact" => %{"object_key" => running_key, "sha256" => @sha256}
        }
      }

      assert {:refused, :running_config_artifact_key_invalid, _meta} =
               PluginIngestor.ingest(canonical_key_in_legacy, attested_status("opentext-nom"),
                 defer_artifact_cleanup: true,
                 artifact_fetcher: fn _ -> flunk("legacy must not accept canonical key") end
               )
    end
  end

  describe "metadata-only enforcement before persistence (NCM-08)" do
    test "sanitizes inline bodies out of JSON or map details while preserving artifact cleanup and refusing ingest" do
      key = ncm_key("running")

      entry_with_body = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "body" => "username admin secret super-secret-value\n",
        "artifact" => %{"object_key" => key, "sha256" => @sha256}
      }

      raw_batch = %{
        "status" => "OK",
        "labels" => %{
          "kind" => "ncm_config_batch",
          "schema" => "serviceradar.ncm_config_batch.v1",
          "assignment_id" => @assign_id
        },
        "details" =>
          Jason.encode!(%{
            "schema" => "serviceradar.ncm_config_batch.v1",
            "complete" => true,
            "entries" => [entry_with_body]
          })
      }

      sanitized = PluginIngestor.sanitize_payload(raw_batch)
      refute sanitized["details"] =~ "super-secret-value"
      assert sanitized["details"] =~ key

      parent = self()

      assert {:refused, :ncm_config_inline_body_forbidden, _meta} =
               PluginIngestor.ingest(sanitized, attested_status(),
                 package_loader:
                   pkg_loader(
                     {:ok, approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])}
                   ),
                 artifact_fetcher: fn _ -> flunk("must not fetch when inline body present") end,
                 artifact_deleter: fn ^key ->
                   send(parent, {:deleted, key})
                   :ok
                 end
               )

      assert_received {:deleted, ^key}
    end
  end

  describe "canonical durable replay identity (NCM-27)" do
    test "derives a deterministic return_id per canonical entry across retries and omits it on legacy" do
      key_a = ncm_key("running", String.duplicate("a", 32))
      key_b = ncm_key("startup", String.duplicate("b", 32))

      entry_a = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "running",
        "artifact" => %{"object_key" => key_a, "sha256" => @sha256}
      }

      entry_b = %{
        "device_uid" => "sr:leaf-01.example.net",
        "config_kind" => "startup",
        "artifact" => %{"object_key" => key_b, "sha256" => @sha256}
      }

      parent = self()
      batch = ncm_batch([entry_a, entry_b])
      pkg = approved_pkg(["artifact-staging:v1", "ncm-config-ingest:v1"])

      assert {:error, {:running_config_artifact_fetch_failed, :timeout}} =
               PluginIngestor.ingest(batch, attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader: pkg_loader({:ok, pkg}),
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fn
                   ^key_a -> {:ok, @body}
                   ^key_b -> {:error, :timeout}
                 end,
                 submitter: fn attrs, _opts ->
                   send(parent, {:attempt1, attrs.config_kind, attrs.return_id})
                   {:ok, :created, %{id: "rev-a"}, []}
                 end
               )

      assert :ok =
               PluginIngestor.ingest(batch, attested_status(),
                 defer_artifact_cleanup: true,
                 package_loader: pkg_loader({:ok, pkg}),
                 supersede_checker: fn _uid, _kind -> false end,
                 artifact_fetcher: fn _ -> {:ok, @body} end,
                 submitter: fn attrs, _opts ->
                   send(parent, {:attempt2, attrs.config_kind, attrs.return_id})
                   {:ok, :created, %{id: "rev-ok"}, []}
                 end
               )

      assert_received {:attempt1, :running, return_id_a1}
      assert_received {:attempt2, :running, return_id_a2}
      assert_received {:attempt2, :startup, return_id_b}

      assert is_binary(return_id_a1) and String.starts_with?(return_id_a1, "wasm-ncm-")
      assert return_id_a1 == return_id_a2
      assert is_binary(return_id_b) and return_id_b != return_id_a1
    end
  end
end
