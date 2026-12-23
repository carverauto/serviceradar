defmodule ServiceRadar.Plugins.AssignmentOwner do
  @moduledoc """
  Who owns an enabled plugin assignment, for the one-enabled-assignment rule.

  An agent may hold several enabled assignments for the same plugin when they
  belong to different credential rules: for example an inventory producer
  schedule and an interface config check schedule of the same package.

  Ownership is derived from `policy_id`:

    * `nil` - a manual assignment.
    * `network-credential-rule:<rule id>[:<suffix>]` - owned by that credential
      rule. The suffix (purpose, provisioning kind) is ignored, so a rule whose
      policy id drifted still conflicts with its own older row and the
      reconciler adopts that row instead of leaving an orphan.
    * any other policy id - owned by that policy id.

  Only rule-owned assignments of different rules are allowed to coexist; see
  `conflict?/2`.

  The database backs this with the unique index
  `plugin_assignments_one_enabled_per_edge_plugin_owner_index` (migration
  `20261025200000_key_enabled_plugin_assignments_per_owner`). Its owner column
  is the `{:rule, id}` id of `owner/1`, or an empty string for every other
  owner, so it refuses two enabled rows of one rule, and two enabled manual or
  non-rule policy rows. A unique index cannot express the remaining pairing, a
  manual or non-rule policy row next to a rule-owned row, so only
  `NoDuplicateEnabledAssignment` refuses that one. Its check is repeated under
  a per-(partition, agent, plugin) transaction lock by
  `ServiceRadar.Plugins.Changes.SerializeEnabledAssignment`, so two concurrent
  writes cannot both pass it.
  """

  @rule_prefix "network-credential-rule:"
  @consolidated_prefix "network-credential-plugin:"

  @doc """
  The policy id of the assignment that consolidates every credential rule of
  one plugin and purpose on an agent. Its rules are the keys of
  `template.rule_bindings`; see `binding_rule_ids/2`.
  """
  @spec consolidated_policy_id(String.t(), String.t()) :: String.t()
  def consolidated_policy_id(plugin_id, purpose),
    do: @consolidated_prefix <> "#{plugin_id}:#{purpose}"

  @spec consolidated_policy_prefix() :: String.t()
  def consolidated_policy_prefix, do: @consolidated_prefix

  @spec consolidated?(String.t() | nil) :: boolean()
  def consolidated?(policy_id) when is_binary(policy_id),
    do: String.starts_with?(String.trim(policy_id), @consolidated_prefix)

  def consolidated?(_policy_id), do: false

  @doc """
  The credential rule ids a consolidated assignment carries bindings for, or
  `[]` for any other assignment.
  """
  @spec binding_rule_ids(String.t() | nil, map() | nil) :: [String.t()]
  def binding_rule_ids(policy_id, params) do
    with true <- consolidated?(policy_id),
         %{} = bindings <- rule_bindings(params) do
      bindings |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    else
      _ -> []
    end
  end

  defp rule_bindings(%{} = params) do
    case Map.get(params, "template") || Map.get(params, :template) do
      %{} = template -> Map.get(template, "rule_bindings") || Map.get(template, :rule_bindings)
      _ -> nil
    end
  end

  defp rule_bindings(_params), do: nil

  @type owner :: :manual | {:rule, String.t()} | {:policy, String.t()}

  @spec owner(String.t() | nil) :: owner()
  def owner(nil), do: :manual

  def owner(policy_id) when is_binary(policy_id) do
    case String.trim(policy_id) do
      "" ->
        :manual

      @rule_prefix <> rest ->
        case rest |> String.split(":", parts: 2) |> hd() do
          "" -> {:policy, policy_id}
          rule_id -> {:rule, rule_id}
        end

      trimmed ->
        {:policy, trimmed}
    end
  end

  @doc """
  Whether two enabled assignments for the same plugin and agent collide.

  Only two credential-rule-owned assignments for different rules may coexist.
  Every other pairing (manual rows, arbitrary policy ids) keeps the original
  rule: any two enabled assignments collide.
  """
  @spec conflict?(String.t() | nil, String.t() | nil) :: boolean()
  def conflict?(policy_a, policy_b) do
    case {owner(policy_a), owner(policy_b)} do
      {{:rule, rule_a}, {:rule, rule_b}} -> rule_a == rule_b
      _ -> true
    end
  end

  @doc """
  Whether `existing_policy_id` collides with `policy_id` under `conflict?/2`.

  This is false only for two different credential rules. Adoption is narrower:
  `PolicyAssignmentReconciler` adopts a credential-rule row only for that same
  rule.
  """
  @spec same_owner?(String.t() | nil, String.t() | nil) :: boolean()
  def same_owner?(policy_id, existing_policy_id), do: conflict?(policy_id, existing_policy_id)
end
