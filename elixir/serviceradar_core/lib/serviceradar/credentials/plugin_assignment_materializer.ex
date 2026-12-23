defmodule ServiceRadar.Credentials.PluginAssignmentMaterializer do
  @moduledoc """
  Materializes network credential rules into policy-derived plugin assignments.

  Credential rules own the API-key and scope decisions. This module translates
  matching rules into the existing SRQL plugin targeting path so edge agents get
  normal `serviceradar.plugin_inputs.v1` assignments without plugin-specific
  host lists.

  Provider names, auth methods, purposes, plugin routes, broker grants, and
  parameter templates come exclusively from approved plugin package manifests.
  Core interprets the validated bounded descriptor and contains no provider
  registry or provider-specific materialization modules.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.CredentialIntegration
  alias ServiceRadar.Credentials.CredentialRedactor
  alias ServiceRadar.Credentials.GrantCachePolicy
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.Credentials.RuleAccessors
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Plugins.AssignmentOwner
  alias ServiceRadar.Plugins.IdentityUtils
  alias ServiceRadar.Plugins.IntegrationCatalog
  alias ServiceRadar.Plugins.LatestApprovedPluginPackage
  alias ServiceRadar.Plugins.OwnedAssignmentRetraction
  alias ServiceRadar.Plugins.PluginInputs
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.PluginTargetPolicyOps
  alias ServiceRadar.Plugins.PolicyAssignmentPlanner
  alias ServiceRadar.Plugins.PolicyAssignmentReconciler
  alias ServiceRadar.Plugins.SRQLInputResolver
  alias ServiceRadar.Plugins.ValueUtils
  alias ServiceRadar.Repo

  defmodule PreResolvedInputResolver do
    @moduledoc false
    def resolve(_input_defs, opts), do: {:ok, Keyword.get(opts, :pre_resolved_inputs, [])}
  end

  @reconcile_telemetry_event [:serviceradar, :credential_rules, :reconcile]
  @consolidated_targets_query "in:devices"
  @policy_recovery_executor SystemActor.system(:plugin_policy_assignment_recovery_executor)

  @doc "Telemetry event emitted once per provider/purpose/agent reconcile."
  @spec reconcile_telemetry_event() :: [atom()]
  def reconcile_telemetry_event, do: @reconcile_telemetry_event

  @doc "Reconciles every package-declared target-policy integration for one agent."
  @spec reconcile_all_for_agent(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def reconcile_all_for_agent(agent_id, opts \\ []) when is_binary(agent_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:credential_materializer))

    with {:ok, profiles} <- target_policy_profiles(actor, opts) do
      Enum.reduce_while(profiles, {:ok, empty_summary()}, fn profile, {:ok, acc} ->
        # The inner reduce_while returns {:ok, acc} | {:error, reason}, which are not
        # valid reduce_while accumulators. Returning it directly made the *outer*
        # reduce_while hand {:ok, acc} to the Enumerable protocol, which only accepts
        # :cont / :halt / :suspend -- a FunctionClauseError in Enumerable.List.reduce/3.
        # An empty catalog hid this for as long as it existed: with no profiles the
        # callback never ran, so the crash only appeared once a package was approved.
        profile
        |> CredentialIntegration.purposes()
        |> Enum.reduce_while({:ok, acc}, fn purpose, {:ok, nested_acc} ->
          case reconcile_provider_for_agent(profile, agent_id, purpose, opts) do
            {:ok, summary} -> {:cont, {:ok, add_summaries(nested_acc, summary)}}
            {:error, reason} -> {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, merged} -> {:cont, {:ok, merged}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  @doc """
  Reconciles enabled credential rules for a provider profile + purpose in scope for an agent.
  """
  @spec reconcile_provider_for_agent(
          map() | String.t(),
          String.t(),
          String.t() | atom(),
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  def reconcile_provider_for_agent(profile_or_provider, agent_id, purpose, opts \\ [])
      when (is_map(profile_or_provider) or is_binary(profile_or_provider)) and is_binary(agent_id) and
             (is_binary(purpose) or is_atom(purpose)) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:credential_materializer))
    purpose = to_string(purpose)

    with {:ok, profile} <- resolve_profile(profile_or_provider, actor, opts) do
      result = do_reconcile_provider_for_agent(profile, agent_id, purpose, actor, opts)
      emit_reconcile_telemetry(profile, purpose, agent_id, result)
      result
    end
  end

  @doc """
  Reconciles one *currently selected* credential rule for one agent.

  This is the narrow recovery entry point for a policy-owned legacy plugin
  assignment. It deliberately reloads the rule, its provider profile, every
  rule currently in scope, and the selection winner before it materializes an
  assignment. A historical policy id is therefore never enough
  to revive a rule that has since been disabled, moved out of scope, or
  superseded by a higher-priority rule.

  The entry point accepts only the named policy-recovery executor because it
  writes a credential-bearing assignment; user-facing code must first
  create a durable, re-authorized recovery request and let its restricted
  worker call this function. A generic `%{role: :system}` actor is not enough.
  """
  @spec reconcile_current_rule_for_agent(String.t(), String.t(), String.t() | atom(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def reconcile_current_rule_for_agent(rule_id, agent_id, purpose, opts \\ [])

  def reconcile_current_rule_for_agent(rule_id, agent_id, purpose, opts)
      when is_binary(rule_id) and is_binary(agent_id) and (is_binary(purpose) or is_atom(purpose)) do
    case Keyword.fetch(opts, :actor) do
      {:ok, actor} ->
        if policy_recovery_executor?(actor) do
          do_reconcile_current_rule_for_agent(rule_id, agent_id, purpose, actor, opts)
        else
          {:error, :restricted_rule_recovery_requires_recovery_executor}
        end

      :error ->
        {:error, :explicit_recovery_actor_required}
    end
  end

  def reconcile_current_rule_for_agent(_rule_id, _agent_id, _purpose, _opts),
    do: {:error, :invalid_rule_recovery_scope}

  defp policy_recovery_executor?(actor) when is_map(actor) do
    actor_value(actor, :id) == @policy_recovery_executor.id and
      actor_value(actor, :role) == @policy_recovery_executor.role
  end

  defp policy_recovery_executor?(_actor), do: false

  defp actor_value(actor, key), do: Map.get(actor, key) || Map.get(actor, Atom.to_string(key))

  defp do_reconcile_current_rule_for_agent(rule_id, agent_id, purpose, actor, opts) do
    purpose = to_string(purpose)

    with {:ok, rule} <- current_rule(rule_id, actor),
         {:ok, provider} <- required_string(rule, [:provider, "provider"], "provider"),
         {:ok, profile} <- profile_for_provider(provider, actor, opts),
         true <-
           CredentialIntegration.rule_has_purpose?(profile, rule, purpose) ||
             {:error, :rule_purpose_mismatch},
         {:ok, rules} <- rules_for_agent_scope(profile, agent_id, purpose, actor, opts),
         {:ok, selected_rules} <- selected_rules_for_agent(profile, rules, agent_id, purpose) do
      case Enum.find(selected_rules, &(value_string(&1, [:id, "id"]) == rule_id)) do
        nil ->
          {:ok, skip_summary(:owner_not_authoritative)}

        selected_rule ->
          rules_to_reconcile =
            rules_for_single_rule_recovery(profile, selected_rules, selected_rule, purpose)

          reconcile_selected_rules(
            rules_to_reconcile,
            rules,
            agent_id,
            profile,
            purpose,
            actor,
            Keyword.put(opts, :recovery_rule_id, rule_id)
          )
      end
    else
      false -> {:ok, skip_summary(:owner_not_authoritative)}
      {:error, _reason} = error -> error
    end
  end

  defp current_rule(rule_id, actor) do
    case NetworkCredentialRule.get_by_id(rule_id, actor: actor) do
      {:ok, nil} -> {:error, :rule_not_found}
      {:ok, rule} -> {:ok, rule}
      {:error, reason} -> {:error, reason}
    end
  end

  defp do_reconcile_provider_for_agent(profile, agent_id, purpose, actor, opts) do
    with {:ok, rules} <- rules_for_agent_scope(profile, agent_id, purpose, actor, opts) do
      case rules do
        [] ->
          {:ok, skip_summary(:no_matching_rules)}

        _ ->
          reconcile_selected_rules(rules, rules, agent_id, profile, purpose, actor, opts)
      end
    end
  end

  defp emit_reconcile_telemetry(profile, purpose, agent_id, {:ok, summary}) do
    :telemetry.execute(
      @reconcile_telemetry_event,
      summary_measurements(summary),
      %{
        provider: CredentialIntegration.provider(profile),
        purpose: purpose,
        agent_id: agent_id,
        status: :ok,
        skips: Map.get(summary, :skips, %{}),
        error: nil
      }
    )
  end

  defp emit_reconcile_telemetry(profile, purpose, agent_id, {:error, reason}) do
    :telemetry.execute(
      @reconcile_telemetry_event,
      summary_measurements(empty_summary()),
      %{
        provider: CredentialIntegration.provider(profile),
        purpose: purpose,
        agent_id: agent_id,
        status: :error,
        skips: %{},
        error: reason
      }
    )
  end

  defp summary_measurements(summary) do
    %{
      rules_matched: Map.get(summary, :rules, 0),
      targets_resolved: Map.get(summary, :resolved_inputs, 0),
      desired_assignments: Map.get(summary, :desired_assignments, 0),
      assignments_written: Map.get(summary, :upserted, 0),
      assignments_unchanged: Map.get(summary, :unchanged, 0),
      assignments_disabled: Map.get(summary, :disabled, 0)
    }
  end

  @doc """
  Enabled credential rules for a provider profile + purpose whose scope covers
  the agent.

  Used by assignment-time credential coverage checks: it answers "would the
  materializer feed this agent for this provider/purpose right now?" without
  materializing anything or issuing grants. Rules can be injected via
  `opts[:rules]` for database-free checks.
  """
  @spec covering_rules_for_agent(map() | String.t(), String.t(), String.t() | atom(), keyword()) ::
          {:ok, [map()]} | {:error, term()}
  def covering_rules_for_agent(profile_or_provider, agent_id, purpose, opts \\ [])
      when (is_map(profile_or_provider) or is_binary(profile_or_provider)) and is_binary(agent_id) and
             (is_binary(purpose) or is_atom(purpose)) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:credential_coverage))
    purpose = to_string(purpose)

    with {:ok, profile} <- resolve_profile(profile_or_provider, actor, opts),
         {:ok, rules} <- rules_for_agent_scope(profile, agent_id, purpose, actor, opts) do
      {:ok,
       Enum.filter(
         rules,
         &(rule_enabled?(&1) and scope_allows_agent?(&1, agent_id) and
             rule_runs_on_agent?(profile, &1, purpose, agent_id))
       )}
    end
  end

  @doc """
  Dry-runs a credential rule: renders what the rule would materialize NOW.

  Returns the rule's in-scope SRQL targets as their true total, a sample of at
  most `opts[:target_limit]` (default 50) and whether the sample is shorter
  than the total, plus, per eligible purpose, the stored params template with
  secret material redacted. Secret refs are preserved (they are references, not
  material). The credential-broker grant is a placeholder that is never
  persisted, never dispatched to an agent, and has its id masked in the output;
  no secret is ever resolved.

  Options: `:actor`, `:resolver` (default `SRQLInputResolver`),
  `:target_limit`, `:agent_id` (defaults to the rule's agent scope value),
  `:plugin_package` (skip the approved-package lookup), `:username_resolver`.
  """
  @spec dry_run_rule(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def dry_run_rule(rule, opts \\ []) when is_map(rule) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:credential_rule_dry_run))
    resolver = Keyword.get(opts, :resolver, SRQLInputResolver)
    target_limit = Keyword.get(opts, :target_limit, 50)

    # The dry run only renders the policy template: it never calls the
    # reconciler, so nothing it builds reaches an agent.
    opts = Keyword.put(opts, :actor, actor)

    with {:ok, provider} <- required_string(rule, [:provider, "provider"], "provider"),
         {:ok, profile} <- profile_for_provider(provider, actor, opts),
         {:ok, input_defs} <- input_defs_for_rule(rule, nil),
         {:ok, resolved_inputs} <- resolver.resolve(input_defs, opts),
         {:ok, purposes} <- dry_run_purposes(profile, rule, actor, opts) do
      {:ok,
       %{
         rule_id: value_string(rule, [:id, "id"]),
         provider: provider,
         target_query: value_string(rule, [:target_query, "target_query"]),
         targets: bounded_targets(resolved_inputs, target_limit, rule),
         purposes: purposes
       }}
    end
  end

  defp dry_run_purposes(profile, rule, actor, opts) do
    agent_id = dry_run_agent_id(rule, opts)

    profile
    |> CredentialIntegration.purposes()
    |> Enum.filter(&CredentialIntegration.rule_has_purpose?(profile, rule, &1))
    |> Enum.reduce_while({:ok, []}, fn purpose, {:ok, acc} ->
      case dry_run_purpose(profile, rule, purpose, agent_id, actor, opts) do
        {:ok, entry} -> {:cont, {:ok, acc ++ [entry]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp dry_run_agent_id(rule, opts) do
    explicit = Keyword.get(opts, :agent_id)

    if is_binary(explicit) and explicit != "" do
      explicit
    else
      rule_scope_agent(rule) || "dry-run-agent"
    end
  end

  defp rule_scope_agent(rule) do
    case {raw_rule_value(rule, [:scope_type, "scope_type"]),
          value_string(rule, [:scope_value, "scope_value"])} do
      {scope, value} when scope in [:agent, "agent"] and is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp dry_run_purpose(profile, rule, purpose, agent_id, actor, opts) do
    with {:ok, consumer} <- CredentialIntegration.consumer_for_rule(profile, rule, purpose) do
      {package, package_found?} =
        case approved_plugin_package(CredentialIntegration.plugin_id(consumer), actor, opts) do
          {:ok, package} -> {package, true}
          {:error, _reason} -> {%{id: "missing-approved-package"}, false}
        end

      with {:ok, policy} <-
             policy_for_rule(consumer, rule, package, purpose, agent_id, actor, opts) do
        {:ok,
         %{
           purpose: purpose,
           plugin_id: CredentialIntegration.plugin_id(consumer),
           policy_id: policy.policy_id,
           package_found?: package_found?,
           enabled: policy.enabled,
           interval_seconds: policy.interval_seconds,
           timeout_seconds: policy.timeout_seconds,
           params_template: redacted_template(policy.params_template)
         }}
      end
    end
  end

  defp redacted_template(template) do
    template
    |> CredentialRedactor.redact()
    |> mask_dry_run_grant()
  end

  defp mask_dry_run_grant(%{"credential_broker" => %{} = grant} = template) do
    Map.put(
      template,
      "credential_broker",
      Map.put(grant, "grant_id", "(issued at use)")
    )
  end

  defp mask_dry_run_grant(template), do: template

  defp bounded_targets(resolved_inputs, limit, rule) do
    rows =
      resolved_inputs
      |> Enum.flat_map(fn input ->
        ValueUtils.list_value(input, [:rows, "rows"]) || []
      end)
      |> Enum.filter(&target_in_rule_scope?(&1, rule))

    total = length(rows)

    %{total: total, sample: Enum.take(rows, limit), truncated?: total > limit}
  end

  defp target_in_rule_scope?(row, rule) when is_map(row) do
    case {raw_rule_value(rule, [:scope_type, "scope_type"]),
          value_string(rule, [:scope_value, "scope_value"])} do
      {scope, value} when scope in [:agent, "agent"] ->
        case value_string(row, [:agent_id, "agent_id", :agent_uid, "agent_uid"]) do
          nil -> true
          "" -> true
          row_scope -> row_scope == value
        end

      {scope, value} when scope in [:gateway, "gateway"] ->
        value_string(row, [:gateway_id, "gateway_id"]) == value

      {scope, value} when scope in [:partition, "partition"] ->
        value_string(row, [:partition_id, "partition_id", :partition, "partition", :site, "site"]) ==
          value

      _ ->
        false
    end
  end

  defp target_in_rule_scope?(_row, _rule), do: false

  defp rules_for_single_rule_recovery(profile, selected_rules, selected_rule, purpose) do
    case CredentialIntegration.consumer_for_rule(profile, selected_rule, purpose) do
      {:ok, consumer} ->
        if CredentialIntegration.consolidate_rules?(consumer) do
          plugin_id = CredentialIntegration.plugin_id(consumer)

          Enum.filter(selected_rules, fn candidate ->
            match?(
              {:ok, %{"plugin_id" => ^plugin_id, "consolidate_rules" => true}},
              CredentialIntegration.consumer_for_rule(profile, candidate, purpose)
            )
          end)
        else
          [selected_rule]
        end

      _ ->
        [selected_rule]
    end
  end

  defp reconcile_selected_rules(rules, scope_rules, agent_id, profile, purpose, actor, opts) do
    reconciler = Keyword.get(opts, :reconciler, PolicyAssignmentReconciler)

    with {:ok, selected_rules} <- selected_rules_for_agent(profile, rules, agent_id, purpose),
         {:ok, rule_entries} <- resolve_rule_consumers(profile, selected_rules, purpose) do
      rule_entries
      |> group_rule_entries_for_reconcile()
      |> Enum.reduce_while({:ok, empty_summary()}, fn
        {:consolidated, plugin_id, entries}, {:ok, acc} ->
          reconcile_consolidated_group(
            plugin_id,
            entries,
            superseded_legacy_rules(profile, scope_rules, plugin_id, purpose),
            agent_id,
            profile,
            purpose,
            actor,
            reconciler,
            acc,
            opts
          )

        {:per_rule, plugin_id, entries}, {:ok, acc} ->
          reconcile_rules_individually(
            plugin_id,
            entries,
            agent_id,
            profile,
            purpose,
            actor,
            reconciler,
            acc,
            opts
          )
      end)
    end
  end

  defp resolve_rule_consumers(profile, selected_rules, purpose) do
    Enum.reduce_while(selected_rules, {:ok, []}, fn rule, {:ok, acc} ->
      case CredentialIntegration.consumer_for_rule(profile, rule, purpose) do
        {:ok, consumer} -> {:cont, {:ok, acc ++ [{consumer, rule}]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp group_rule_entries_for_reconcile(rule_entries) do
    rule_entries
    |> Enum.map(fn {consumer, _rule} = entry ->
      mode = if consolidatable_consumer?(consumer), do: :consolidated, else: :per_rule
      {{mode, CredentialIntegration.plugin_id(consumer)}, entry}
    end)
    |> Enum.reduce({[], %{}}, fn {key, entry}, {order, groups} ->
      order = if Map.has_key?(groups, key), do: order, else: [key | order]
      {order, Map.update(groups, key, [entry], &(&1 ++ [entry]))}
    end)
    |> then(fn {order, groups} ->
      order
      |> Enum.reverse()
      |> Enum.map(fn {mode, plugin_id} = key -> {mode, plugin_id, Map.fetch!(groups, key)} end)
    end)
  end

  defp consolidatable_consumer?(consumer) do
    CredentialIntegration.consolidate_rules?(consumer) and
      not CredentialIntegration.single_target_cardinality?(consumer)
  end

  defp superseded_legacy_rules(profile, scope_rules, plugin_id, purpose) do
    Enum.filter(scope_rules, fn rule ->
      case CredentialIntegration.consumer_for_rule(profile, rule, purpose) do
        {:ok, consumer} ->
          consolidatable_consumer?(consumer) and
            CredentialIntegration.plugin_id(consumer) == plugin_id

        {:error, _reason} ->
          false
      end
    end)
  end

  defp reconcile_consolidated_group(
         plugin_id,
         entries,
         legacy_rules,
         agent_id,
         profile,
         purpose,
         actor,
         reconciler,
         acc,
         opts
       ) do
    case approved_plugin_package(
           plugin_id,
           fn -> resolve_agent_capabilities(agent_id, actor, opts) end,
           actor,
           opts
         ) do
      {:ok, resolved_package} ->
        if Enum.all?(entries, fn {consumer, _rule} ->
             package_supports_rule_consolidation?(resolved_package, profile, consumer, purpose)
           end) do
          reconcile_consolidated_rules(
            profile,
            entries,
            legacy_rules,
            plugin_id,
            agent_id,
            resolved_package,
            purpose,
            actor,
            reconciler,
            acc,
            opts
          )
        else
          # Mixed-fleet fallback: the agent's compatible approved package does
          # not declare rule consolidation, so keep legacy per-rule assignments
          # for this agent.
          reconcile_rules_individually(
            plugin_id,
            entries,
            agent_id,
            profile,
            purpose,
            actor,
            reconciler,
            acc,
            opts
          )
        end

      {:error, {:no_compatible_plugin_package, _plugin_id}} ->
        {:cont, {:ok, merge_summary(acc, skip_summary(:incompatible_agent_capabilities))}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  defp reconcile_rules_individually(
         plugin_id,
         entries,
         agent_id,
         profile,
         purpose,
         actor,
         reconciler,
         acc,
         opts
       ) do
    entries = restrict_to_recovery_rule(entries, opts)

    reconcile_each = fn start ->
      Enum.reduce_while(entries, {:ok, start}, fn {consumer, rule}, {:ok, inner_acc} ->
        reconcile_selected_rule(
          consumer,
          rule,
          agent_id,
          profile,
          purpose,
          actor,
          reconciler,
          inner_acc,
          opts
        )
      end)
    end

    plugin_id
    |> consolidated_rows_to_reverse(purpose, agent_id, reconciler, actor, opts)
    |> case do
      {:ok, store, [_ | _] = rows} when entries != [] ->
        reverse_consolidation(rows, entries, purpose, store, reconcile_each, acc, actor, opts)

      {:ok, _store, _rows} ->
        reconcile_each.(acc)

      {:error, reason} ->
        {:error, reason}
    end
    |> case do
      {:ok, updated} -> {:cont, {:ok, updated}}
      {:error, reason} -> {:halt, {:error, reason}}
    end
  end

  defp consolidated_rows_to_reverse(plugin_id, purpose, agent_id, reconciler, actor, opts) do
    case legacy_assignment_store(reconciler, opts) do
      nil ->
        {:ok, nil, []}

      store ->
        policy_id = policy_id_for_consolidated_plugin(plugin_id, purpose)
        partition_id = Keyword.get(opts, :expected_partition_id)

        case enabled_policy_rows_for_agent(policy_id, agent_id, partition_id, store, actor) do
          {:ok, rows} -> {:ok, store, rows}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp reverse_consolidation(rows, entries, purpose, store, reconcile_each, acc, actor, opts) do
    with {:ok, resolved?} <- any_rule_resolves_targets?(entries, purpose, actor, opts) do
      if resolved? do
        owner_rule_ids =
          Enum.map(entries, fn {_consumer, rule} -> value_string(rule, [:id, "id"]) end) ++
            Enum.flat_map(rows, fn row ->
              AssignmentOwner.binding_rule_ids(
                ValueUtils.raw_value(row, [:policy_id, "policy_id"]),
                ValueUtils.raw_value(row, [:params, "params"])
              )
            end)

        store
        |> in_assignment_transaction(owner_rule_ids, fn ->
          with {:ok, retracted} <- disable_rows(rows, store, actor),
               {:ok, summary} <- reconcile_each.(empty_summary()) do
            {:ok, summary, retracted}
          end
        end)
        |> case do
          {:ok, summary, retracted} ->
            {:ok, add_summaries(acc, %{summary | disabled: summary.disabled + retracted})}

          {:error, reason} ->
            {:error, reason}
        end
      else
        {:ok, add_summaries(acc, skip_summary(:targets_unresolved))}
      end
    end
  end

  defp any_rule_resolves_targets?(entries, purpose, actor, opts) do
    resolver = Keyword.get(opts, :resolver, SRQLInputResolver)

    Enum.reduce_while(entries, {:ok, false}, fn {_consumer, rule}, {:ok, false} ->
      with {:ok, input_defs} <- input_defs_for_rule(rule, purpose),
           {:ok, resolved_inputs} <-
             resolver.resolve(input_defs, Keyword.put(opts, :actor, actor)) do
        if resolved_row_count(resolved_inputs) > 0,
          do: {:halt, {:ok, true}},
          else: {:cont, {:ok, false}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp restrict_to_recovery_rule(entries, opts) do
    case Keyword.get(opts, :recovery_rule_id) do
      rule_id when is_binary(rule_id) ->
        Enum.filter(entries, fn {_consumer, rule} ->
          value_string(rule, [:id, "id"]) == rule_id
        end)

      _ ->
        entries
    end
  end

  defp reconcile_consolidated_rules(
         profile,
         entries,
         legacy_rules,
         plugin_id,
         agent_id,
         package,
         purpose,
         actor,
         reconciler,
         acc,
         opts
       ) do
    with {:ok, valid_entries, validation_skips} <- validate_consolidated_rules(profile, entries),
         {:ok, resolved_by_rule, resolved_any?} <-
           resolve_consolidated_rule_rows(profile, valid_entries, agent_id, purpose, actor, opts),
         {merged_rows, winning_rule_ids, conflict_count} =
           merge_consolidated_rows(resolved_by_rule),
         {:ok, policy} <-
           build_consolidated_policy(
             valid_entries,
             winning_rule_ids,
             package,
             plugin_id,
             purpose,
             agent_id,
             actor,
             opts
           ) do
      input_def = %{name: "targets", entity: "devices", query: @consolidated_targets_query}

      reconcile_opts =
        opts
        |> Keyword.put(:actor, actor)
        |> Keyword.put(:resolver, PreResolvedInputResolver)
        |> Keyword.put(:pre_resolved_inputs, [Map.put(input_def, :rows, merged_rows)])
        |> Keyword.put_new(
          :paginated_agent?,
          &PluginTargetPolicyOps.agent_supports_paginated_targets(&1, actor)
        )
        |> Keyword.put(:single_assignment, true)
        |> Keyword.put(:paginated_targets, package_supports_paginated_targets?(package))
        |> Keyword.put(:hold_unresolved_targets, not resolved_any?)
        |> Keyword.drop([:target_agent_uid, :eligible_agents, :restrict_agent_uid])
        |> Keyword.put(:target_agent_uid, agent_id)
        |> Keyword.put(:agent_scope, [agent_id])

      case apply_consolidated_reconcile(
             policy,
             [input_def],
             reconcile_opts,
             legacy_rules,
             purpose,
             agent_id,
             resolved_any?,
             reconciler,
             actor,
             opts
           ) do
        {:ok, result, retracted} ->
          skips =
            maybe_add_skip(validation_skips, :conflicting_target_credential_rules, conflict_count)

          merged_result =
            result
            |> Map.update(:disabled, retracted, &(&1 + retracted))
            |> Map.put(:skips, skips)
            |> Map.put(:rules, length(valid_entries))

          {:cont, {:ok, merge_consolidated_summary(acc, merged_result)}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    else
      {:skip_all, skips} ->
        {:cont, {:ok, merge_summary(acc, %{empty_summary() | skips: skips})}}

      {:error, reason} ->
        {:halt, {:error, reason}}
    end
  end

  # When no rule's target query resolved a row the targets are unknown: the
  # reconciler holds the current assignment and legacy per-rule rows stay. Any
  # resolved row makes the merged set authoritative, so the consolidated
  # assignment replaces the legacy rows in one transaction; a failure rolls the
  # legacy retraction back with it.
  defp apply_consolidated_reconcile(
         policy,
         input_defs,
         reconcile_opts,
         legacy_rules,
         purpose,
         agent_id,
         resolved_any?,
         reconciler,
         actor,
         opts
       ) do
    case {resolved_any?, legacy_assignment_store(reconciler, opts)} do
      {true, store} when not is_nil(store) ->
        owner_rule_ids = Enum.map(legacy_rules, &value_string(&1, [:id, "id"]))

        in_assignment_transaction(store, owner_rule_ids, fn ->
          with {:ok, retracted} <-
                 retract_legacy_rule_assignments(
                   legacy_rules,
                   purpose,
                   agent_id,
                   store,
                   actor,
                   opts
                 ),
               {:ok, result} <- reconciler.reconcile(policy, input_defs, reconcile_opts) do
            {:ok, result, retracted}
          end
        end)

      _ ->
        with {:ok, result} <- reconciler.reconcile(policy, input_defs, reconcile_opts) do
          {:ok, result, 0}
        end
    end
  end

  defp legacy_assignment_store(reconciler, opts) do
    cond do
      Keyword.has_key?(opts, :store) -> Keyword.fetch!(opts, :store)
      reconciler == PolicyAssignmentReconciler -> PolicyAssignmentReconciler.AshStore
      true -> nil
    end
  end

  defp in_assignment_transaction(PolicyAssignmentReconciler.AshStore, owner_rule_ids, fun) do
    fn ->
      with :ok <- OwnedAssignmentRetraction.lock_credential_rules(owner_rule_ids),
           {:ok, result, retracted} <- fun.() do
        {result, retracted}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
    |> Repo.transaction()
    |> case do
      {:ok, {result, retracted}} -> {:ok, result, retracted}
      {:error, reason} -> {:error, reason}
    end
  end

  defp in_assignment_transaction(_store, _owner_rule_ids, fun), do: fun.()

  defp validate_consolidated_rules(profile, entries) do
    entries
    |> Enum.reduce_while({:ok, [], %{}}, fn {consumer, rule} = entry, {:ok, valid, skips} ->
      case CredentialIntegration.validate_rule(profile, consumer, rule) do
        :ok ->
          {:cont, {:ok, valid ++ [entry], skips}}

        {:error, reason} ->
          if CredentialIntegration.failure_mode(consumer) == "skip" and policy_rejection?(reason) do
            {:cont, {:ok, valid, Map.update(skips, reason, 1, &(&1 + 1))}}
          else
            {:halt, {:error, reason}}
          end
      end
    end)
    |> case do
      {:ok, [], skips} -> {:skip_all, skips}
      other -> other
    end
  end

  defp resolve_consolidated_rule_rows(profile, entries, agent_id, purpose, actor, opts) do
    resolver = Keyword.get(opts, :resolver, SRQLInputResolver)

    Enum.reduce_while(entries, {:ok, [], false}, fn {consumer, rule}, {:ok, acc, resolved_any?} ->
      with {:ok, rule_id} <- required_string(rule, [:id, "id"], "id"),
           {:ok, input_defs} <- input_defs_for_rule(rule, purpose),
           {:ok, sharding_opts} <-
             agent_sharding_opts(profile, consumer, rule, agent_id, purpose, false, actor, opts),
           {:ok, resolved_inputs} <-
             resolver.resolve(input_defs, Keyword.put(opts, :actor, actor)) do
        owned_rows =
          PolicyAssignmentPlanner.rows_for_agent(
            resolved_inputs,
            agent_id,
            sharding_opts
          )

        {:cont,
         {:ok, acc ++ [{rule_id, rule_priority(rule), owned_rows}],
          resolved_any? or resolved_row_count(resolved_inputs) > 0}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp resolved_row_count(resolved_inputs) do
    Enum.reduce(resolved_inputs, 0, fn input, count ->
      count + length(ValueUtils.list_value(input, [:rows, "rows"]) || [])
    end)
  end

  # Each target goes to the rule with the lowest priority value among the rules
  # that matched it. Two different rules tied at that priority fail closed: the
  # target is excluded and counted as a conflict.
  defp merge_consolidated_rows(resolved_by_rule) do
    {winners, conflict_count} =
      resolved_by_rule
      |> Enum.flat_map(fn {rule_id, priority, rows} ->
        Enum.flat_map(rows, fn
          row when is_map(row) -> [{IdentityUtils.item_identity(row), priority, rule_id, row}]
          _row -> []
        end)
      end)
      |> Enum.group_by(fn {key, _priority, _rule_id, _row} -> key end)
      |> Enum.reduce({[], 0}, fn {key, candidates}, {acc, conflicts} ->
        best =
          candidates
          |> Enum.map(fn {_key, priority, _rule_id, _row} -> priority end)
          |> Enum.min()

        top = Enum.filter(candidates, fn {_key, priority, _rule_id, _row} -> priority == best end)

        case top |> Enum.map(fn {_key, _priority, rule_id, _row} -> rule_id end) |> Enum.uniq() do
          [rule_id] ->
            {_key, _priority, _rule_id, row} = hd(top)
            {[{key, rule_id, row} | acc], conflicts}

          _tied ->
            {acc, conflicts + 1}
        end
      end)

    merged_rows =
      winners
      |> Enum.sort_by(fn {key, _rule_id, _row} -> key end)
      |> Enum.map(fn {_key, rule_id, row} -> Map.put(row, "credential_rule_id", rule_id) end)

    winning_rule_ids = MapSet.new(winners, fn {_key, rule_id, _row} -> rule_id end)

    {merged_rows, winning_rule_ids, conflict_count}
  end

  defp build_consolidated_policy(
         entries,
         winning_rule_ids,
         package,
         plugin_id,
         purpose,
         agent_id,
         actor,
         opts
       ) do
    rules = Enum.map(entries, fn {_consumer, rule} -> rule end)

    with {:ok, package_id} <- required_string(package, [:id, "id"], "plugin package id"),
         {:ok, rule_bindings} <-
           build_rule_bindings(entries, winning_rule_ids, agent_id, actor, opts) do
      {:ok,
       %{
         policy_id: policy_id_for_consolidated_plugin(plugin_id, purpose),
         policy_version: rules |> Enum.map(&rule_version/1) |> Enum.max(fn -> 1 end),
         plugin_package_id: package_id,
         params_template: %{"rule_bindings" => rule_bindings},
         enabled: true,
         interval_seconds:
           rules
           |> Enum.map(&metadata_int(&1, "interval_seconds", 300))
           |> Enum.min(fn -> 300 end),
         timeout_seconds:
           rules |> Enum.map(&metadata_int(&1, "timeout_seconds", 30)) |> Enum.max(fn -> 30 end)
       }}
    end
  end

  defp build_rule_bindings(entries, winning_rule_ids, agent_id, actor, opts) do
    entries
    |> Enum.filter(fn {_consumer, rule} ->
      MapSet.member?(winning_rule_ids, value_string(rule, [:id, "id"]))
    end)
    |> Enum.reduce_while({:ok, %{}}, fn {consumer, rule}, {:ok, acc} ->
      with {:ok, rule_id} <- required_string(rule, [:id, "id"], "id"),
           {:ok, secret_id} <- required_string(rule, [:secret_id, "secret_id"], "secret_id"),
           {:ok, binding} <-
             build_params_template(consumer, rule, secret_id, agent_id, actor, opts) do
        {:cont, {:ok, Map.put(acc, rule_id, binding)}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp maybe_add_skip(skips, _key, 0), do: skips
  defp maybe_add_skip(skips, key, count), do: Map.update(skips, key, count, &(&1 + count))

  defp merge_consolidated_summary(acc, result) do
    %{
      rules: acc.rules + Map.get(result, :rules, 0),
      resolved_inputs: acc.resolved_inputs + Map.get(result, :resolved_inputs, 0),
      desired_assignments: acc.desired_assignments + Map.get(result, :desired_assignments, 0),
      upserted: acc.upserted + Map.get(result, :upserted, 0),
      unchanged: acc.unchanged + Map.get(result, :unchanged, 0),
      disabled: acc.disabled + Map.get(result, :disabled, 0),
      skips:
        acc.skips |> merge_skips(Map.get(result, :skips, %{})) |> merge_skips(hold_skip(result))
    }
  end

  defp retract_legacy_rule_assignments(rules, purpose, agent_id, store, actor, opts) do
    partition_id = Keyword.get(opts, :expected_partition_id)

    Enum.reduce_while(rules, {:ok, 0}, fn rule, {:ok, count} ->
      legacy_policy_id = policy_id_for_rule(value_string(rule, [:id, "id"]), purpose)

      case disable_legacy_policy_for_agent(legacy_policy_id, agent_id, partition_id, store, actor) do
        {:ok, disabled} -> {:cont, {:ok, count + disabled}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp disable_legacy_policy_for_agent(legacy_policy_id, agent_id, partition_id, store, actor) do
    with {:ok, rows} <-
           enabled_policy_rows_for_agent(legacy_policy_id, agent_id, partition_id, store, actor) do
      disable_rows(rows, store, actor)
    end
  end

  defp enabled_policy_rows_for_agent(policy_id, agent_id, partition_id, store, actor) do
    with {:ok, existing} <-
           store.list_policy_assignments(policy_id, actor, partition_id: partition_id) do
      {:ok,
       Enum.filter(existing, fn row ->
         value_string(row, [:agent_uid, "agent_uid"]) == agent_id and
           (is_nil(partition_id) or
              value_string(row, [:partition_id, "partition_id"]) == partition_id) and
           ValueUtils.raw_value(row, [:enabled, "enabled"]) == true
       end)}
    end
  end

  defp disable_rows(rows, store, actor) do
    Enum.reduce_while(rows, {:ok, 0}, fn row, {:ok, disabled} ->
      case store.disable_assignment(row, actor) do
        {:ok, _row} -> {:cont, {:ok, disabled + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  # Consolidation is opted into by the package the agent actually selected:
  # either its own credential profile for this provider declares the consumer
  # with `consolidate_rules: true` (matched by plugin, purpose and auth
  # methods), or a companion package that carries no credential profile lists
  # the purpose under `integrations.consolidated_rule_purposes`.
  defp package_supports_rule_consolidation?(package, profile, consumer, purpose)
       when is_map(package) do
    case manifest_field(package, "manifest", :manifest) do
      %{} = manifest ->
        integrations = manifest_field(manifest, "integrations", :integrations) || %{}

        case List.wrap(manifest_field(integrations, "credential_profiles", :credential_profiles)) do
          [] ->
            purpose in List.wrap(
              manifest_field(
                integrations,
                "consolidated_rule_purposes",
                :consolidated_rule_purposes
              )
            )

          _profiles ->
            manifest_consumer_consolidates?(integrations, profile, consumer, purpose)
        end

      _ ->
        false
    end
  end

  defp package_supports_rule_consolidation?(_package, _profile, _consumer, _purpose), do: false

  defp manifest_consumer_consolidates?(integrations, profile, consumer, purpose) do
    provider = CredentialIntegration.provider(profile)
    plugin_id = CredentialIntegration.plugin_id(consumer)
    auth_methods = sorted_strings(consumer["auth_methods"])

    integrations
    |> manifest_field("credential_profiles", :credential_profiles)
    |> List.wrap()
    |> Enum.filter(&(is_map(&1) and manifest_field(&1, "provider", :provider) == provider))
    |> Enum.flat_map(fn manifest_profile ->
      manifest_profile
      |> manifest_field("provisioning", :provisioning)
      |> case do
        %{} = provisioning -> List.wrap(manifest_field(provisioning, "consumers", :consumers))
        _ -> []
      end
    end)
    |> Enum.any?(fn entry ->
      is_map(entry) and manifest_field(entry, "plugin_id", :plugin_id) == plugin_id and
        manifest_field(entry, "purpose", :purpose) == purpose and
        sorted_strings(manifest_field(entry, "auth_methods", :auth_methods)) == auth_methods and
        manifest_field(entry, "consolidate_rules", :consolidate_rules) == true
    end)
  end

  defp manifest_field(map, string_key, atom_key) when is_map(map) do
    case Map.fetch(map, string_key) do
      {:ok, value} -> value
      :error -> Map.get(map, atom_key)
    end
  end

  defp manifest_field(_map, _string_key, _atom_key), do: nil

  defp sorted_strings(values) when is_list(values),
    do: values |> Enum.map(&to_string/1) |> Enum.sort()

  defp sorted_strings(_values), do: []

  @doc false
  @spec policy_id_for_consolidated_plugin(String.t(), String.t()) :: String.t()
  def policy_id_for_consolidated_plugin(plugin_id, purpose),
    do: AssignmentOwner.consolidated_policy_id(plugin_id, purpose)

  defp reconcile_selected_rule(
         consumer,
         rule,
         agent_id,
         profile,
         purpose,
         actor,
         reconciler,
         acc,
         opts
       ) do
    if single_instance_owner?(consumer, rule, agent_id) do
      case approved_plugin_package(
             CredentialIntegration.plugin_id(consumer),
             fn -> resolve_agent_capabilities(agent_id, actor, opts) end,
             actor,
             opts
           ) do
        {:ok, resolved_package} ->
          case reconcile_rule(
                 profile,
                 consumer,
                 rule,
                 agent_id,
                 resolved_package,
                 purpose,
                 actor,
                 reconciler,
                 opts
               ) do
            {:ok, result} -> {:cont, {:ok, merge_summary(acc, result)}}
            {:error, reason} -> maybe_skip_policy_rejection(consumer, reason, acc)
          end

        {:error, {:no_compatible_plugin_package, _plugin_id}} ->
          {:cont, {:ok, merge_summary(acc, skip_summary(:incompatible_agent_capabilities))}}

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    else
      {:cont, {:ok, merge_summary(acc, skip_summary(:single_target_rule_not_agent_scoped))}}
    end
  end

  # A `single` consumer does the rule's whole job in one run, so exactly one
  # agent may run it. This function is reconciled per agent, and a gateway- or
  # partition-scoped rule is in scope for every agent underneath it, so without
  # this the rule would be delivered once per agent -- for NetBox, one complete
  # /api/dcim/devices/ walk and one complete DeviceDiscovery snapshot each, all
  # under the same source_instance. Core does not elect a runner instead:
  # whether an agent can reach the instance is not something core knows, so the
  # rule has to name it. Approved manifests can no longer offer a wider scope
  # (`IntegrationDescriptor.validate_single_cardinality_scope_types/4`); this
  # covers rows written before that, or by something other than the rule form.
  defp single_instance_owner?(consumer, rule, agent_id) do
    not CredentialIntegration.single_target_cardinality?(consumer) or
      rule_scope_agent(rule) == agent_id
  end

  defp rule_runs_on_agent?(profile, rule, purpose, agent_id) do
    case CredentialIntegration.consumer_for_rule(profile, rule, purpose) do
      {:ok, consumer} -> single_instance_owner?(consumer, rule, agent_id)
      {:error, _reason} -> true
    end
  end

  defp reconcile_rule(
         profile,
         consumer,
         rule,
         agent_id,
         package,
         purpose,
         actor,
         reconciler,
         opts
       ) do
    # A `target_cardinality: single` consumer syncs the rule's own endpoint,
    # not the resolved targets, so chunking it would run one complete sync
    # per chunk against the same base URL. The manifest declares that; the
    # rule's chunk_size metadata must not be able to override it.
    single_assignment? = CredentialIntegration.single_target_cardinality?(consumer)

    with :ok <- CredentialIntegration.validate_rule(profile, consumer, rule),
         {:ok, policy} <-
           policy_for_rule(consumer, rule, package, purpose, agent_id, actor, opts),
         {:ok, input_defs} <- input_defs_for_rule(rule, purpose),
         {:ok, sharding_opts} <-
           agent_sharding_opts(
             profile,
             consumer,
             rule,
             agent_id,
             purpose,
             single_assignment?,
             actor,
             opts
           ) do
      paginated_targets? = package_supports_paginated_targets?(package)

      reconcile_opts =
        opts
        |> Keyword.put(:actor, actor)
        |> Keyword.put(:chunk_size, metadata_int(rule, "chunk_size", 100))
        |> Keyword.put(
          :paginated_chunk_size,
          metadata_int(rule, "chunk_size", PluginInputs.paginated_default_chunk_size())
        )
        |> Keyword.put_new(
          :paginated_agent?,
          &PluginTargetPolicyOps.agent_supports_paginated_targets(&1, actor)
        )
        |> Keyword.put(:single_assignment, single_assignment?)
        |> Keyword.put(:paginated_targets, paginated_targets?)
        |> Keyword.drop([:target_agent_uid, :eligible_agents, :restrict_agent_uid])
        |> Keyword.merge(sharding_opts)
        # A policy id is shared by every agent covered by a credential rule.
        # This invocation is for one agent only, so stale-row retraction must
        # not disable assignments owned by another agent in the same rule.
        |> Keyword.put(:agent_scope, [agent_id])

      reconciler.reconcile(policy, input_defs, reconcile_opts)
    end
  end

  defp agent_sharding_opts(
         profile,
         consumer,
         rule,
         agent_id,
         purpose,
         single_assignment?,
         actor,
         opts
       ) do
    if single_assignment? or not is_nil(rule_scope_agent(rule)) do
      {:ok, [target_agent_uid: agent_id]}
    else
      plugin_id = CredentialIntegration.plugin_id(consumer)

      case rule_sharding_pool(profile, plugin_id, rule, agent_id, purpose, actor, opts) do
        {:ok, [_only]} ->
          {:ok, [target_agent_uid: agent_id]}

        {:ok, pool} ->
          {:ok, [eligible_agents: pool, restrict_agent_uid: agent_id]}

        {:error, _reason} = error ->
          error
      end
    end
  end

  # The sharding pool of a gateway- or partition-scoped rule: the agent being
  # reconciled, which already selected this rule, plus every other connected
  # agent for which this rule is the per-query winner and that can run an
  # approved package of the rule's plugin. Scheduled reconciliation
  # and single-agent recovery derive the same pool, and a lookup failure is
  # returned rather than collapsing the pool to the current agent.
  defp rule_sharding_pool(profile, plugin_id, rule, agent_id, purpose, actor, opts) do
    with {:ok, candidates} <- candidate_agents(actor, opts) do
      current = Enum.find(candidates, agent_id, &(candidate_agent_uid(&1) == agent_id))

      candidates
      |> Enum.reject(&(candidate_agent_uid(&1) in [nil, "", agent_id]))
      |> Enum.uniq_by(&candidate_agent_uid/1)
      |> Enum.reduce_while({:ok, [current]}, fn candidate, {:ok, acc} ->
        with {:ok, true} <-
               candidate_selects_rule?(profile, rule, purpose, candidate, actor, opts),
             {:ok, true} <- candidate_runs_plugin?(plugin_id, candidate, actor, opts) do
          {:cont, {:ok, acc ++ [candidate]}}
        else
          {:ok, false} -> {:cont, {:ok, acc}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    end
  end

  defp candidate_agents(actor, opts) do
    case Keyword.fetch(opts, :connected_agents) do
      {:ok, agents} when is_list(agents) -> {:ok, agents}
      _ -> load_connected_agents(actor)
    end
  end

  defp load_connected_agents(actor) do
    Agent
    |> Ash.Query.for_read(:connected, %{}, actor: actor)
    |> Ash.read(actor: actor)
  end

  # A candidate shares a rule's targets only while it has a live, bindable
  # control session: the reconciler binds every assignment to that session's
  # partition, so an agent without one could never receive its shard.
  defp candidate_selects_rule?(profile, rule, purpose, candidate, actor, opts) do
    uid = candidate_agent_uid(candidate)

    with {:ok, partition_id} <- candidate_partition_id(uid, opts) do
      scope = %{uid: uid, gateway_id: candidate_gateway_id(candidate), partition_id: partition_id}

      if is_binary(partition_id) and rule_covers_scope?(rule, scope) do
        with {:ok, selected_rule_ids} <-
               candidate_selected_rule_ids(profile, purpose, scope, actor, opts) do
          {:ok, value_string(rule, [:id, "id"]) in selected_rule_ids}
        end
      else
        {:ok, false}
      end
    end
  end

  defp candidate_runs_plugin?(plugin_id, candidate, actor, opts) do
    cached(opts, {:runs_plugin, plugin_id, candidate_agent_uid(candidate)}, fn ->
      case approved_plugin_package(
             plugin_id,
             fn -> candidate_capabilities(candidate, actor, opts) end,
             actor,
             opts
           ) do
        {:ok, _package} -> {:ok, true}
        {:error, {:no_compatible_plugin_package, _plugin_id}} -> {:ok, false}
        {:error, _reason} = error -> error
      end
    end)
  end

  # A scheduled pass supplies `:candidate_selection_cache` so each candidate's
  # live session partition, and its winning rules per provider and purpose,
  # are resolved once for the whole pass; recovery resolves them independently.
  defp candidate_selected_rule_ids(profile, purpose, scope, actor, opts) do
    cached(opts, {CredentialIntegration.provider(profile), purpose, scope}, fn ->
      resolve_candidate_selected_rule_ids(profile, purpose, scope, actor, opts)
    end)
  end

  defp cached(opts, key, resolve) do
    cache = Keyword.get(opts, :candidate_selection_cache)

    case cache && :ets.lookup(cache, key) do
      [{^key, value}] ->
        {:ok, value}

      _miss ->
        with {:ok, value} <- resolve.() do
          if cache, do: :ets.insert(cache, {key, value})
          {:ok, value}
        end
    end
  end

  defp resolve_candidate_selected_rule_ids(profile, purpose, scope, actor, opts) do
    with {:ok, candidate_rules} <- rules_for_agent_scope(profile, scope.uid, purpose, actor, opts) do
      candidate_rules
      |> Enum.filter(&rule_covers_scope?(&1, scope))
      |> then(&selected_rules_for_agent(profile, &1, scope.uid, purpose))
      |> case do
        {:ok, selected} ->
          {:ok, Enum.map(selected, &value_string(&1, [:id, "id"]))}

        {:error, {:equal_priority_credential_rule_conflict, _query, _priority}} ->
          {:ok, []}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp rule_covers_scope?(rule, scope) do
    case {raw_rule_value(rule, [:scope_type, "scope_type"]),
          value_string(rule, [:scope_value, "scope_value"])} do
      {_scope_type, value} when not is_binary(value) or value == "" ->
        false

      {scope_type, value} when scope_type in [:agent, "agent"] ->
        value == scope.uid

      {scope_type, value} when scope_type in [:gateway, "gateway"] ->
        value == scope.gateway_id

      {scope_type, value} when scope_type in [:partition, "partition"] ->
        value == scope.partition_id

      _ ->
        false
    end
  end

  defp candidate_agent_uid(uid) when is_binary(uid), do: String.trim(uid)

  defp candidate_agent_uid(agent) when is_map(agent) do
    value_string(agent, [:uid, "uid", :agent_uid, "agent_uid", :agent_id, "agent_id"])
  end

  defp candidate_agent_uid(_), do: nil

  defp candidate_gateway_id(agent) when is_map(agent) do
    value_string(agent, [:gateway_id, "gateway_id"])
  end

  defp candidate_gateway_id(_), do: nil

  defp candidate_partition_id(uid, opts) do
    cached(opts, {:session_partition, uid}, fn ->
      case Keyword.get(opts, :partition_resolver) do
        resolver when is_function(resolver, 1) -> normalize_resolved_partition(resolver.(uid))
        _ -> control_session_partition(uid)
      end
    end)
  end

  # Only live control-session evidence selects a partition, as in
  # `agent_partition/2`. An agent that is offline or ambiguous is not in any
  # partition; an unreadable registry is an error, not an empty partition.
  defp control_session_partition(uid) do
    case AgentCommandBus.resolve_control_session_evidence(uid) do
      {:ok, %{agent_id: ^uid, partition_id: partition_id}}
      when is_binary(partition_id) and partition_id != "" ->
        {:ok, partition_id}

      {:error, :registry_unavailable} = error ->
        error

      _offline_or_ambiguous ->
        {:ok, nil}
    end
  end

  defp normalize_resolved_partition({:ok, partition}) when is_binary(partition),
    do: {:ok, partition}

  defp normalize_resolved_partition({:ok, nil}), do: {:ok, nil}
  defp normalize_resolved_partition({:error, _reason} = error), do: error
  defp normalize_resolved_partition(_), do: {:ok, nil}

  defp package_supports_paginated_targets?(package) when is_map(package) do
    PluginInputs.paginated_targets_capability() in PluginPackage.effective_capabilities(package)
  end

  defp package_supports_paginated_targets?(_package), do: false

  defp maybe_skip_policy_rejection(consumer, reason, acc) do
    if CredentialIntegration.failure_mode(consumer) == "skip" and policy_rejection?(reason) do
      {:cont, {:ok, merge_summary(acc, skip_summary(reason))}}
    else
      {:halt, {:error, reason}}
    end
  end

  defp policy_rejection?(reason) do
    reason in [
      :credential_auth_method_not_allowed,
      :credential_tls_policy_not_allowed,
      :credential_ssh_host_key_policy_not_allowed
    ]
  end

  defp policy_for_rule(consumer, rule, package, purpose, agent_id, actor, opts) do
    with {:ok, rule_id} <- required_string(rule, [:id, "id"], "id"),
         {:ok, secret_id} <- required_string(rule, [:secret_id, "secret_id"], "secret_id"),
         {:ok, package_id} <- required_string(package, [:id, "id"], "plugin package id"),
         {:ok, params_template} <-
           build_params_template(consumer, rule, secret_id, agent_id, actor, opts) do
      {:ok,
       %{
         policy_id: policy_id_for_rule(rule_id, purpose),
         policy_version: rule_version(rule),
         plugin_package_id: package_id,
         params_template: params_template,
         enabled: rule_enabled?(rule),
         interval_seconds: metadata_int(rule, "interval_seconds", 300),
         timeout_seconds: metadata_int(rule, "timeout_seconds", 30)
       }}
    end
  end

  defp input_defs_for_rule(rule, _purpose) do
    with {:ok, query} <- required_string(rule, [:target_query, "target_query"], "target_query") do
      {:ok, [%{name: "targets", entity: "devices", query: query}]}
    end
  end

  # The template carries the grant's scope, never an issued grant. The reconcile
  # rebuilds every template each cycle and keeps the stored assignment unless
  # something other than the grant changed, so a grant minted here was
  # discarded unseen. Config delivery issues one for agents that receive
  # embedded grants, and core issues one at resolve time for agents that
  # resolve by binding. Such an agent never sees the issued grant, so the
  # scope carries the cache policy the issue action will set.
  defp build_params_template(consumer, rule, secret_id, agent_id, actor, opts) do
    with {:ok, username} <- maybe_resolve_username(consumer, secret_id, actor, opts),
         {:ok, {grant_attrs, extras}} <-
           CredentialIntegration.grant_spec(consumer, rule, secret_id, agent_id, username) do
      scope =
        grant_attrs
        |> GrantCachePolicy.put(loaded_secret(rule))
        |> CredentialBrokerGrant.scope_payload(extras)

      CredentialIntegration.params_template(consumer, rule, secret_id, scope, username)
    end
  end

  defp maybe_resolve_username(consumer, secret_id, actor, opts) do
    if CredentialIntegration.requires_public_username?(consumer) do
      resolver = Keyword.get(opts, :username_resolver, &default_username_resolver/2)
      resolver.(secret_id, actor)
    else
      {:ok, nil}
    end
  end

  # The secret rides on the rule as loaded by `rules_for_agent_scope/5`. A rule
  # without it gets the policy of an unknown secret: no cache, except for a
  # host-injected consumer.
  defp loaded_secret(rule) do
    case Map.get(rule, :secret) do
      %{cache_policy: _policy} = secret -> secret
      _not_loaded -> nil
    end
  end

  defp default_username_resolver(secret_id, actor) do
    case NetworkCredentialSecret.get_by_id(secret_id, actor: actor) do
      {:ok, nil} -> {:ok, nil}
      {:ok, secret} -> {:ok, value_string(secret, [:username, "username"])}
      {:error, reason} -> {:error, reason}
    end
  end

  defp rules_for_agent_scope(profile, agent_id, purpose, actor, opts) do
    case Keyword.fetch(opts, :rules) do
      {:ok, rules} ->
        # Mirror the loaded path, which is provider-scoped via
        # `list_enabled_for_scope/4`: target-policy reconciles iterate every target
        # profile, so injected rules must not leak across providers.
        {:ok,
         Enum.filter(
           rules,
           &(rule_matches_provider?(&1, profile) and
               CredentialIntegration.rule_has_purpose?(profile, &1, purpose))
         )}

      :error ->
        scopes = agent_scopes(agent_id, actor)

        scopes
        |> Enum.reduce_while({:ok, []}, fn {scope_type, scope_value}, {:ok, acc} ->
          case NetworkCredentialRule.list_enabled_for_scope(
                 CredentialIntegration.provider(profile),
                 scope_type,
                 scope_value,
                 actor: actor,
                 load: [secret: GrantCachePolicy.secret_query()]
               ) do
            {:ok, rules} ->
              {:cont,
               {:ok,
                acc ++
                  Enum.filter(
                    rules,
                    &CredentialIntegration.rule_has_purpose?(profile, &1, purpose)
                  )}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end
        end)
        |> case do
          {:ok, rules} -> {:ok, Enum.uniq_by(rules, &value_string(&1, [:id, "id"]))}
          error -> error
        end
    end
  end

  defp rule_matches_provider?(rule, profile) do
    RuleAccessors.value_string(rule, [:provider, "provider"]) ==
      CredentialIntegration.provider(profile)
  end

  defp selected_rules_for_agent(profile, rules, agent_id, purpose) do
    rules
    |> Enum.filter(
      &(CredentialIntegration.rule_has_purpose?(profile, &1, purpose) and rule_enabled?(&1) and
          scope_allows_agent?(&1, agent_id))
    )
    |> Enum.sort_by(&{rule_priority(&1), value_string(&1, [:inserted_at, "inserted_at"]) || ""})
    |> collapse_by_target_query()
  end

  defp collapse_by_target_query(rules) do
    rules
    |> Enum.group_by(&value_string(&1, [:target_query, "target_query"]))
    |> Enum.reduce_while({:ok, []}, fn
      {nil, grouped}, {:ok, acc} ->
        {:cont, {:ok, acc ++ grouped}}

      {query, grouped}, {:ok, acc} ->
        case selected_rule_for_query(query, grouped) do
          {:ok, rule} -> {:cont, {:ok, acc ++ [rule]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
    end)
  end

  defp selected_rule_for_query(query, [winner | _] = rules) do
    priority = rule_priority(winner)
    equal_priority = Enum.filter(rules, &(rule_priority(&1) == priority))

    if length(equal_priority) > 1 do
      {:error, {:equal_priority_credential_rule_conflict, query, priority}}
    else
      {:ok, winner}
    end
  end

  defp resolve_profile(%{} = profile, _actor, _opts), do: validate_target_policy_profile(profile)

  defp resolve_profile(provider, actor, opts) when is_binary(provider) do
    profile_for_provider(provider, actor, opts)
  end

  defp validate_target_policy_profile(profile) do
    if CredentialIntegration.target_policy?(profile) and
         is_binary(CredentialIntegration.provider(profile)) do
      {:ok, profile}
    else
      {:error, :invalid_target_policy_credential_profile}
    end
  end

  defp profile_for_provider(provider, actor, opts) do
    with {:ok, profiles} <- integration_profiles(actor, opts) do
      case Enum.find(profiles, &(CredentialIntegration.provider(&1) == provider)) do
        nil -> {:error, {:unknown_credential_provider, provider}}
        profile -> validate_target_policy_profile(profile)
      end
    end
  end

  defp target_policy_profiles(actor, opts) do
    with {:ok, profiles} <- integration_profiles(actor, opts) do
      {:ok, Enum.filter(profiles, &CredentialIntegration.target_policy?/1)}
    end
  end

  defp integration_profiles(actor, opts) do
    case Keyword.get(opts, :integration_catalog) do
      %{credential_profiles: profiles} when is_list(profiles) -> {:ok, profiles}
      %{"credential_profiles" => profiles} when is_list(profiles) -> {:ok, profiles}
      profiles when is_list(profiles) -> {:ok, profiles}
      nil -> load_integration_profiles(actor)
      _ -> {:error, :invalid_plugin_integration_catalog}
    end
  end

  defp load_integration_profiles(actor) do
    case IntegrationCatalog.load(actor: actor) do
      {:ok, %{credential_profiles: profiles}} -> {:ok, profiles}
      {:error, _reason} = error -> error
      _ -> {:error, :invalid_plugin_integration_catalog}
    end
  end

  defp approved_plugin_package(plugin_id, actor, opts) do
    case Keyword.fetch(opts, :plugin_package) do
      {:ok, package} -> {:ok, package}
      :error -> LatestApprovedPluginPackage.resolve(plugin_id, actor: actor)
    end
  end

  defp approved_plugin_package(plugin_id, load_capabilities, actor, opts) do
    case Keyword.fetch(opts, :plugin_package) do
      {:ok, package} ->
        {:ok, package}

      :error ->
        LatestApprovedPluginPackage.resolve(plugin_id,
          actor: actor,
          agent_capabilities: load_capabilities.()
        )
    end
  end

  defp resolve_agent_capabilities(agent_id, actor, opts) do
    connected =
      opts
      |> Keyword.get(:connected_agents, [])
      |> Enum.find(&(value_string(&1, [:uid, "uid", :agent_id, "agent_id"]) == agent_id))

    case listed_capabilities(connected) do
      {:ok, caps} ->
        caps

      :error ->
        case load_agent(agent_id, actor) do
          %Agent{capabilities: caps} when is_list(caps) -> caps
          _ -> []
        end
    end
  end

  defp candidate_capabilities(candidate, actor, opts) do
    case listed_capabilities(candidate) do
      {:ok, caps} -> caps
      :error -> resolve_agent_capabilities(candidate_agent_uid(candidate), actor, opts)
    end
  end

  defp listed_capabilities(%{capabilities: caps}) when is_list(caps), do: {:ok, caps}
  defp listed_capabilities(%{"capabilities" => caps}) when is_list(caps), do: {:ok, caps}
  defp listed_capabilities(_agent), do: :error

  defp agent_scopes(agent_id, actor) do
    agent = load_agent(agent_id, actor)

    [
      {:agent, agent_id},
      {:gateway, agent && value_string(agent, [:gateway_id, "gateway_id"])},
      {:partition, agent_partition(agent_id, agent)}
    ]
    |> Enum.reject(fn {_type, value} -> ValueUtils.blank_string?(value) end)
    |> Enum.uniq()
  end

  defp load_agent(agent_id, actor) do
    case Agent.get_by_uid(agent_id, actor: actor) do
      {:ok, %Agent{} = agent} -> agent
      _ -> nil
    end
  end

  defp agent_partition(agent_id, agent) do
    # A persisted Agent row can represent a later re-enrollment of the same UID
    # and is not proof for this operation. Only live registry metadata stamped
    # by the authenticated control session may select a partition-scoped rule.
    _ = agent
    registry_partition(agent_id)
  end

  defp registry_partition(agent_id) do
    case AgentCommandBus.resolve_control_session_evidence(agent_id) do
      {:ok, %{agent_id: ^agent_id, partition_id: partition_id}}
      when is_binary(partition_id) and partition_id != "" ->
        partition_id

      _missing_or_ambiguous ->
        nil
    end
  end

  # Preserve the original inventory policy id for upgrade compatibility.
  defp policy_id_for_rule(rule_id, "inventory_enrichment"),
    do: "network-credential-rule:#{rule_id}"

  defp policy_id_for_rule(rule_id, purpose), do: "network-credential-rule:#{rule_id}:#{purpose}"

  defp rule_enabled?(rule) do
    case raw_rule_value(rule, [:enabled, "enabled"]) do
      value when is_boolean(value) -> value
      _ -> true
    end
  end

  defp scope_allows_agent?(rule, agent_id) do
    case {raw_rule_value(rule, [:scope_type, "scope_type"]),
          value_string(rule, [:scope_value, "scope_value"])} do
      {scope, value} when scope in [:agent, "agent"] -> value in [nil, "", agent_id]
      _ -> true
    end
  end

  defp rule_priority(rule) do
    ValueUtils.int_value(rule, [:priority, "priority"], 100)
  end

  defp rule_version(rule) do
    timestamp =
      ValueUtils.raw_value(rule, [:updated_at, "updated_at"]) ||
        ValueUtils.raw_value(rule, [:inserted_at, "inserted_at"])

    case timestamp do
      %DateTime{} -> max(DateTime.to_unix(timestamp, :second), 1)
      _ -> 1
    end
  end

  defp metadata_int(rule, key, default) do
    RuleAccessors.metadata_int(rule, key, default)
  end

  defp value_string(map, keys), do: RuleAccessors.value_string(map, keys)

  defp raw_rule_value(map, keys) when is_map(map) do
    Enum.reduce_while(keys, nil, fn key, _acc ->
      if Map.has_key?(map, key) do
        {:halt, Map.get(map, key)}
      else
        {:cont, nil}
      end
    end)
  end

  defp required_string(map, keys, label) do
    case value_string(map, keys) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_required_field, label}}
    end
  end

  defp empty_summary do
    %{
      rules: 0,
      resolved_inputs: 0,
      desired_assignments: 0,
      upserted: 0,
      unchanged: 0,
      disabled: 0,
      skips: %{}
    }
  end

  defp skip_summary(reason) do
    %{empty_summary() | skips: %{reason => 1}}
  end

  defp merge_skips(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _reason, a, b -> a + b end)
  end

  defp merge_summary(acc, result) do
    %{
      rules: acc.rules + 1,
      resolved_inputs: acc.resolved_inputs + Map.get(result, :resolved_inputs, 0),
      desired_assignments: acc.desired_assignments + Map.get(result, :desired_assignments, 0),
      upserted: acc.upserted + Map.get(result, :upserted, 0),
      unchanged: acc.unchanged + Map.get(result, :unchanged, 0),
      disabled: acc.disabled + Map.get(result, :disabled, 0),
      skips:
        acc.skips |> merge_skips(Map.get(result, :skips, %{})) |> merge_skips(hold_skip(result))
    }
  end

  # The reconciler kept this rule's enabled assignments because its target
  # query resolved no rows. Surface that as a skip reason so the reconcile
  # worker's summary line and the reconcile telemetry name it.
  defp hold_skip(%{hold_reason: reason}) when is_atom(reason) and not is_nil(reason),
    do: %{reason => 1}

  defp hold_skip(_result), do: %{}

  defp add_summaries(acc, summary) do
    %{
      rules: acc.rules + Map.get(summary, :rules, 0),
      resolved_inputs: acc.resolved_inputs + Map.get(summary, :resolved_inputs, 0),
      desired_assignments: acc.desired_assignments + Map.get(summary, :desired_assignments, 0),
      upserted: acc.upserted + Map.get(summary, :upserted, 0),
      unchanged: acc.unchanged + Map.get(summary, :unchanged, 0),
      disabled: acc.disabled + Map.get(summary, :disabled, 0),
      skips: merge_skips(Map.get(acc, :skips, %{}), Map.get(summary, :skips, %{}))
    }
  end
end
