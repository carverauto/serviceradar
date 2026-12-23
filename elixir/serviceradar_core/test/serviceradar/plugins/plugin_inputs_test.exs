defmodule ServiceRadar.Plugins.PluginInputsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.PluginInputs

  test "validate accepts non-plugin-input payloads" do
    assert :ok = PluginInputs.validate(%{"foo" => "bar"})
  end

  test "validate accepts valid plugin inputs payload" do
    payload = %{
      "schema" => PluginInputs.schema_id(),
      "policy_id" => "policy-1",
      "policy_version" => 3,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z",
      "inputs" => [
        %{
          "name" => "targets",
          "entity" => "devices",
          "query" => "in:devices type:camera",
          "chunk_index" => 0,
          "chunk_total" => 1,
          "chunk_hash" => String.duplicate("b", 64),
          "items" => [%{"uid" => "sr:device:1", "ip" => "10.0.0.1"}]
        }
      ]
    }

    assert :ok = PluginInputs.validate(payload)
  end

  test "validate rejects missing required input fields" do
    payload = %{
      "schema" => PluginInputs.schema_id(),
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z",
      "inputs" => [%{"name" => "targets", "entity" => "devices", "items" => [%{"uid" => "x"}]}]
    }

    assert {:error, errors} = PluginInputs.validate(payload)
    assert Enum.any?(errors, &String.contains?(&1, "query"))
  end

  test "chunk_single_input_payloads creates deterministic chunk hashes" do
    base = %{
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z"
    }

    input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices type:camera"
    }

    items =
      Enum.map(1..5, fn idx ->
        %{"uid" => "sr:device:#{idx}", "ip" => "10.0.0.#{idx}"}
      end)

    assert {:ok, payloads_a} =
             PluginInputs.chunk_single_input_payloads(base, input, items, chunk_size: 2)

    assert {:ok, payloads_b} =
             PluginInputs.chunk_single_input_payloads(base, input, items, chunk_size: 2)

    assert length(payloads_a) == 3

    hashes_a = Enum.map(payloads_a, fn p -> hd(p["inputs"])["chunk_hash"] end)
    hashes_b = Enum.map(payloads_b, fn p -> hd(p["inputs"])["chunk_hash"] end)
    assert hashes_a == hashes_b
  end

  test "chunk_single_input_payloads re-chunks to fit size limits" do
    base = %{
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z"
    }

    input = %{
      "name" => "interfaces",
      "entity" => "interfaces",
      "query" => "in:interfaces"
    }

    items =
      Enum.map(1..4, fn idx ->
        %{"id" => "if-#{idx}", "description" => String.duplicate("z", 600)}
      end)

    assert {:ok, payloads} =
             PluginInputs.chunk_single_input_payloads(base, input, items,
               chunk_size: 4,
               hard_limit_bytes: 1200
             )

    assert length(payloads) > 1

    assert Enum.all?(payloads, fn payload ->
             PluginInputs.payload_size_bytes(payload) <= 1200
           end)
  end

  test "envelope_keys/0 is exactly the platform-owned top-level key set" do
    # AssignmentParams drops these before checking a package config_schema, so
    # adding an operator-facing property to @schema without noticing would
    # silently exempt it from schema validation.
    assert PluginInputs.envelope_keys() ==
             ~w(agent_id generated_at inputs policy_id policy_version schema template)
  end

  test "single_chunk never splits, even where the size limit would force it" do
    base = %{
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z"
    }

    input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices"
    }

    items = Enum.map(1..4, &%{"uid" => "sr:device:#{&1}"})

    assert {:ok, [payload]} =
             PluginInputs.chunk_single_input_payloads(base, input, items,
               chunk_size: 2,
               single_chunk: true
             )

    assert [%{"chunk_index" => 0, "chunk_total" => 1, "items" => delivered}] = payload["inputs"]
    assert length(delivered) == 4
    assert :ok = PluginInputs.validate(payload)
  end

  test "single_chunk reports an oversized payload instead of splitting it" do
    base = %{
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-02-21T21:00:00Z"
    }

    input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices"
    }

    items =
      Enum.map(1..4, fn idx ->
        %{"uid" => "sr:device:#{idx}", "hostname" => String.duplicate("z", 600)}
      end)

    assert {:error, [message]} =
             PluginInputs.chunk_single_input_payloads(base, input, items,
               single_chunk: true,
               hard_limit_bytes: 1200
             )

    assert message =~ "above the 1200 byte limit"
    assert message =~ "narrow the target query"
  end

  test "paginated_targets delivers 2,400 synthetic targets in one payload and externalizes compactly" do
    base = %{
      "policy_id" => "policy-fleet-cam",
      "policy_version" => 2,
      "agent_id" => "agent-site-01",
      "generated_at" => "2026-12-21T16:00:00Z",
      "template" => %{"event_mode" => "mqtt_push"}
    }

    input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices vendor:AXIS"
    }

    items =
      Enum.map(1..2_400, fn idx ->
        octet = rem(idx - 1, 250) + 1
        prefix = Enum.at(["192.0.2", "198.51.100", "203.0.113"], rem(div(idx - 1, 250), 3))

        %{
          "uid" => "sr:device:cam-#{String.pad_leading(to_string(idx), 4, "0")}",
          "ip" => "#{prefix}.#{octet}",
          "vendor" => "AXIS"
        }
      end)

    # Legacy mode chunks into 24 payloads of 100 items without paginated delivery metadata.
    assert {:ok, legacy_payloads} = PluginInputs.chunk_single_input_payloads(base, input, items)
    assert length(legacy_payloads) == 24
    refute Map.has_key?(hd(hd(legacy_payloads)["inputs"]), "delivery")

    # Paginated mode keeps all 2,400 items in a single assignment payload.
    assert {:ok, [paginated]} =
             PluginInputs.chunk_single_input_payloads(base, input, items, paginated_targets: true)

    assert PluginInputs.paginated_payload?(paginated)
    assert :ok == PluginInputs.validate(paginated)

    assert [%{"delivery" => "paginated", "item_count" => 2_400, "items" => delivered}] =
             paginated["inputs"]

    assert length(delivered) == 2_400

    # Externalizing strips items out of wasm_params into the host-only target-pages envelope.
    {wasm_params, host_params} = PluginInputs.externalize_paginated_targets(paginated)
    assert :ok == PluginInputs.validate(wasm_params)
    assert PluginInputs.payload_size_bytes(wasm_params) < 2_048

    assert [%{"delivery" => "paginated", "item_count" => 2_400, "items" => []}] =
             wasm_params["inputs"]

    assert host_params["schema"] == PluginInputs.target_pages_schema_id()
    assert [%{"items" => host_items}] = host_params["inputs"]
    assert length(host_items) == 2_400
  end

  test "legacy validate still rejects inline payloads exceeding 500 items" do
    oversized_legacy = %{
      "schema" => PluginInputs.schema_id(),
      "policy_id" => "policy-legacy",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-12-21T16:00:00Z",
      "inputs" => [
        %{
          "name" => "targets",
          "entity" => "devices",
          "query" => "in:devices",
          "chunk_index" => 0,
          "chunk_total" => 1,
          "chunk_hash" => String.duplicate("a", 64),
          "items" => Enum.map(1..501, &%{"uid" => "sr:device:#{&1}", "ip" => "192.0.2.1"})
        }
      ]
    }

    assert {:error, _errors} = PluginInputs.validate(oversized_legacy)
  end

  test "paginated validation rejects mixed-mode payloads, explicit inline delivery, and mismatched item_count" do
    base = %{
      "schema" => PluginInputs.schema_id(),
      "policy_id" => "policy-1",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-12-21T16:00:00Z"
    }

    paginated_input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices",
      "chunk_index" => 0,
      "chunk_total" => 1,
      "chunk_hash" => String.duplicate("a", 64),
      "delivery" => "paginated",
      "item_count" => 1,
      "items" => [%{"uid" => "sr:device:1", "ip" => "192.0.2.1"}]
    }

    inline_input = %{
      "name" => "other",
      "entity" => "devices",
      "query" => "in:devices",
      "chunk_index" => 0,
      "chunk_total" => 1,
      "chunk_hash" => String.duplicate("b", 64),
      "items" => [%{"uid" => "sr:device:2", "ip" => "192.0.2.2"}]
    }

    # Mixed-mode payload cannot use one paginated block to relax inline limits.
    mixed = Map.put(base, "inputs", [paginated_input, inline_input])
    refute PluginInputs.paginated_payload?(mixed)
    assert {:error, _errors} = PluginInputs.validate(mixed)

    # Explicit "delivery" => "inline" is not accepted.
    explicit_inline =
      Map.put(base, "inputs", [Map.put(inline_input, "delivery", "inline")])

    assert {:error, _errors} = PluginInputs.validate(explicit_inline)

    # Mismatched item_count against non-empty items is rejected.
    mismatched_count =
      Map.put(base, "inputs", [Map.put(paginated_input, "item_count", 5)])

    assert {:error, errors} = PluginInputs.validate(mismatched_count)
    assert Enum.any?(errors, &(&1 =~ "item_count"))
  end

  test "paginated mode enforces the 2 MiB Wasm limit on compact config and single target items" do
    input = %{
      "name" => "targets",
      "entity" => "devices",
      "query" => "in:devices"
    }

    # A 3 MiB template exceeds Wasm get_config bounds even after externalizing targets.
    oversized_template_base = %{
      "policy_id" => "policy-big-template",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-12-21T16:00:00Z",
      "template" => %{"blob" => String.duplicate("t", 2_200_000)}
    }

    assert {:error, template_errors} =
             PluginInputs.chunk_single_input_payloads(
               oversized_template_base,
               input,
               [%{"uid" => "sr:device:1", "ip" => "192.0.2.1"}],
               paginated_targets: true
             )

    assert Enum.any?(template_errors, &(&1 =~ "Wasm payload limit"))

    # A single >2 MiB target cannot be fetched even with limit=1 and must be rejected.
    normal_base = %{
      "policy_id" => "policy-big-item",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-12-21T16:00:00Z"
    }

    oversized_item = %{
      "uid" => "sr:device:huge",
      "ip" => "198.51.100.1",
      "blob" => String.duplicate("x", 2_200_000)
    }

    assert {:error, item_errors} =
             PluginInputs.chunk_single_input_payloads(
               normal_base,
               input,
               [oversized_item],
               paginated_targets: true
             )

    assert Enum.any?(item_errors, &(&1 =~ "Wasm page payload limit"))
  end

  test "a single-chunk consolidated input keeps every target of 300 rules in one payload and drops unreferenced rule_bindings" do
    rule_ids = Enum.map(1..300, &"rule-#{&1}")

    base = %{
      "policy_id" => "network-credential-plugin:axis-camera:camera_inventory",
      "policy_version" => 1,
      "agent_id" => "agent-1",
      "generated_at" => "2026-12-22T00:00:00Z",
      "template" => %{
        "rule_bindings" =>
          Map.new(["rule-unused" | rule_ids], &{&1, %{"username" => "user-#{&1}"}})
      }
    }

    input = %{name: "targets", entity: "devices", query: "in:devices"}

    items =
      Enum.map(1..300, fn n ->
        %{
          "uid" => "sr:dev:#{n}",
          "ip" => "192.0.2.#{rem(n, 250) + 1}",
          "credential_rule_id" => "rule-#{n}"
        }
      end)

    assert {:ok, [payload]} =
             PluginInputs.chunk_single_input_payloads(
               base,
               input,
               items,
               paginated_targets: true,
               single_chunk: true
             )

    [%{"items" => delivered}] = payload["inputs"]
    assert length(delivered) == 300

    bindings = get_in(payload, ["template", "rule_bindings"])
    assert bindings |> Map.keys() |> Enum.sort() == Enum.sort(rule_ids)
    refute Map.has_key?(bindings, "rule-unused")
  end

  test "a consolidated payload reserves Wasm room for the credentials each brokered rule binding receives at delivery" do
    input = %{name: "targets", entity: "devices", query: "in:devices"}

    plan = fn rule_count, binding ->
      rule_ids = Enum.map(1..rule_count, &"rule-#{&1}")

      base = %{
        "policy_id" => "network-credential-plugin:axis-camera:camera_inventory",
        "policy_version" => 1,
        "agent_id" => "agent-1",
        "generated_at" => "2026-12-22T00:00:00Z",
        "template" => %{"rule_bindings" => Map.new(rule_ids, &{&1, binding})}
      }

      items =
        Enum.map(1..rule_count, fn n ->
          %{
            "uid" => "sr:dev:#{n}",
            "ip" => "192.0.2.#{rem(n, 250) + 1}",
            "credential_rule_id" => "rule-#{n}"
          }
        end)

      PluginInputs.chunk_single_input_payloads(base, input, items,
        paginated_targets: true,
        single_chunk: true
      )
    end

    brokered = %{
      "credential_broker" => %{"schema" => "serviceradar.edge_credential_broker_grant.v1"},
      "api_token_secret_ref" => "credentialref:network-credential-secret:example"
    }

    assert {:ok, [_payload]} = plan.(100, brokered)
    assert {:ok, [_payload]} = plan.(200, %{"username" => "user"})

    assert {:error, errors} = plan.(200, brokered)
    assert Enum.any?(errors, &(&1 =~ "Wasm payload limit"))
  end
end
