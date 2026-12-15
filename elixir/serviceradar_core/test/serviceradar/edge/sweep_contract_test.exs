defmodule ServiceRadar.Edge.SweepContractTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.Compression
  alias ServiceRadar.Edge.ContractBundle
  alias ServiceRadar.Edge.ContractCatalog
  alias ServiceRadar.Edge.OutputContract
  alias ServiceRadar.Edge.Projectors.EndpointInventory
  alias ServiceRadar.Edge.Projectors.ScheduledMtrTrace
  alias ServiceRadar.Edge.Projectors.WorkloadIdentity
  alias Serviceradar.Edge.V1.AgentScheduledMtrTraceBatchV1
  alias Serviceradar.Edge.V1.AgentScheduledMtrTraceV1
  alias Serviceradar.Edge.V1.EdgeRecordV1
  alias Serviceradar.Edge.V1.EndpointInventoryCycloneDXBOMV1
  alias Serviceradar.Edge.V1.EndpointInventoryCycloneDXComponentV1
  alias Serviceradar.Edge.V1.EndpointInventoryCycloneDXPropertyV1
  alias Serviceradar.Edge.V1.EndpointInventoryOSInfoV1
  alias Serviceradar.Edge.V1.EndpointInventoryPackageChangeV1
  alias Serviceradar.Edge.V1.EndpointInventoryPackageOriginV1
  alias Serviceradar.Edge.V1.EndpointInventoryPackageSetDeltaV1
  alias Serviceradar.Edge.V1.EndpointInventoryPackageV1
  alias Serviceradar.Edge.V1.EndpointInventoryScanPayloadV1
  alias Serviceradar.Edge.V1.EndpointInventorySourceSummaryV1
  alias Serviceradar.Edge.V1.EndpointInventoryStandingQuestionResultCountV1
  alias Serviceradar.Edge.V1.MtrHopReplyDiagnosticsV1
  alias Serviceradar.Edge.V1.MtrMplsLabelV1
  alias Serviceradar.Edge.V1.MtrTcpHandshakeDiagnosticsV1
  alias Serviceradar.Edge.V1.MtrTraceEventV1
  alias Serviceradar.Edge.V1.MtrTraceHopV1
  alias Serviceradar.Edge.V1.WorkloadIdentityContainerLookupV1
  alias Serviceradar.Edge.V1.WorkloadIdentityRecordV1
  alias Serviceradar.Edge.V1.WorkloadIdentitySnapshotV1
  alias ServiceRadar.Inventory.EndpointInventoryPackageSet
  alias ServiceRadar.Observability.MtrMetricsIngestor

  @ref {"serviceradar.sweep.observation", 1}
  @snapshot :binary.copy(<<0xCD>>, 32)

  # A verified registry epoch whose sweep entry is this release's, with `change` applied.
  defp epoch(change \\ & &1) do
    entry = ContractBundle.local().contracts |> Map.fetch!(@ref) |> change.()
    %{epoch: 1_000_003, snapshot_sha256: @snapshot, contracts: %{@ref => entry}}
  end

  test "the active epoch's sweep entry gives the values a production capability signs" do
    assert {:ok, contract} = OutputContract.from_epoch(epoch(), @ref)

    assert contract.contract_id == "serviceradar.sweep.observation"
    assert contract.contract_version == 1
    assert contract.contract_bundle_sha256 == ContractBundle.bundle_sha256(sweep_catalog_entry())
    assert contract.registry_epoch == 1_000_003
    assert contract.registry_snapshot_sha256 == @snapshot
    assert contract.cost_model_version == 1
    assert contract.max_projected_row_count == 10_000
    assert contract.max_projected_write_bytes == 10_000 * 2_048
  end

  test "an entry that is missing, off the durable bulk lane, or a bundle this node does not hold gives no contract" do
    assert {:error, :contract_not_registered} =
             OutputContract.from_epoch(%{epoch() | contracts: %{}}, @ref)

    assert {:error, :contract_lane} =
             OutputContract.from_epoch(
               epoch(&%{&1 | traffic_class: :EDGE_RECORD_TRAFFIC_CLASS_INTERACTIVE}),
               @ref
             )

    assert {:error, :contract_bundle_not_held} =
             OutputContract.from_epoch(
               epoch(&%{&1 | contract_bundle_sha256: :binary.copy(<<0xEE>>, 32)}),
               @ref
             )
  end

  test "recovery production grants sign the reserved catalog lane and full-manifest ceilings" do
    ref = {"serviceradar.edge.recovery_control", 1}
    local = ContractBundle.local()
    entry = Map.fetch!(local.contracts, ref)

    epoch = %{
      epoch: 1_000_004,
      snapshot_sha256: local.snapshot_sha256,
      contracts: %{ref => entry}
    }

    assert {:ok, contract} = OutputContract.from_epoch(epoch, ref)

    grant = %ServiceRadar.Edge.OutputGrant{
      id: "00000000-0000-7000-8000-000000000021",
      network_scope_id: "00000000-0000-7000-8000-000000000022",
      agent_id: "synthetic-recovery-agent",
      contract_id: "serviceradar.edge.recovery_control",
      run_shard: 0,
      authority_epoch: 1
    }

    key = ServiceRadar.Edge.IssuerKey.from_seed(:binary.copy(<<0x43>>, 32))

    capability =
      ServiceRadar.Edge.OutputGrants.production_capability(
        grant,
        contract,
        key,
        ~U[2026-11-01 12:00:00Z]
      )

    assert ServiceRadar.Edge.CapabilitySigning.verify(capability, :production, key.public_key)
    assert {:production, claims} = capability.claims
    assert claims.route_profile == :EDGE_RECORD_ROUTE_PROFILE_RECOVERY_CONTROL_V1
    assert claims.traffic_class == :EDGE_RECORD_TRAFFIC_CLASS_BULK
    assert claims.package_id == "serviceradar.agent.recovery"
    assert claims.max_projected_row_count == 8192
    assert claims.max_projected_write_bytes == 34_603_008
    wrong = %{entry | route_profile: :EDGE_RECORD_ROUTE_PROFILE_DURABLE_RECORDS_V1}

    assert {:error, :contract_lane} =
             OutputContract.from_epoch(%{epoch | contracts: %{ref => wrong}}, ref)
  end

  defp sweep_catalog_entry do
    {:ok, entry} = ContractCatalog.fetch(@ref)
    entry
  end

  describe "serviceradar.mtr.scheduled_trace contract and projector" do
    test "is registered in ContractCatalog as a standing-grant contract" do
      assert {:ok, spec} = ContractCatalog.fetch({"serviceradar.mtr.scheduled_trace", 1})
      assert spec.authority == :standing_grant
      assert spec.projector == ScheduledMtrTrace
      assert spec.max_projected_rows == 1_000
      assert spec.write_bytes_per_row == 2_048
      assert spec.package_id == "serviceradar.agent.mtr"
    end

    test "decodes a valid batch and builds identical MtrMetricsIngestor rows as legacy JSON" do
      trace_uuid = "0197f8a0-0000-7000-8000-000000000053"
      event_uuid = "0197f8a0-0000-7000-8000-000000000054"

      batch = %AgentScheduledMtrTraceBatchV1{
        traces: [
          %AgentScheduledMtrTraceV1{
            check_id: "mtr-check-01",
            check_name: "Synthetic Edge Core Link",
            device_id: "sr:0197f8a0-0000-7000-8000-000000000001",
            probed_hops: 4,
            last_responding_hop: 2,
            tcp_port: 443,
            tcp_probe_mode: :MTR_TCP_PROBE_MODE_V1_SYN,
            trace: %MtrTraceEventV1{
              trace_id: Ecto.UUID.dump!(trace_uuid),
              event_id: Ecto.UUID.dump!(event_uuid),
              sweep_host_address: <<192, 0, 2, 10>>,
              device_hint: "sr:0197f8a0-0000-7000-8000-000000000001",
              observed_at_unix_nano: 1_780_000_000_000_000_000,
              attempted: true,
              outcome: :MTR_OUTCOME_REACHED,
              target: "target.example.com",
              resolved_address: <<192, 0, 2, 10>>,
              protocol: :TRANSPORT_PROTOCOL_TCP,
              ip_version: 4,
              packet_size: 64,
              target_reached: true,
              total_hops: 2,
              hops: [
                %MtrTraceHopV1{
                  hop_number: 1,
                  address: <<198, 51, 100, 1>>,
                  hostname: "hop1.example.com",
                  ecmp_addresses: [<<198, 51, 100, 2>>],
                  mpls_labels: [
                    %MtrMplsLabelV1{
                      label: 24_001,
                      experimental: 0,
                      bottom_of_stack: true,
                      ttl: 63
                    }
                  ],
                  asn: 64_512,
                  asn_org: "Example Transit AS64512",
                  sent: 10,
                  received: 10,
                  loss_pct: 0.0,
                  last_micro: 1_200,
                  avg_micro: 1_150,
                  min_micro: 1_000,
                  max_micro: 1_400,
                  stddev_micro: 120,
                  jitter_micro: 80,
                  jitter_worst_micro: 200,
                  jitter_interarrival_micro: 95
                },
                %MtrTraceHopV1{
                  hop_number: 2,
                  address: <<192, 0, 2, 10>>,
                  hostname: "target.example.com",
                  asn: 64_513,
                  asn_org: "Example Edge AS64513",
                  sent: 10,
                  received: 9,
                  loss_pct: 10.0,
                  last_micro: 3_400,
                  avg_micro: 3_200,
                  min_micro: 2_900,
                  max_micro: 3_800,
                  stddev_micro: 250,
                  jitter_micro: 140,
                  jitter_worst_micro: 400,
                  jitter_interarrival_micro: 160
                }
              ]
            },
            tcp_handshake: %MtrTcpHandshakeDiagnosticsV1{
              ttl: 64,
              attempts: 3,
              syn_sent: 4,
              synack_received: 3,
              rst_received: 0,
              unanswered: 1,
              syn_drop_pct: 25.0,
              syn_retransmits: 1,
              answered_after_retx: 1,
              ack_mismatch: 0,
              synack_duplicates: 0,
              rtt_min_us: 2_900,
              rtt_avg_us: 3_200,
              rtt_max_us: 3_800,
              server_response_us: 3_100,
              has_server_response_us: true
            },
            hop_diagnostics: [
              %MtrHopReplyDiagnosticsV1{
                hop_number: 1,
                reply_time_exceeded: 10
              },
              %MtrHopReplyDiagnosticsV1{
                hop_number: 2,
                has_unreachable_code: true,
                unreachable_code: 3,
                reply_unreachable: 1,
                reply_synack: 8
              }
            ]
          }
        ]
      }

      payload = AgentScheduledMtrTraceBatchV1.encode(batch)

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(payload),
        uncompressed_size: byte_size(payload),
        projected_row_count: 1,
        projected_write_bytes: 2_048,
        payload: payload
      }

      assert {:ok, decoded} = ScheduledMtrTrace.decode(record)
      assert decoded == batch

      legacy_payload = %{
        "results" => [
          %{
            "trace_uuid" => trace_uuid,
            "check_id" => "mtr-check-01",
            "check_name" => "Synthetic Edge Core Link",
            "target" => "target.example.com",
            "device_id" => "sr:0197f8a0-0000-7000-8000-000000000001",
            "available" => true,
            "timestamp" => 1_780_000_000_000_000_000,
            "error" => nil,
            "trace" => %{
              "target" => "target.example.com",
              "target_ip" => "192.0.2.10",
              "target_reached" => true,
              "total_hops" => 2,
              "probed_hops" => 4,
              "last_responding_hop" => 2,
              "protocol" => "tcp",
              "tcp_port" => 443,
              "tcp_probe_mode" => "syn",
              "ip_version" => 4,
              "packet_size" => 64,
              "timestamp" => 1_780_000_000_000_000_000,
              "tcp_handshake" => %{
                "ttl" => 64,
                "attempts" => 3,
                "syn_sent" => 4,
                "synack_received" => 3,
                "rst_received" => 0,
                "unanswered" => 1,
                "syn_drop_pct" => 25.0,
                "syn_retransmits" => 1,
                "answered_after_retx" => 1,
                "ack_mismatch" => 0,
                "synack_duplicates" => 0,
                "rtt_min_us" => 2_900,
                "rtt_avg_us" => 3_200,
                "rtt_max_us" => 3_800,
                "server_response_us" => 3_100
              },
              "hops" => [
                %{
                  "hop_number" => 1,
                  "addr" => "198.51.100.1",
                  "hostname" => "hop1.example.com",
                  "ecmp_addrs" => ["198.51.100.2"],
                  "asn" => %{"asn" => 64_512, "org" => "Example Transit AS64512"},
                  "mpls_labels" => [%{"label" => 24_001, "exp" => 0, "s" => true, "ttl" => 63}],
                  "sent" => 10,
                  "received" => 10,
                  "loss_pct" => 0.0,
                  "last_us" => 1_200,
                  "avg_us" => 1_150,
                  "min_us" => 1_000,
                  "max_us" => 1_400,
                  "stddev_us" => 120,
                  "jitter_us" => 80,
                  "jitter_worst_us" => 200,
                  "jitter_interarrival_us" => 95,
                  "reply_time_exceeded" => 10
                },
                %{
                  "hop_number" => 2,
                  "addr" => "192.0.2.10",
                  "hostname" => "target.example.com",
                  "ecmp_addrs" => [],
                  "asn" => %{"asn" => 64_513, "org" => "Example Edge AS64513"},
                  "mpls_labels" => nil,
                  "sent" => 10,
                  "received" => 9,
                  "loss_pct" => 10.0,
                  "last_us" => 3_400,
                  "avg_us" => 3_200,
                  "min_us" => 2_900,
                  "max_us" => 3_800,
                  "stddev_us" => 250,
                  "jitter_us" => 140,
                  "jitter_worst_us" => 400,
                  "jitter_interarrival_us" => 160,
                  "unreachable_code" => 3,
                  "reply_unreachable" => 1,
                  "reply_synack" => 8
                }
              ]
            }
          }
        ]
      }

      status = %{agent_id: "agent-test-01", gateway_id: "gw-test-01", partition: "default"}
      edge_payload = ScheduledMtrTrace.to_ingestor_payload(decoded)

      assert {:ok, %{traces: edge_traces, hops: edge_hops}} =
               MtrMetricsIngestor.rows(edge_payload, status)

      assert {:ok, %{traces: legacy_traces, hops: legacy_hops}} =
               MtrMetricsIngestor.rows(legacy_payload, status)

      assert edge_traces == legacy_traces
      assert edge_hops == legacy_hops
    end
  end

  describe "serviceradar.workload_identity.snapshot contract and projector" do
    test "is registered in ContractCatalog as a standing-grant contract" do
      assert {:ok, spec} = ContractCatalog.fetch({"serviceradar.workload_identity.snapshot", 1})
      assert spec.authority == :standing_grant
      assert spec.projector == WorkloadIdentity
      assert spec.max_projected_rows == 10_000
      assert spec.write_bytes_per_row == 8_192
      assert spec.package_id == "serviceradar.agent.workload_identity"
    end

    test "decodes populated and empty disabled snapshots and refuses malformed records" do
      populated = %WorkloadIdentitySnapshotV1{
        observed_at_unix_nano: 1_780_000_000_000_000_000,
        enabled: true,
        count: 1,
        identities: [
          %WorkloadIdentityContainerLookupV1{
            container_id: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
            identity: %WorkloadIdentityRecordV1{
              container_id: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
              pod_name: "api-server-0",
              has_runtime_pid: true,
              runtime_pid: 4242
            }
          }
        ]
      }

      populated_payload = WorkloadIdentitySnapshotV1.encode(populated)

      populated_record = %EdgeRecordV1{
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(populated_payload),
        uncompressed_size: byte_size(populated_payload),
        projected_row_count: 1,
        projected_write_bytes: 8_192,
        payload: populated_payload
      }

      assert {:ok, ^populated} = WorkloadIdentity.decode(populated_record)

      empty = %WorkloadIdentitySnapshotV1{
        observed_at_unix_nano: 1_780_000_000_000_000_000,
        enabled: false,
        degradation_reason: "Disabled"
      }

      empty_payload = WorkloadIdentitySnapshotV1.encode(empty)

      empty_record = %EdgeRecordV1{
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(empty_payload),
        uncompressed_size: byte_size(empty_payload),
        projected_row_count: 1,
        projected_write_bytes: 8_192,
        payload: empty_payload
      }

      assert {:ok, ^empty} = WorkloadIdentity.decode(empty_record)

      assert {:error, :workload_identity_snapshot_row_count} =
               WorkloadIdentity.decode(%{empty_record | projected_row_count: 2})

      missing_container = %WorkloadIdentitySnapshotV1{
        observed_at_unix_nano: 1_780_000_000_000_000_000,
        enabled: true,
        identities: [%WorkloadIdentityContainerLookupV1{container_id: ""}]
      }

      missing_payload = WorkloadIdentitySnapshotV1.encode(missing_container)

      assert {:error, :workload_identity_no_container_id} =
               WorkloadIdentity.decode(%EdgeRecordV1{
                 payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
                 compression: :EDGE_RECORD_COMPRESSION_NONE,
                 encoded_size: byte_size(missing_payload),
                 uncompressed_size: byte_size(missing_payload),
                 projected_row_count: 1,
                 projected_write_bytes: 8_192,
                 payload: missing_payload
               })
    end
  end

  describe "serviceradar.endpoint_inventory.scan contract and projector" do
    test "is registered in ContractCatalog as a standing-grant contract" do
      assert {:ok, spec} = ContractCatalog.fetch({"serviceradar.endpoint_inventory.scan", 1})
      assert spec.authority == :standing_grant
      assert spec.projector == EndpointInventory
      assert spec.max_projected_rows == 1
      assert spec.write_bytes_per_row == 16_384
      assert spec.package_id == "serviceradar.agent.endpoint_inventory"
    end

    test "decodes a valid scan payload and rebuilds the ingestor map" do
      scan = %EndpointInventoryScanPayloadV1{
        schema_version: "serviceradar.endpoint_inventory.scan.v1",
        agent_id: "agent-dusk-01",
        scan_id: "scan-01",
        collector_version: "1.2.3",
        state: "scanned",
        coverage_state: "complete",
        config_hash: "cfg-01",
        last_scan_at: "2026-07-14T12:00:00Z",
        last_successful_scan_at: "2026-07-14T12:00:00Z",
        os: %EndpointInventoryOSInfoV1{
          name: "SyntheticLinux",
          id: "synthetic",
          version: "1.0"
        },
        enabled_plugins: ["os/dpkg"],
        detected_plugins: ["os/dpkg"],
        diagnostics: [
          %EndpointInventorySourceSummaryV1{
            name: "os/dpkg",
            type: "os",
            state: "scanned",
            has_detected: true,
            detected: true,
            package_count: 1,
            duration_ms: 15
          }
        ],
        package_count: 1,
        package_set_hash: "pkg-hash-01",
        artifact_hash: "art-hash-01",
        hash_algorithm: "sha256-v1",
        upload_reason: "changed",
        duration_ms: 15,
        standing_question_result_counts: [
          %EndpointInventoryStandingQuestionResultCountV1{
            question_id: "q-openssl",
            matched: true,
            count: 1
          }
        ],
        sbom: %EndpointInventoryCycloneDXBOMV1{
          bom_format: "CycloneDX",
          spec_version: "1.6",
          version: 1,
          components: [
            %EndpointInventoryCycloneDXComponentV1{
              type: "library",
              name: "openssl",
              version: "3.0.11",
              purl: "pkg:deb/debian/openssl@3.0.11?arch=amd64"
            }
          ]
        },
        metadata_json: Jason.encode!(%{"reason" => "initial_scan"})
      }

      payload = EndpointInventoryScanPayloadV1.encode(scan)

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(payload),
        uncompressed_size: byte_size(payload),
        projected_row_count: 1,
        projected_write_bytes: 16_384,
        payload: payload
      }

      assert {:ok, decoded} = EndpointInventory.decode(record)
      assert decoded == scan

      rebuilt = EndpointInventory.to_ingestor_payload(decoded, "agent-bound-01")
      assert rebuilt["agent_id"] == "agent-bound-01"
      assert rebuilt["scan_id"] == "scan-01"
      assert rebuilt["package_count"] == 1

      assert rebuilt["standing_question_result_counts"] == [
               %{"question_id" => "q-openssl", "matched" => true, "count" => 1}
             ]

      assert rebuilt["metadata"] == %{"reason" => "initial_scan"}
      assert [%{"name" => "os/dpkg", "detected" => true}] = rebuilt["diagnostics"]

      assert %{"bomFormat" => "CycloneDX", "components" => [%{"name" => "openssl"}]} =
               rebuilt["sbom"]
    end

    test "decodes a compressed >512 KiB scan record and preserves occurrence locations and delta paths" do
      npm_prop = %EndpointInventoryCycloneDXPropertyV1{
        name: "serviceradar:package_manager",
        value: "npm"
      }

      components =
        [
          %EndpointInventoryCycloneDXComponentV1{
            type: "library",
            name: "example-lib",
            version: "1.0.0",
            purl: "pkg:npm/example-lib@1.0.0",
            properties: [npm_prop],
            occurrence_locations: ["/srv/two/package.json", "/srv/one/package.json"]
          },
          %EndpointInventoryCycloneDXComponentV1{
            type: "library",
            name: "example-lib",
            version: "1.3.0",
            purl: "pkg:npm/example-lib@1.3.0",
            properties: [npm_prop],
            occurrence_locations: ["/srv/three/package.json"]
          }
        ] ++
          for index <- 1..4_000 do
            %EndpointInventoryCycloneDXComponentV1{
              type: "library",
              name: "synthetic-lib-#{index}",
              version: "1.0.0",
              purl: "pkg:npm/synthetic-lib-#{index}@1.0.0",
              properties: [npm_prop],
              occurrence_locations: ["/srv/app/node_modules/synthetic-lib-#{index}/package.json"]
            }
          end

      scan = %EndpointInventoryScanPayloadV1{
        schema_version: "serviceradar.endpoint_inventory.scan.v1",
        agent_id: "agent-large-01",
        scan_id: "scan-large-01",
        state: "scanned",
        coverage_state: "complete",
        package_count: length(components),
        upload_reason: "changed",
        sbom: %EndpointInventoryCycloneDXBOMV1{
          bom_format: "CycloneDX",
          spec_version: "1.6",
          version: 1,
          components: components
        },
        package_delta: %EndpointInventoryPackageSetDeltaV1{
          schema: "serviceradar.endpoint_inventory.package_delta.v1",
          base_package_set_hash: "base-hash",
          target_package_set_hash: "target-hash",
          added: [
            %EndpointInventoryPackageV1{
              name: "example-lib",
              version: "1.3.0",
              manager: "npm",
              purl: "pkg:npm/example-lib@1.3.0",
              paths: ["/srv/three/package.json"]
            }
          ],
          changed: [
            %EndpointInventoryPackageChangeV1{
              name: "example-lib",
              version: "1.0.0",
              manager: "npm",
              purl: "pkg:npm/example-lib@1.0.0",
              paths: ["/srv/two/package.json", "/srv/one/package.json"]
            }
          ]
        }
      }

      uncompressed = EndpointInventoryScanPayloadV1.encode(scan)
      assert byte_size(uncompressed) > 524_288

      compressed = IO.iodata_to_binary(:zstd.compress(uncompressed))
      assert byte_size(compressed) <= 524_288

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_ZSTD,
        encoded_size: byte_size(compressed),
        uncompressed_size: byte_size(uncompressed),
        payload_sha256: :crypto.hash(:sha256, compressed),
        projected_row_count: 1,
        projected_write_bytes: 16_384,
        payload: compressed
      }

      assert :ok = Compression.admit_record(record)
      assert {:ok, decoded} = EndpointInventory.decode(record)
      assert length(decoded.sbom.components) == 4_002

      rebuilt = EndpointInventory.to_ingestor_payload(decoded, "agent-large-01")
      assert [%{"paths" => ["/srv/three/package.json"]}] = rebuilt["package_delta"]["added"]

      assert [%{"paths" => ["/srv/two/package.json", "/srv/one/package.json"]}] =
               rebuilt["package_delta"]["changed"]

      normalized = EndpointInventoryPackageSet.normalize_packages(rebuilt)
      example_versions = Enum.filter(normalized, &(&1.name == "example-lib"))

      assert Enum.map(example_versions, &{&1.version, &1.evidence["paths"]}) == [
               {"1.0.0", ["/srv/one/package.json", "/srv/two/package.json"]},
               {"1.3.0", ["/srv/three/package.json"]}
             ]
    end

    test "decodes delta origin evidence across added and changed packages" do
      scan = %EndpointInventoryScanPayloadV1{
        schema_version: "serviceradar.endpoint_inventory.scan.v1",
        agent_id: "agent-origin-01",
        scan_id: "scan-origin-01",
        state: "scanned",
        coverage_state: "complete",
        hash_algorithm: "sha256-v2",
        upload_reason: "changed",
        package_count: 3,
        package_delta: %EndpointInventoryPackageSetDeltaV1{
          schema: "serviceradar.endpoint_inventory.package_delta.v1",
          base_package_set_hash: "base-origin-hash",
          target_package_set_hash: "target-origin-hash",
          hash_algorithm: "sha256-v2",
          added: [
            %EndpointInventoryPackageV1{
              name: "synth-rpm-pkg",
              version: "2.0.1-3.el9",
              architecture: "x86_64",
              manager: "rpm",
              purl: "pkg:rpm/rpm/synth-rpm-pkg@2.0.1-3.el9?arch=x86_64",
              origin: %EndpointInventoryPackageOriginV1{
                evidence_version: 1,
                rpm_vendor: "Example Linux Project",
                rpm_packager: "Example Build System <build@example.org>",
                signing_key_id: "0A1B2C3D4E5F6071",
                signing_key_fingerprint: "0000000000000000000000000A1B2C3D4E5F6071"
              }
            },
            %EndpointInventoryPackageV1{
              name: "synth-local-empty",
              version: "0.1",
              architecture: "all",
              manager: "dpkg",
              purl: "pkg:deb/debian/synth-local-empty@0.1?arch=all",
              origin: %EndpointInventoryPackageOriginV1{evidence_version: 1}
            },
            %EndpointInventoryPackageV1{
              name: "synth-uncollected",
              version: "0.9-r0",
              architecture: "x86_64",
              manager: "apk",
              purl: "pkg:apk/alpine/synth-uncollected@0.9-r0?arch=x86_64",
              origin: %EndpointInventoryPackageOriginV1{
                evidence_version: 0,
                apk_repository_tag: "should-be-ignored"
              }
            }
          ],
          changed: [
            %EndpointInventoryPackageChangeV1{
              name: "synth-apk-pinned",
              version: "3.1.0-r0",
              architecture: "x86_64",
              manager: "apk",
              purl: "pkg:apk/alpine/synth-apk-pinned@3.1.0-r0?arch=x86_64",
              origin: %EndpointInventoryPackageOriginV1{
                evidence_version: 1,
                apk_repository_tag: "testing"
              }
            }
          ]
        }
      }

      payload = EndpointInventoryScanPayloadV1.encode(scan)

      record = %EdgeRecordV1{
        source_authorization: nil,
        payload_family: :EDGE_RECORD_PAYLOAD_FAMILY_RECORD_BATCH_V1,
        compression: :EDGE_RECORD_COMPRESSION_NONE,
        encoded_size: byte_size(payload),
        uncompressed_size: byte_size(payload),
        projected_row_count: 1,
        projected_write_bytes: 16_384,
        payload: payload
      }

      assert {:ok, decoded} = EndpointInventory.decode(record)
      rebuilt = EndpointInventory.to_ingestor_payload(decoded, "agent-origin-01")

      added =
        EndpointInventoryPackageSet.normalize_delta_packages(rebuilt["package_delta"]["added"])

      changed =
        EndpointInventoryPackageSet.normalize_delta_packages(rebuilt["package_delta"]["changed"])

      by_name = Map.new(added ++ changed, &{&1.name, &1})

      assert by_name["synth-rpm-pkg"].origin_evidence_version == 1
      assert by_name["synth-rpm-pkg"].origin_rpm_vendor == "Example Linux Project"

      assert by_name["synth-rpm-pkg"].origin_rpm_packager ==
               "Example Build System <build@example.org>"

      assert by_name["synth-rpm-pkg"].origin_signing_key_id == "0A1B2C3D4E5F6071"

      assert by_name["synth-rpm-pkg"].origin_signing_key_fingerprint ==
               "0000000000000000000000000A1B2C3D4E5F6071"

      assert by_name["synth-local-empty"].origin_evidence_version == 1
      assert by_name["synth-local-empty"].origin_apt_source == nil

      assert EndpointInventoryPackageSet.coordinate_key(by_name["synth-local-empty"]) =~
               " origin:"

      assert by_name["synth-uncollected"].origin_evidence_version == nil
      assert by_name["synth-uncollected"].origin_apk_repository_tag == nil

      assert EndpointInventoryPackageSet.coordinate_key(by_name["synth-uncollected"]) ==
               "purl:pkg:apk/alpine/synth-uncollected@0.9-r0?arch=x86_64"

      assert by_name["synth-apk-pinned"].origin_evidence_version == 1
      assert by_name["synth-apk-pinned"].origin_apk_repository_tag == "testing"
    end
  end
end
