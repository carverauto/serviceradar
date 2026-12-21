defmodule ServiceRadarWebNG.Devices.CredentialRuleMatchPreviewTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias ServiceRadarWebNG.Devices.CredentialRuleMatchPreview

  @moduletag :db_free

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
          target_query: ~s(in:devices vendor:"Axis" type:IOT)
        }),
        rule_fixture(%{
          id: "rule-disabled",
          name: "Disabled Rule",
          enabled: false,
          target_query: "in:devices tags.vendor:axis"
        }),
        rule_fixture(%{
          id: "rule-agent-scheduled",
          name: "Scheduled Agent Integration",
          target_query: "in:agents"
        })
      ]

      preview = CredentialRuleMatchPreview.evaluate_rules(cameras, rules)

      assert preview.authorized == true
      assert preview.total_devices == 8_000
      assert preview.matched_device_count == 8_000
      assert preview.unmatched_device_count == 0
      assert Enum.map(preview.matched_rules, & &1.id) == ["rule-axis-alpha", "rule-cidr", "rule-vendor"]
      assert Enum.all?(preview.matched_rules, &(&1.matched_count == 8_000))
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
          target_query: "in:devices vendor_name:(axis,hanwha) !hostname:cam-dock-02"
        })
      ]

      preview = CredentialRuleMatchPreview.evaluate_rules(devices, rules)

      assert preview.matched_device_count == 1
      assert preview.unmatched_device_count == 1

      assert Enum.map(preview.matched_rules, &{&1.id, &1.matched_count}) == [
               {"rule-negated", 1},
               {"rule-part-alpha", 1}
             ]
    end

    test "reports zero matching rules and builds pre-filled SRQL target query link for unmatched batch" do
      beta_cameras = [
        camera_row(1, %{
          zone: "site-beta",
          tags: ["vendor=axis", "site=site-beta", "role=camera"]
        }),
        camera_row(2, %{
          zone: "site-beta",
          tags: ["vendor=axis", "site=site-beta", "role=camera"]
        })
      ]

      alpha_only_rule = rule_fixture()

      preview = CredentialRuleMatchPreview.evaluate_rules(beta_cameras, [alpha_only_rule])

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

    test "uses injected SRQLAst parse_fn when supplied" do
      parse_fn = fn "in:devices tags.site:site-alpha" ->
        {:ok,
         Jason.encode!(%{
           "entity" => "devices",
           "filters" => [%{"field" => "tags.site", "op" => "eq", "value" => "site-alpha"}]
         })}
      end

      rule = rule_fixture(%{target_query: "in:devices tags.site:site-alpha"})

      preview =
        CredentialRuleMatchPreview.evaluate_rules([camera_row(1)], [rule], parse_fn: parse_fn)

      assert [%{id: "rule-axis-alpha", matched_count: 1}] = preview.matched_rules
    end
  end

  describe "serialize_rules/1 and authorization fail-closed" do
    test "serialize_rules exposes only non-secret rule summary fields" do
      preview = CredentialRuleMatchPreview.evaluate_rules([camera_row(1)], [rule_fixture()])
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
