defmodule ServiceRadar.Plugins.IntegrationDescriptorTargetCardinalityTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Plugins.IntegrationDescriptor
  alias ServiceRadar.TestSupport.CredentialIntegrationFixtures

  test "a consumer defaults to per_target cardinality" do
    assert {:ok, consumer} = validated_consumer(&Map.delete(&1, "target_cardinality"))
    assert consumer["target_cardinality"] == "per_target"
  end

  test "a consumer may declare single cardinality" do
    assert {:ok, consumer} = validated_consumer(& &1)
    assert consumer["target_cardinality"] == "single"
  end

  test "an unrecognized cardinality is rejected rather than silently ignored" do
    assert {:error, errors} =
             validated_consumer(&Map.put(&1, "target_cardinality", "per_chunk"))

    assert Enum.any?(errors, &String.contains?(&1, "target_cardinality"))
  end

  test "a single-cardinality profile may not offer a scope wider than one agent" do
    # A gateway or partition scope admits every agent underneath it, and the
    # materializer reconciles each one separately, so the consumer's
    # whole-instance run would be delivered once per agent. The rule form
    # renders and validates its scope control from this list, so this is where
    # a widened form is caught.
    assert {:error, errors} = validated_profile(&Map.put(&1, "scope_types", ~w(agent gateway)))

    assert Enum.any?(errors, &String.contains?(&1, "scope_types"))
  end

  test "a per_target profile keeps the wider scopes" do
    assert {:ok, profile} =
             validated_profile(fn profile ->
               profile
               |> Map.put("scope_types", ~w(agent gateway))
               |> update_in(
                 ["provisioning", "consumers"],
                 &Enum.map(&1, fn consumer -> Map.delete(consumer, "target_cardinality") end)
               )
             end)

    assert profile["scope_types"] == ~w(agent gateway)
  end

  test "consolidate_rules defaults to false, is allowed on per_target, and is rejected on single" do
    assert {:ok, default_consumer} =
             validated_consumer(&Map.delete(&1, "target_cardinality"))

    assert default_consumer["consolidate_rules"] == false

    assert {:ok, opted_in} =
             validated_consumer(fn consumer ->
               consumer
               |> Map.delete("target_cardinality")
               |> Map.put("consolidate_rules", true)
             end)

    assert opted_in["consolidate_rules"] == true

    assert {:error, errors} =
             validated_consumer(&Map.put(&1, "consolidate_rules", true))

    assert Enum.any?(errors, &String.contains?(&1, "consolidate_rules"))

    assert {:error, type_errors} =
             validated_consumer(fn consumer ->
               consumer
               |> Map.delete("target_cardinality")
               |> Map.put("consolidate_rules", "yes")
             end)

    assert Enum.any?(type_errors, &String.contains?(&1, "consolidate_rules"))
  end

  test "a companion package lists consolidated purposes without a credential profile" do
    assert {:ok, descriptor} =
             IntegrationDescriptor.validate(
               %{"consolidated_rule_purposes" => ["camera_stream"]},
               []
             )

    assert descriptor["consolidated_rule_purposes"] == ["camera_stream"]
    assert descriptor["credential_profiles"] == []

    assert {:ok, without} = IntegrationDescriptor.validate(%{}, [])
    refute Map.has_key?(without, "consolidated_rule_purposes")

    for invalid <- [[], ["Camera Stream"], ["camera_stream", "camera_stream"], "camera_stream"] do
      assert {:error, errors} =
               IntegrationDescriptor.validate(%{"consolidated_rule_purposes" => invalid}, [])

      assert Enum.any?(errors, &String.contains?(&1, "consolidated_rule_purposes"))
    end
  end

  test "consolidated_rule_purposes names one purpose and only on a package without credential profiles" do
    assert {:error, errors} =
             IntegrationDescriptor.validate(
               %{"consolidated_rule_purposes" => ["camera_inventory", "camera_stream"]},
               []
             )

    assert Enum.any?(errors, &String.contains?(&1, "consolidated_rule_purposes"))

    assert {:error, profile_errors} =
             "axis"
             |> CredentialIntegrationFixtures.raw_integrations!()
             |> Map.put("consolidated_rule_purposes", ["camera_stream"])
             |> IntegrationDescriptor.validate([])

    assert Enum.any?(profile_errors, &String.contains?(&1, "consolidated_rule_purposes"))
  end

  test "a plugin consolidates rules for exactly one purpose and only when all its consumers opt in" do
    assert {:ok, _descriptor} =
             "axis"
             |> CredentialIntegrationFixtures.raw_integrations!()
             |> IntegrationDescriptor.validate([])

    two_purposes =
      axis_consumers(fn consumers ->
        Enum.map(consumers, &Map.put(&1, "plugin_id", "axis-camera"))
      end)

    assert {:error, errors} = IntegrationDescriptor.validate(two_purposes, [])
    assert Enum.any?(errors, &String.contains?(&1, "plugin axis-camera"))

    mixed =
      axis_consumers(fn [inventory, stream] ->
        [
          inventory,
          stream |> Map.put("plugin_id", "axis-camera") |> Map.delete("consolidate_rules")
        ]
      end)

    assert {:error, mixed_errors} = IntegrationDescriptor.validate(mixed, [])
    assert Enum.any?(mixed_errors, &String.contains?(&1, "plugin axis-camera"))
  end

  defp axis_consumers(transform) do
    "axis"
    |> CredentialIntegrationFixtures.raw_integrations!()
    |> update_in(["credential_profiles", Access.at(0), "provisioning", "consumers"], transform)
  end

  defp validated_consumer(transform) do
    result =
      validated_profile(fn profile ->
        update_in(profile, ["provisioning", "consumers"], &Enum.map(&1, transform))
      end)

    case result do
      {:ok, profile} ->
        [consumer] = profile["provisioning"]["consumers"]
        {:ok, consumer}

      {:error, errors} ->
        {:error, errors}
    end
  end

  defp validated_profile(transform) do
    descriptor =
      "netbox"
      |> CredentialIntegrationFixtures.raw_integrations!()
      |> update_in(["credential_profiles", Access.at(0)], transform)

    case IntegrationDescriptor.validate(descriptor, []) do
      {:ok, %{"credential_profiles" => [profile]}} -> {:ok, profile}
      {:error, errors} -> {:error, errors}
    end
  end
end
