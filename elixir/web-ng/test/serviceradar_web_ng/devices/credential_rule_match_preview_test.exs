defmodule ServiceRadarWebNG.Devices.CredentialRuleMatchPreviewTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Devices.CredentialRuleMatchPreview

  @moduletag :db_free

  # Hand-written SRQL ASTs in the shape `ServiceRadarSRQL.Native.parse_ast/1`
  # emits (rust/srql/src/parser): field names lowercased, `%` in a tags/metadata
  # or text value becomes `like`, a leading `!` negates, and `(a,b)` is a list.
  @asts %{
    "in:devices tags.vendor:axis tags.site:site-alpha" => [
      {"tags.vendor", "eq", "axis"},
      {"tags.site", "eq", "site-alpha"}
    ],
    "in:devices ip:192.0.2.0/24" => [{"ip", "eq", "192.0.2.0/24"}],
    "in:devices vendor:Axis type:camera" => [{"vendor", "eq", "Axis"}, {"type", "eq", "camera"}],
    "in:devices type:IOT" => [{"type", "eq", "IOT"}],
    "in:devices type_id:7" => [{"type_id", "eq", "7"}],
    "in:devices vendor_name:axis" => [{"vendor_name", "eq", "axis"}],
    "in:devices vendor_name:%axis%" => [{"vendor_name", "like", "%axis%"}],
    "in:devices tags.Vendor:axis" => [{"tags.vendor", "eq", "axis"}],
    "in:devices mac:0200000000AA" => [{"mac", "eq", "0200000000AA"}],
    "in:devices hostname:cam-%" => [{"hostname", "like", "cam-%"}],
    "in:devices vendor_name:(Axis,Hanwha) !hostname:cam-dock-02" => [
      {"vendor_name", "in", ["Axis", "Hanwha"]},
      {"hostname", "not_eq", "cam-dock-02"}
    ],
    "in:devices metadata.location:north" => [{"metadata.location", "eq", "north"}],
    "in:devices !metadata.location:north" => [{"metadata.location", "not_eq", "north"}],
    "in:devices zone:site-alpha" => [{"zone", "eq", "site-alpha"}],
    "in:devices tags.vendor:axis" => [{"tags.vendor", "eq", "axis"}]
  }

  defp parse_fn(query) do
    case Map.fetch(@asts, query) do
      {:ok, filters} ->
        {:ok,
         Jason.encode!(%{
           "entity" => "devices",
           "filters" => Enum.map(filters, fn {field, op, value} -> %{"field" => field, "op" => op, "value" => value} end)
         })}

      :error ->
        {:error, "unsupported synthetic query #{query}"}
    end
  end

  defp evaluate(devices, rules, opts \\ []) do
    CredentialRuleMatchPreview.evaluate_rules(devices, rules, Keyword.put(opts, :parse_fn, &parse_fn/1))
  end

  defp rule_fixture(overrides \\ %{}) do
    Map.merge(
      %{
        id: "rule-axis-alpha",
        name: "Site Alpha Axis Cameras",
        enabled: true,
        priority: 10,
        provider: "axis",
        purpose: "camera_inventory",
        target_query: "in:devices tags.vendor:axis tags.site:site-alpha",
        scope_type: :agent,
        scope_value: "edge-agent-alpha",
        secret_id: "secret-should-never-be-serialized",
        ca_bundle_pem: "-----BEGIN CERTIFICATE-----\nSYNTHETIC\n-----END CERTIFICATE-----"
      },
      overrides
    )
  end

  defp camera_row(idx, overrides \\ %{}) do
    Map.merge(
      %{
        ip: "192.0.2.#{rem(idx, 250) + 1}",
        hostname: "cam-alpha-#{idx}",
        name: "Camera #{idx}",
        mac: "02:00:00:00:00:10",
        vendor_name: "Axis",
        model: "Camera Model A",
        type: "camera",
        zone: "site-alpha",
        partition: "default",
        tags: ["vendor=axis", "role=camera", "site=site-alpha"]
      },
      overrides
    )
  end

  defp matched_ids(preview), do: Enum.map(preview.matched_rules, & &1.id)

  describe "evaluate_rules/3" do
    test "matches tag-scoped, CIDR-scoped, and vendor-scoped SRQL credential rules across 8,000 synthetic cameras" do
      cameras = Enum.map(1..8_000, &camera_row/1)

      rules = [
        rule_fixture(),
        rule_fixture(%{
          id: "rule-cidr",
          name: "RFC 5737 Test Subnet",
          priority: 20,
          target_query: "in:devices ip:192.0.2.0/24"
        }),
        rule_fixture(%{
          id: "rule-vendor",
          name: "Axis Vendor Rule",
          priority: 30,
          target_query: "in:devices vendor:Axis type:camera"
        }),
        rule_fixture(%{
          id: "rule-disabled",
          name: "Disabled Rule",
          enabled: false,
          target_query: "in:devices tags.vendor:axis"
        }),
        rule_fixture(%{id: "rule-agent-scheduled", name: "Scheduled Agent Integration", target_query: "in:agents"})
      ]

      preview = evaluate(cameras, rules)

      assert preview.authorized == true
      assert preview.total_devices == 8_000
      assert preview.matched_device_count == 8_000
      assert preview.unmatched_device_count == 0
      assert matched_ids(preview) == ["rule-axis-alpha", "rule-cidr", "rule-vendor"]
      assert Enum.all?(preview.matched_rules, &(&1.matched_count == 8_000))
    end

    test "compares type by its stored string, as SRQL does, rather than by the OCSF type id" do
      preview =
        evaluate([camera_row(1)], [
          rule_fixture(%{id: "rule-iot", target_query: "in:devices type:IOT"}),
          rule_fixture(%{id: "rule-type-id", target_query: "in:devices type_id:7"})
        ])

      assert matched_ids(preview) == ["rule-type-id"]
    end

    test "equality and tag keys are case-sensitive while LIKE is not" do
      devices = [camera_row(1), camera_row(2, %{tags: ["Vendor=axis"]})]

      preview =
        evaluate(devices, [
          rule_fixture(%{id: "rule-eq", target_query: "in:devices vendor_name:axis"}),
          rule_fixture(%{id: "rule-like", target_query: "in:devices vendor_name:%axis%"}),
          rule_fixture(%{id: "rule-tag-key", target_query: "in:devices tags.Vendor:axis"})
        ])

      assert Enum.map(preview.matched_rules, &{&1.id, &1.matched_count}) == [
               {"rule-like", 2},
               {"rule-tag-key", 1}
             ]
    end

    test "normalizes MAC addresses on both sides before comparing" do
      preview =
        evaluate([camera_row(1, %{mac: "02:00:00:00:00:aa"})], [
          rule_fixture(%{id: "rule-mac", target_query: "in:devices mac:0200000000AA"})
        ])

      assert matched_ids(preview) == ["rule-mac"]
    end

    test "a rule on a field the SRQL device filter rejects matches nothing" do
      preview = evaluate([camera_row(1)], [rule_fixture(%{id: "rule-zone", target_query: "in:devices zone:site-alpha"})])

      assert preview.matched_rules == []
    end

    test "a rule whose target query does not parse matches nothing" do
      preview = evaluate([camera_row(1)], [rule_fixture(%{id: "rule-bad", target_query: "in:devices ((("})])

      assert preview.matched_rules == []
      assert preview.unmatched_device_count == 1
    end

    test "nested metadata values are evaluated without raising" do
      device = camera_row(1, %{metadata: %{"location" => %{"floor" => 2}, "tier" => 1}})

      preview =
        evaluate([device], [
          rule_fixture(%{id: "rule-eq", target_query: "in:devices metadata.location:north"}),
          rule_fixture(%{id: "rule-neq", target_query: "in:devices !metadata.location:north"})
        ])

      assert matched_ids(preview) == ["rule-neq"]
    end

    test "enforces partition scope matching and supports wildcard/negation filters" do
      devices = [
        camera_row(1, %{partition: "site-alpha", hostname: "cam-lobby-01"}),
        camera_row(2, %{partition: "site-beta", hostname: "cam-dock-02"})
      ]

      rules = [
        rule_fixture(%{
          id: "rule-part-alpha",
          name: "Partition Alpha Only",
          scope_type: :partition,
          scope_value: "site-alpha",
          target_query: "in:devices hostname:cam-%"
        }),
        rule_fixture(%{
          id: "rule-negated",
          name: "Non-Dock Cameras",
          scope_type: :agent,
          scope_value: "agent-1",
          target_query: "in:devices vendor_name:(Axis,Hanwha) !hostname:cam-dock-02"
        })
      ]

      preview = evaluate(devices, rules)

      assert preview.matched_device_count == 1
      assert preview.unmatched_device_count == 1

      assert Enum.map(preview.matched_rules, &{&1.id, &1.matched_count}) == [
               {"rule-negated", 1},
               {"rule-part-alpha", 1}
             ]
    end

    test "reports zero matching rules and builds pre-filled SRQL target query link for unmatched batch" do
      beta_cameras = [
        camera_row(1, %{zone: "site-beta", tags: ["vendor=axis", "site=site-beta", "role=camera"]}),
        camera_row(2, %{zone: "site-beta", tags: ["vendor=axis", "site=site-beta", "role=camera"]})
      ]

      preview = evaluate(beta_cameras, [rule_fixture()])

      assert preview.authorized == true
      assert preview.matched_rules == []
      assert preview.matched_device_count == 0
      assert preview.unmatched_device_count == 2
      assert preview.suggested_target_query == "in:devices tags.vendor:axis tags.site:site-beta tags.role:camera"
      assert preview.suggested_provider == "axis"

      uri = URI.parse(preview.new_rule_path)
      assert uri.path == "/settings/networks/credentials/new"
      decoded = URI.decode_query(uri.query)
      assert decoded["provider"] == "axis"
      assert decoded["target_query"] == "in:devices tags.vendor:axis tags.site:site-beta tags.role:camera"
    end

    test "the suggestion describes only the devices no rule matched" do
      devices = [
        camera_row(1),
        camera_row(2, %{tags: ["vendor=axis", "site=site-beta"]}),
        camera_row(3, %{tags: ["vendor=axis", "site=site-beta"]})
      ]

      preview = evaluate(devices, [rule_fixture()])

      assert preview.unmatched_device_count == 2
      assert preview.suggested_target_query == "in:devices tags.vendor:axis tags.site:site-beta"
    end

    test "suggests only clauses the SRQL device filter accepts" do
      devices = [
        camera_row(1, %{tags: ["Site=site-alpha"], vendor_name: "Axis", partition: "lab"}),
        camera_row(2, %{tags: ["Site=site-alpha"], vendor_name: "Axis", partition: "lab"})
      ]

      assert CredentialRuleMatchPreview.suggest_target_query(devices) == "in:devices vendor_name:Axis partition:lab"
    end
  end

  describe "serialize_rules/1 and authorization fail-closed" do
    test "serialize_rules exposes only non-secret rule summary fields" do
      preview = evaluate([camera_row(1)], [rule_fixture()])
      [serialized] = CredentialRuleMatchPreview.serialize_rules(preview.matched_rules)

      assert serialized |> Map.keys() |> Enum.sort() == [
               "id",
               "matched_count",
               "name",
               "priority",
               "provider",
               "purpose",
               "scope_type",
               "scope_value",
               "target_query"
             ]

      refute Map.has_key?(serialized, "secret_id")
      refute Map.has_key?(serialized, "ca_bundle_pem")
    end

    test "preview_batch fails closed when scope is nil" do
      assert {:ok, preview} = CredentialRuleMatchPreview.preview_batch(nil, [camera_row(1)])
      assert preview.authorized == false
      assert preview.matched_rules == []
      assert preview.matched_device_count == 0
    end
  end
end
