defmodule ServiceRadar.NetworkConfig.RelayAndDispatchTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ServiceRadar.Edge.AddonReturn
  alias ServiceRadar.NetworkConfig.RelayConsumer
  alias ServiceRadar.NetworkConfig.RelayReassembler
  alias ServiceRadar.NetworkConfig.ReturnDispatcher

  test "reassembles chunked relay frames, preserves ack handles until final chunk, and verifies SHA-256 and byte length" do
    body = "hostname edge01.example.net\n" <> String.duplicate("interface Eth1\n", 200)
    part1 = binary_part(body, 0, div(byte_size(body), 2))
    part2 = binary_part(body, byte_size(part1), byte_size(body) - byte_size(part1))
    hash = :sha256 |> :crypto.hash(body) |> Base.encode16(case: :lower)
    origin = %{agent_id: "agent-01", addon_instance: Ecto.UUID.generate()}

    chunk0 = %{
      "schema" => "serviceradar.ncm_record.v1",
      "return_id" => "ncm-ret-1",
      "operation" => "backup",
      "device_uid" => "sr:edge01",
      "config_kind" => "running",
      "vendor_syntax" => "arista_eos",
      "scope_paths" => ["openconfig:/interfaces/interface[name=Ethernet1]/config"],
      "status" => "succeeded",
      "includes_implicit_defaults" => true,
      "trace_redacted" => "<secret_redacted>",
      "chunk_index" => 0,
      "total_chunks" => 2,
      "total_bytes" => byte_size(body),
      "total_sha256" => hash,
      "data_b64" => Base.encode64(part1)
    }

    chunk1 = %{chunk0 | "chunk_index" => 1, "data_b64" => Base.encode64(part2)}

    assert {:pending, buf} =
             RelayConsumer.ingest_chunk(%{}, chunk0, origin: origin, ack_handle: "reply-0")

    assert {:ok, result, %{}, ["reply-0", "reply-1"]} =
             RelayConsumer.ingest_chunk(buf, chunk1, origin: origin, ack_handle: "reply-1")

    assert result["body"] == body
    assert result["return_id"] == "ncm-ret-1"
    assert result["scope_paths"] == ["openconfig:/interfaces/interface[name=Ethernet1]/config"]
    assert result["includes_implicit_defaults"] == true
    assert result["attested_agent_id"] == "agent-01"
    assert result["attested_addon_instance"] == origin.addon_instance

    # Mismatched includes_implicit_defaults across chunks fails closed
    assert {:pending, mismatch_buf} =
             RelayConsumer.ingest_chunk(%{}, chunk0, origin: origin, ack_handle: "m0")

    assert {:error, :inconsistent_chunk_metadata, %{}, ["m0", "m1"]} =
             RelayConsumer.ingest_chunk(
               mismatch_buf,
               Map.put(chunk1, "includes_implicit_defaults", false),
               origin: origin,
               ack_handle: "m1"
             )
  end

  test "rejects missing SHA-256, mismatched SHA-256, inconsistent chunks, and bad field types" do
    base = %{
      "schema" => "serviceradar.ncm_record.v1",
      "return_id" => "ncm-ret-bad",
      "operation" => "backup",
      "device_uid" => "sr:edge01",
      "config_kind" => "running",
      "vendor_syntax" => "cisco_ios",
      "status" => "succeeded",
      "chunk_index" => 0,
      "total_chunks" => 1,
      "total_bytes" => 8,
      "total_sha256" => String.duplicate("0", 64),
      "data_b64" => Base.encode64("tampered")
    }

    assert {:error, :sha256_mismatch, %{}, ["r1"]} =
             RelayConsumer.ingest_chunk(%{}, base, ack_handle: "r1")

    assert {:error, :invalid_total_sha256, %{}, ["r2"]} =
             RelayConsumer.ingest_chunk(%{}, Map.put(base, "total_sha256", ""), ack_handle: "r2")

    assert {:error, :invalid_field_type, %{}, ["r3"]} =
             RelayConsumer.ingest_chunk(%{}, Map.put(base, "error", 123), ack_handle: "r3")

    assert {:error, :invalid_field_type, %{}, ["r3b"]} =
             RelayConsumer.ingest_chunk(
               %{},
               Map.put(base, "includes_implicit_defaults", "yes"),
               ack_handle: "r3b"
             )

    assert {:error, :invalid_total_chunks, %{}, ["r4"]} =
             RelayConsumer.ingest_chunk(%{}, Map.put(base, "total_chunks", 2049),
               ack_handle: "r4"
             )

    assert {:error, :invalid_total_sha256} =
             RelayReassembler.validate_chunk(Map.put(base, "total_sha256", 12_345))

    assert {%{}, []} =
             RelayReassembler.maybe_evict_for_budget(
               %{},
               Map.put(base, "total_sha256", 12_345),
               nil
             )
  end

  test "relay reassembler evicts stale assemblies and reclaims poll headroom at full buffer" do
    now = System.monotonic_time(:millisecond)
    stale_mono = now - RelayReassembler.stale_assembly_ms() - 1_000

    stale_entry = %{
      handles: %{0 => "stale-0", 1 => "stale-1"},
      released_handles: [],
      inserted_mono: stale_mono,
      last_activity_mono: stale_mono
    }

    fresh_entry = %{
      handles: %{0 => "fresh-0"},
      released_handles: [],
      inserted_mono: now,
      last_activity_mono: now
    }

    chunks = %{"stale" => stale_entry, "fresh" => fresh_entry}
    assert {kept, ["stale-0", "stale-1"]} = RelayReassembler.evict_stale(chunks, now)
    assert Map.keys(kept) == ["fresh"]

    full_handles = Map.new(0..(RelayReassembler.max_buffered_frames() - 1), &{&1, "h-#{&1}"})

    full_chunks = %{
      "full" => %{
        handles: full_handles,
        released_handles: [],
        inserted_mono: now,
        last_activity_mono: now
      }
    }

    assert {after_evict, evicted} = RelayReassembler.evict_for_poll_room(full_chunks, 64)

    assert RelayReassembler.buffered_frame_count(after_evict) <=
             RelayReassembler.max_buffered_frames() - 64

    assert length(evicted) == RelayReassembler.max_buffered_frames()
  end

  test "relay consumer window distinguishes same-sequence redelivery from distinct-sequence duplicate publishes" do
    assert Keyword.fetch!(RelayConsumer.durable_options(), :max_ack_pending) >= 16_384

    origin = %{agent_id: "agent-01", addon_instance: Ecto.UUID.generate()}
    total = 260
    chunk_bytes = "0123456789abcdef"
    full_body = String.duplicate(chunk_bytes, total)
    hash = :sha256 |> :crypto.hash(full_body) |> Base.encode16(case: :lower)

    base = %{
      "schema" => "serviceradar.ncm_record.v1",
      "return_id" => "ncm-ret-many",
      "operation" => "backup",
      "device_uid" => "sr:edge01",
      "config_kind" => "running",
      "vendor_syntax" => "cisco_ios",
      "status" => "succeeded",
      "total_chunks" => total,
      "total_bytes" => byte_size(full_body),
      "total_sha256" => hash,
      "data_b64" => Base.encode64(chunk_bytes)
    }

    js_ack = fn delivered, stream_seq, consumer_seq ->
      "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.#{delivered}.#{stream_seq}.#{consumer_seq}.1700000000.0"
    end

    buf =
      Enum.reduce(0..(total - 2), %{}, fn idx, acc ->
        {:pending, next} =
          RelayConsumer.ingest_chunk(acc, Map.put(base, "chunk_index", idx),
            origin: origin,
            ack_handle: js_ack.(1, idx + 1, idx + 1)
          )

        next
      end)

    # Same stream sequence (1) redelivered (delivery_count 2) replaces handle without premature release.
    redelivered_0 = js_ack.(2, 1, 500)

    assert {:pending, buf} =
             RelayConsumer.ingest_chunk(buf, Map.put(base, "chunk_index", 0),
               origin: origin,
               ack_handle: redelivered_0
             )

    [{_k, entry}] = Map.to_list(buf)
    assert entry.handles[0] == redelivered_0
    assert entry.released_handles == []
    assert entry.dup_handles == []

    # Distinct stream sequence (999) for chunk 0 releases only the older distinct sequence (1).
    republished_0 = js_ack.(1, 999, 501)

    assert {:pending, buf} =
             RelayConsumer.ingest_chunk(buf, Map.put(base, "chunk_index", 0),
               origin: origin,
               ack_handle: republished_0
             )

    {buf, released} = RelayReassembler.drain_released_handles(buf)
    assert released == [redelivered_0]

    # Opaque non-JetStream duplicate handle fails closed: retained in dup_handles until finalization.
    assert {:pending, buf} =
             RelayConsumer.ingest_chunk(buf, Map.put(base, "chunk_index", 1),
               origin: origin,
               ack_handle: "opaque-dup-1"
             )

    {buf, released_opaque} = RelayReassembler.drain_released_handles(buf)
    assert released_opaque == []

    final_handle = js_ack.(1, total, total)

    assert {:ok, result, %{}, handles} =
             RelayConsumer.ingest_chunk(buf, Map.put(base, "chunk_index", total - 1),
               origin: origin,
               ack_handle: final_handle
             )

    assert result["body"] == full_body
    assert republished_0 in handles
    assert "opaque-dup-1" in handles
    assert js_ack.(1, 2, 2) in handles
    refute redelivered_0 in handles
  end

  test "return dispatcher sets Nats-Msg-Id compatible with AddonReturn.decode, awaits PubAck, and forbids plaintext secrets" do
    parent = self()
    instance_id = Ecto.UUID.generate()
    key_b64 = Base.encode64(:binary.copy(<<0x33>>, 32))

    assert {:ok, sealed} =
             ReturnDispatcher.seal_secrets(key_b64, "ncm-ret-42", %{
               "username" => "netops",
               "password" => Ash.UUIDv7.generate(),
               "private_key_pem" => "",
               "secret_variables" => %{}
             })

    request_ok = fn subject, payload, req_opts ->
      send(parent, {:js_request, subject, payload, req_opts})
      {:ok, %{body: Jason.encode!(%{"stream" => "ADDON_RETURNS", "seq" => 1})}}
    end

    cmd = %{
      "return_id" => "ncm-ret-42",
      "operation" => "backup",
      "device_uid" => "sr:edge01",
      "sealed_secrets" => sealed
    }

    assert :ok = ReturnDispatcher.dispatch("agent-01", instance_id, cmd, request: request_ok)

    assert_received {:js_request, "addons.returns.ncm.v1", payload, req_opts}
    headers = Keyword.fetch!(req_opts, :headers)

    assert {:ok, {"agent-01", "ncm", ^instance_id},
            %{addon_id: "ncm", instance: ^instance_id, return_id: "ncm-ret-42"}} =
             AddonReturn.decode(%{
               topic: "addons.returns.ncm.v1",
               body: payload,
               headers: headers
             })

    # Stream rejection is propagated, never swallowed.
    request_rejected = fn _subject, _payload, _req_opts ->
      {:ok, %{body: Jason.encode!(%{"error" => %{"code" => 400, "description" => "max bytes"}})}}
    end

    assert {:error, {:jetstream, _}} =
             ReturnDispatcher.dispatch("agent-01", instance_id, cmd, request: request_rejected)

    # Plaintext secrets (including PEMs and unsealed gnmi_operations) are forbidden on ADDON_RETURNS.
    for forbidden <- [
          %{"return_id" => "ncm-plain", "password" => Ash.UUIDv7.generate()},
          %{"return_id" => "ncm-cert", "client_cert_pem" => "PEM"},
          %{"return_id" => "ncm-key", "client_key_pem" => "PEM"},
          %{"return_id" => "ncm-ca", "ca_cert_pem" => "PEM"},
          %{
            "return_id" => "ncm-ops",
            "gnmi_operations" => [%{"op" => "update", "path" => "/system/config"}]
          }
        ] do
      assert {:error, :plaintext_secrets_forbidden} =
               ReturnDispatcher.dispatch("agent-01", instance_id, forbidden, request: request_ok)
    end

    assert {:error, :missing_return_id} =
             ReturnDispatcher.dispatch("agent-01", instance_id, %{"operation" => "backup"},
               request: request_ok
             )

    assert {:error, :missing_address} =
             ReturnDispatcher.dispatch("", instance_id, cmd, request: request_ok)

    oversized = %{"return_id" => "ncm-big", "fsm_json" => String.duplicate("x", 70_000)}

    assert {:error, :payload_too_large} =
             ReturnDispatcher.dispatch("agent-01", instance_id, oversized, request: request_ok)
  end

  test "relay consumer ignores empty JetStream pull control frames while still rejecting unattested deliveries" do
    parent = self()

    pid =
      start_supervised!(
        {RelayConsumer,
         name: :"ncm_relay_control_test_#{System.unique_integer([:positive])}",
         connect_on_boot: false,
         assignment_verifier: fn agent_id, instance ->
           send(parent, {:verifier_called, agent_id, instance})
           :ok
         end}
      )

    # NATS JetStream responds to no_wait pull requests on an idle stream with an
    # empty-body status frame (404 No Messages) and nil reply_to.
    control_log =
      capture_log(fn ->
        send(
          pid,
          {:msg,
           %{
             topic: "_INBOX.ncm_records.test",
             body: "",
             reply_to: nil,
             status: "404",
             description: "No Messages",
             headers: []
           }}
        )

        send(pid, {:msg, %{topic: "_INBOX.ncm_records.test", body: "", status: "408"}})
        _ = :sys.get_state(pid)
      end)

    refute control_log =~ "NCM relay"
    refute_received {:verifier_called, _, _}

    # A real JetStream delivery (non-empty $JS.ACK reply_to) without attested origin
    # headers must still be rejected and logged.
    unattested_log =
      capture_log(fn ->
        send(
          pid,
          {:msg,
           %{
             topic: "addons.records.ncm.v1",
             body: ~s({"schema":"serviceradar.ncm_record.v1"}),
             reply_to: "$JS.ACK.ADDON_RECORDS.serviceradar-ncm-records.1.1.1.1700000000.0",
             headers: []
           }}
        )

        _ = :sys.get_state(pid)
      end)

    assert unattested_log =~ "NCM relay message rejected: :missing_attested_origin"
    refute_received {:verifier_called, _, _}
  end

  test "capability probe checkpoints resume as gnmi_capabilities rather than gnmi_get" do
    alias ServiceRadar.NetworkConfig.Orchestrator.GnmiPayloads
    alias ServiceRadar.NetworkConfig.Orchestrator.TargetLifecycle

    assert TargetLifecycle.expected_operation_for(
             :diagnostic,
             :executing,
             %{"probe_capabilities" => true},
             "gnmi"
           ) == "gnmi_capabilities"

    assert {:ok, payload, %{}, %{}, []} =
             GnmiPayloads.build_operation_payload(
               %{
                 kind: :diagnostic,
                 metadata: %{"probe_capabilities" => true, "gnmi_paths" => ["/system"]}
               },
               %{state: :executing},
               "gnmi_capabilities",
               %{},
               %{tls_mode: "tls"},
               nil
             )

    assert payload.gnmi_paths == ["/system"]
    assert payload.gnmi_tls_mode == "tls"
  end
end
