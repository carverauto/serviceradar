defmodule ServiceRadar.Catalog.Reconciler do
  @moduledoc """
  Guided installation, dry-run diff planner, and `RuleSeeder`-style managed
  upgrade reconciler (`0.1.0 -> 0.2.0`) for Solution Packs (`2.5`, Decision 3).

  ## Reconciliation Guarantees
  1. Validates typed `config` values against `manifest.json` (`min`, `max`, `enum`,
     `required`), binds abstract `credential_slots` to CNPG
     `InstalledSolutionPackCredentialBinding` + `DeclarativeCheckCredentialBinding`,
     and checks Wasm plugin and SDK dashboard readiness via `DependencyChecker`.
  2. Computes baseline `template_fingerprint` digests *after* substituting
     baseline `manifest.config` defaults and *before* applying operator
     `parameter_overrides`, so tuning parameters/thresholds/schedules or toggling
     `enabled` preserves `managed: true` and `template_fingerprint` parity.
  3. Honors `install_state: "paused"` on rules (`enabled: false`, recorded in
     `parameter_overrides["enabled"] = false` so subsequent upgrades never
     re-enable a paused rule without operator action).
  4. Never silently overwrites a structurally diverged (`template_fingerprint`
     mismatch) or detached (`managed: false`) check, rule, or dashboard unless
     the caller explicitly passes `decisions: %{resource_key => :reset_to_upstream}`.
  """

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Catalog.DependencyChecker
  alias ServiceRadar.Catalog.InstalledSolutionPack
  alias ServiceRadar.Catalog.InstalledSolutionPackCredentialBinding
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Dashboards.AuthoredDashboard
  alias ServiceRadar.Dashboards.DashboardInstance
  alias ServiceRadar.Dashboards.DashboardPanel
  alias ServiceRadar.DeclarativeChecks.CanonicalJSON
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheck
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheckCredentialBinding
  alias ServiceRadar.Observability.EventRule
  alias ServiceRadar.Observability.StatefulAlertRule
  alias ServiceRadar.Observability.ZenRule
  alias ServiceRadar.Plugins.ConfigSchema
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Repo

  require Ash.Query

  @reconciler_actor SystemActor.system(:solution_pack_reconciler)

  @transaction_resources [
    DeclarativeCheck,
    DeclarativeCheckCredentialBinding,
    StatefulAlertRule,
    EventRule,
    ZenRule,
    AuthoredDashboard,
    DashboardPanel,
    DashboardInstance,
    InstalledSolutionPack,
    InstalledSolutionPackCredentialBinding
  ]

  @stateful_rule_structural_fields ~w(signal match group_by event alert)
  @event_rule_structural_fields ~w(source_type source match event)
  @zen_rule_structural_fields ~w(stream_name subject format template builder_config jdm_definition)

  @doc """
  The installed record for `pack_id`, or `nil` when the pack is not installed.
  """
  @spec installed_pack(String.t(), keyword()) :: map() | nil
  def installed_pack(pack_id, opts \\ []) when is_binary(pack_id) and is_list(opts) do
    load_existing_pack(pack_id, opts)
  end

  @doc """
  Computes a dry-run installation or upgrade preview without mutating CNPG.
  """
  @spec preview(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def preview(pack_tree_or_validated, params \\ %{}, opts \\ []) do
    reconcile(pack_tree_or_validated, params, Keyword.put(opts, :dry_run, true))
  end

  @doc """
  Installs or upgrades a Solution Pack atomically (or computes a dry-run plan
  when `dry_run: true`).

  `params` accepts:
  - `"config"` / `:config` -- map of operator parameter values
  - `"credential_bindings"` / `:credential_bindings` -- map or list of slot bindings
    (`%{slot => %{credential_secret_id: ..., credential_rule_id: ...}}` or list of maps)
  - `"decisions"` / `:decisions` -- per-resource conflict choices on upgrade:
    `%{"check:slug" => :keep_customized | :reset_to_upstream | :delete}`
  - `"source"` / `:source` -- provenance metadata (`source_type`, `catalog_repository_id`,
    `source_commit_sha`, `source_release_tag`, `source_branch`, `source_pr_url`, `content_hash`)
  """
  @spec reconcile(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def reconcile(pack_tree_or_validated, params \\ %{}, opts \\ [])
      when is_map(pack_tree_or_validated) and is_map(params) and is_list(opts) do
    dry_run? = Keyword.get(opts, :dry_run, false) == true

    with :ok <- authorize_reconcile(opts, dry_run?),
         {:ok, validated} <- ensure_validated_pack(pack_tree_or_validated, opts),
         existing_pack = load_existing_pack(validated.manifest["id"], opts),
         merged_raw_config = merge_config_inputs(existing_pack, params),
         {:ok, resolved_config} <-
           PackManifest.validate_config_values(validated.manifest["config"], merged_raw_config),
         {:ok, default_config} <-
           PackManifest.validate_config_values(validated.manifest["config"], %{}),
         dep_opts =
           Keyword.put(opts, :bundled_dashboard_packages, validated.dashboard_packages),
         {:ok, dep_report} <- DependencyChecker.check(validated.manifest, dep_opts),
         :ok <- enforce_dependencies(dep_report, dry_run?, opts),
         {:ok, normalized_bindings} <-
           normalize_and_validate_bindings(
             validated.manifest["credential_slots"],
             existing_pack,
             params,
             dry_run?,
             opts
           ),
         {:ok, plan} <-
           build_reconciliation_plan(
             validated,
             existing_pack,
             default_config,
             resolved_config,
             normalized_bindings,
             dep_report,
             params,
             opts
           ) do
      if dry_run? do
        {:ok, Map.put(plan, :dry_run, true)}
      else
        apply_plan(
          plan,
          validated,
          existing_pack,
          resolved_config,
          normalized_bindings,
          params,
          opts
        )
      end
    end
  end

  @doc """
  Computes the canonical lowercase SHA-256 `template_fingerprint` for a rule map
  or struct (`"stateful_alert_rule" | "event_rule" | "zen_rule"`).
  """
  @spec rule_template_fingerprint(map() | struct(), String.t()) :: String.t()
  def rule_template_fingerprint(rule, kind) do
    plain = to_plain_string_map(rule)

    fields =
      case kind do
        "stateful_alert_rule" -> @stateful_rule_structural_fields
        "event_rule" -> @event_rule_structural_fields
        "zen_rule" -> @zen_rule_structural_fields
      end

    plain
    |> Map.take(fields)
    |> CanonicalJSON.sha256()
  end

  @doc """
  Computes the canonical lowercase SHA-256 `template_fingerprint` for an authored
  dashboard definition or `%AuthoredDashboard{}` (with `:panels`).
  """
  @spec dashboard_template_fingerprint(map() | struct()) :: String.t()
  def dashboard_template_fingerprint(dash) do
    plain = to_plain_string_map(dash)

    panels =
      plain
      |> Map.get("panels", [])
      |> List.wrap()
      |> Enum.map(&to_plain_string_map/1)
      |> Enum.sort_by(&(Map.get(&1, "position") || 0))
      |> Enum.with_index()
      |> Enum.map(fn {p, idx} ->
        %{
          "title" => to_string(Map.get(p, "title", "")),
          "srql_query" => to_string(Map.get(p, "srql_query", "")),
          "visual_type" => to_string(Map.get(p, "visual_type", "table")),
          "data_binding" => Map.get(p, "data_binding") || %{},
          "display_config" => Map.get(p, "display_config") || %{},
          "visual_config" => Map.get(p, "visual_config") || %{},
          "layout" => Map.get(p, "layout") || %{},
          "position" => Map.get(p, "position", idx)
        }
      end)

    CanonicalJSON.sha256(%{
      "version" => 1,
      "slug" => to_string(Map.get(plain, "slug", "")),
      "title" => to_string(Map.get(plain, "title", "")),
      "default_time_range" => to_string(Map.get(plain, "default_time_range") || "last_1h"),
      "panels" => panels
    })
  end

  @doc """
  Computes the canonical lowercase SHA-256 `template_fingerprint` for a managed
  `DashboardInstance` binding (`dashboard_id`, `route_slug`, `placement`,
  `name`, `default_settings`).
  """
  @spec dashboard_package_template_fingerprint(map() | struct()) :: String.t()
  def dashboard_package_template_fingerprint(entry) do
    plain = to_plain_string_map(entry)

    CanonicalJSON.sha256(%{
      "dashboard_id" => to_string(Map.get(plain, "dashboard_id", "")),
      "route_slug" => to_string(Map.get(plain, "route_slug", "")),
      "placement" => to_string(Map.get(plain, "placement") || "dashboard"),
      "name" => to_string(Map.get(plain, "name", "")),
      "default_settings" =>
        Map.get(plain, "default_settings") || Map.get(plain, "settings") || %{}
    })
  end

  ## Plan construction

  defp build_reconciliation_plan(
         validated,
         existing_pack,
         default_config,
         resolved_config,
         bindings,
         dep_report,
         params,
         opts
       ) do
    manifest = validated.manifest
    decisions = normalize_decisions(fetch_param(params, :decisions, %{}))
    custom_overrides = compute_config_overrides(default_config, resolved_config)

    with {:ok, check_plans} <-
           plan_checks(
             validated.checks,
             manifest,
             default_config,
             resolved_config,
             custom_overrides,
             decisions,
             opts
           ),
         {:ok, rule_plans} <-
           plan_rules(
             validated.rules,
             manifest,
             default_config,
             resolved_config,
             custom_overrides,
             decisions,
             opts
           ),
         {:ok, dashboard_plans} <-
           plan_dashboards(
             validated.dashboards,
             manifest,
             default_config,
             resolved_config,
             custom_overrides,
             decisions,
             opts
           ),
         {:ok, dashboard_package_plans} <-
           plan_dashboard_packages(
             Map.get(dep_report, :dashboard_dependencies, []),
             manifest,
             resolved_config,
             custom_overrides,
             decisions,
             opts
           ),
         {:ok, orphan_plans} <-
           plan_orphans(
             existing_pack,
             manifest,
             check_plans,
             rule_plans,
             dashboard_plans,
             decisions,
             opts
           ) do
      {:ok,
       %{
         pack_id: manifest["id"],
         slug: manifest["slug"],
         pack_version: manifest["version"],
         previous_version: existing_pack && field_val(existing_pack, :pack_version),
         mode: if(is_nil(existing_pack), do: :install, else: :upgrade),
         config_values: resolved_config,
         credential_bindings: bindings,
         checks: check_plans,
         rules: rule_plans,
         dashboards: dashboard_plans,
         dashboard_packages: dashboard_package_plans,
         orphans: orphan_plans,
         has_diverged?:
           Enum.any?(
             check_plans ++ rule_plans ++ dashboard_plans ++ dashboard_package_plans,
             &(&1.diverged? == true)
           )
       }}
    end
  end

  defp plan_checks(
         checks,
         manifest,
         default_config,
         resolved_config,
         config_overrides,
         decisions,
         opts
       ) do
    checks
    |> Enum.reduce_while({:ok, []}, fn %{entry: entry, raw: raw_doc}, {:ok, acc} ->
      file = entry["file"]

      with {:ok, baseline_doc} <- PackManifest.resolve_pack_params(raw_doc, default_config, file),
           {:ok, active_doc} <- PackManifest.resolve_pack_params(raw_doc, resolved_config, file) do
        slug = baseline_doc["slug"]
        res_key = "check:#{slug}"
        baseline_fp = CanonicalJSON.template_fingerprint(baseline_doc)
        existing = lookup_existing_check(slug, opts)
        decision = Map.get(decisions, res_key, :keep_customized)

        plan_item =
          classify_check_action(
            res_key,
            slug,
            manifest,
            baseline_doc,
            active_doc,
            baseline_fp,
            config_overrides,
            existing,
            decision
          )

        {:cont, {:ok, [plan_item | acc]}}
      else
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp classify_check_action(
         res_key,
         slug,
         manifest,
         baseline_doc,
         _active_doc,
         baseline_fp,
         config_overrides,
         nil,
         _decision
       ) do
    check_overrides = filter_check_input_overrides(baseline_doc, config_overrides)

    target_doc =
      baseline_doc
      |> Map.put("pack_id", manifest["id"])
      |> Map.put("pack_version", manifest["version"])
      |> Map.put("managed", true)
      |> Map.put("template_fingerprint", baseline_fp)
      |> Map.put("parameter_overrides", check_overrides)

    %{
      key: res_key,
      kind: :check,
      slug: slug,
      action: :create,
      diverged?: false,
      template_fingerprint: baseline_fp,
      parameter_overrides: check_overrides,
      target: target_doc,
      existing: nil
    }
  end

  defp classify_check_action(
         res_key,
         slug,
         manifest,
         baseline_doc,
         _active_doc,
         baseline_fp,
         config_overrides,
         existing,
         decision
       ) do
    was_managed? = field_val(existing, :managed) == true
    stored_fp = field_val(existing, :template_fingerprint)
    current_fp = CanonicalJSON.template_fingerprint(existing)
    diverged? = not was_managed? or stored_fp != current_fp

    existing_overrides = stringify_flat_map(field_val(existing, :parameter_overrides) || %{})

    merged_overrides =
      filter_check_input_overrides(baseline_doc, Map.merge(config_overrides, existing_overrides))

    cond do
      diverged? and decision != :reset_to_upstream ->
        %{
          key: res_key,
          kind: :check,
          slug: slug,
          action: if(was_managed?, do: :skipped_diverged, else: :skipped_detached),
          diverged?: true,
          template_fingerprint: stored_fp,
          parameter_overrides: existing_overrides,
          target: baseline_doc,
          existing: existing
        }

      not diverged? and stored_fp == baseline_fp and
        field_val(existing, :pack_version) == manifest["version"] and
          merged_overrides == existing_overrides ->
        %{
          key: res_key,
          kind: :check,
          slug: slug,
          action: :unchanged,
          diverged?: false,
          template_fingerprint: baseline_fp,
          parameter_overrides: existing_overrides,
          target: baseline_doc,
          existing: existing
        }

      true ->
        preserved_state =
          to_string(field_val(existing, :state) || baseline_doc["state"] || "enabled")

        target_doc =
          baseline_doc
          |> Map.put("pack_id", manifest["id"])
          |> Map.put("pack_version", manifest["version"])
          |> Map.put("managed", true)
          |> Map.put("state", preserved_state)
          |> Map.put("template_fingerprint", baseline_fp)
          |> Map.put("parameter_overrides", merged_overrides)

        %{
          key: res_key,
          kind: :check,
          slug: slug,
          action:
            if(decision == :reset_to_upstream and diverged?,
              do: :reset_to_upstream,
              else: :update
            ),
          diverged?: diverged?,
          template_fingerprint: baseline_fp,
          parameter_overrides: merged_overrides,
          target: target_doc,
          existing: existing
        }
    end
  end

  defp filter_check_input_overrides(baseline_doc, overrides) do
    declared =
      baseline_doc
      |> Map.get("inputs", [])
      |> MapSet.new(&to_string(Map.get(&1, "key") || ""))

    overrides
    |> Enum.filter(fn {k, _v} -> MapSet.member?(declared, to_string(k)) end)
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp plan_rules(
         rules,
         manifest,
         default_config,
         resolved_config,
         config_overrides,
         decisions,
         opts
       ) do
    rules
    |> Enum.reduce_while({:ok, []}, fn %{entry: entry, raw: raw_doc}, {:ok, acc} ->
      file = entry["file"]
      rule_kind = entry["kind"]

      install_state =
        Map.get(raw_doc, "install_state") || Map.get(entry, "install_state", "enabled")

      with {:ok, baseline_doc} <- PackManifest.resolve_pack_params(raw_doc, default_config, file),
           {:ok, active_doc} <- PackManifest.resolve_pack_params(raw_doc, resolved_config, file) do
        name = baseline_doc["name"]
        res_key = "rule:#{rule_kind}:#{name}"
        baseline_fp = rule_template_fingerprint(baseline_doc, rule_kind)
        existing = lookup_existing_rule(rule_kind, name, baseline_doc["subject"], opts)
        decision = Map.get(decisions, res_key, :keep_customized)

        plan_item =
          classify_rule_action(
            res_key,
            rule_kind,
            name,
            install_state,
            manifest,
            baseline_doc,
            active_doc,
            baseline_fp,
            config_overrides,
            existing,
            decision
          )

        {:cont, {:ok, [plan_item | acc]}}
      else
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp classify_rule_action(
         res_key,
         rule_kind,
         name,
         install_state,
         manifest,
         _baseline_doc,
         active_doc,
         baseline_fp,
         config_overrides,
         nil,
         _decision
       ) do
    initial_enabled? = install_state != "paused"

    overrides =
      %{}
      |> maybe_put_map("config", config_overrides)
      |> maybe_put_paused_override(install_state)

    target_doc =
      active_doc
      |> Map.put("enabled", initial_enabled?)
      |> Map.put("pack_id", manifest["id"])
      |> Map.put("pack_version", manifest["version"])
      |> Map.put("managed", true)
      |> Map.put("template_fingerprint", baseline_fp)
      |> Map.put("parameter_overrides", overrides)

    %{
      key: res_key,
      kind: :rule,
      rule_kind: rule_kind,
      name: name,
      install_state: install_state,
      action: :create,
      diverged?: false,
      template_fingerprint: baseline_fp,
      parameter_overrides: overrides,
      target: target_doc,
      existing: nil
    }
  end

  defp classify_rule_action(
         res_key,
         rule_kind,
         name,
         install_state,
         manifest,
         _baseline_doc,
         active_doc,
         baseline_fp,
         config_overrides,
         existing,
         decision
       ) do
    was_managed? = field_val(existing, :managed) == true
    stored_fp = field_val(existing, :template_fingerprint)
    current_fp = rule_template_fingerprint(existing, rule_kind)
    diverged? = not was_managed? or stored_fp != current_fp

    existing_overrides = stringify_flat_map(field_val(existing, :parameter_overrides) || %{})

    preserved_enabled =
      resolve_preserved_rule_enabled(existing, existing_overrides, install_state)

    merged_overrides =
      existing_overrides
      |> Map.put("enabled", preserved_enabled)
      |> put_nested_config_overrides(config_overrides)

    cond do
      diverged? and decision != :reset_to_upstream ->
        %{
          key: res_key,
          kind: :rule,
          rule_kind: rule_kind,
          name: name,
          install_state: install_state,
          action: if(was_managed?, do: :skipped_diverged, else: :skipped_detached),
          diverged?: true,
          template_fingerprint: stored_fp,
          parameter_overrides: existing_overrides,
          target: active_doc,
          existing: existing
        }

      not diverged? and stored_fp == baseline_fp and
        field_val(existing, :pack_version) == manifest["version"] and
          merged_overrides == existing_overrides ->
        %{
          key: res_key,
          kind: :rule,
          rule_kind: rule_kind,
          name: name,
          install_state: install_state,
          action: :unchanged,
          diverged?: false,
          template_fingerprint: baseline_fp,
          parameter_overrides: existing_overrides,
          target: active_doc,
          existing: existing
        }

      true ->
        target_doc =
          active_doc
          |> apply_rule_knob_overrides(existing, existing_overrides)
          |> Map.put("enabled", preserved_enabled)
          |> Map.put("pack_id", manifest["id"])
          |> Map.put("pack_version", manifest["version"])
          |> Map.put("managed", true)
          |> Map.put("template_fingerprint", baseline_fp)
          |> Map.put("parameter_overrides", merged_overrides)

        %{
          key: res_key,
          kind: :rule,
          rule_kind: rule_kind,
          name: name,
          install_state: install_state,
          action:
            if(decision == :reset_to_upstream and diverged?,
              do: :reset_to_upstream,
              else: :update
            ),
          diverged?: diverged?,
          template_fingerprint: baseline_fp,
          parameter_overrides: merged_overrides,
          target: target_doc,
          existing: existing
        }
    end
  end

  defp resolve_preserved_rule_enabled(existing, existing_overrides, install_state) do
    cond do
      is_boolean(Map.get(existing_overrides, "enabled")) ->
        Map.get(existing_overrides, "enabled")

      is_boolean(field_val(existing, :enabled)) ->
        field_val(existing, :enabled)

      true ->
        install_state != "paused"
    end
  end

  defp apply_rule_knob_overrides(doc, existing, existing_overrides) do
    thresholds = Map.get(existing_overrides, "thresholds") || %{}

    Enum.reduce(
      ~w(threshold window_seconds cooldown_seconds renotify_seconds priority),
      doc,
      fn field, acc ->
        atom_f = String.to_existing_atom(field)

        cond do
          Map.has_key?(thresholds, field) ->
            Map.put(acc, field, Map.get(thresholds, field))

          not is_nil(field_val(existing, atom_f)) and not Map.has_key?(doc, field) ->
            Map.put(acc, field, field_val(existing, atom_f))

          true ->
            acc
        end
      end
    )
  end

  defp plan_dashboards(
         dashboards,
         manifest,
         default_config,
         resolved_config,
         config_overrides,
         decisions,
         opts
       ) do
    dashboards
    |> Enum.reduce_while({:ok, []}, fn %{entry: entry, raw: raw_doc}, {:ok, acc} ->
      file = entry["file"]

      with {:ok, baseline_doc} <- PackManifest.resolve_pack_params(raw_doc, default_config, file),
           {:ok, active_doc} <- PackManifest.resolve_pack_params(raw_doc, resolved_config, file) do
        slug = baseline_doc["slug"]
        res_key = "dashboard:#{slug}"
        baseline_fp = dashboard_template_fingerprint(baseline_doc)
        existing = lookup_existing_dashboard(slug, opts)
        decision = Map.get(decisions, res_key, :keep_customized)

        plan_item =
          classify_dashboard_action(
            res_key,
            slug,
            manifest,
            baseline_doc,
            active_doc,
            baseline_fp,
            config_overrides,
            existing,
            decision
          )

        {:cont, {:ok, [plan_item | acc]}}
      else
        {:error, errs} -> {:halt, {:error, errs}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp classify_dashboard_action(
         res_key,
         slug,
         manifest,
         _baseline_doc,
         active_doc,
         baseline_fp,
         config_overrides,
         nil,
         _decision
       ) do
    overrides = maybe_put_map(%{}, "config", config_overrides)

    target_doc =
      active_doc
      |> Map.put("pack_id", manifest["id"])
      |> Map.put("pack_version", manifest["version"])
      |> Map.put("managed", true)
      |> Map.put("template_fingerprint", baseline_fp)
      |> Map.put("parameter_overrides", overrides)

    %{
      key: res_key,
      kind: :dashboard,
      slug: slug,
      action: :create,
      diverged?: false,
      template_fingerprint: baseline_fp,
      parameter_overrides: overrides,
      target: target_doc,
      existing: nil
    }
  end

  defp classify_dashboard_action(
         res_key,
         slug,
         manifest,
         _baseline_doc,
         active_doc,
         baseline_fp,
         config_overrides,
         existing,
         decision
       ) do
    was_managed? = field_val(existing, :managed) == true
    stored_fp = field_val(existing, :template_fingerprint)
    current_fp = dashboard_template_fingerprint(existing)
    diverged? = not was_managed? or stored_fp != current_fp

    existing_overrides = stringify_flat_map(field_val(existing, :parameter_overrides) || %{})
    merged_overrides = put_nested_config_overrides(existing_overrides, config_overrides)

    cond do
      diverged? and decision != :reset_to_upstream ->
        %{
          key: res_key,
          kind: :dashboard,
          slug: slug,
          action: if(was_managed?, do: :skipped_diverged, else: :skipped_detached),
          diverged?: true,
          template_fingerprint: stored_fp,
          parameter_overrides: existing_overrides,
          target: active_doc,
          existing: existing
        }

      not diverged? and stored_fp == baseline_fp and
        field_val(existing, :pack_version) == manifest["version"] and
          merged_overrides == existing_overrides ->
        %{
          key: res_key,
          kind: :dashboard,
          slug: slug,
          action: :unchanged,
          diverged?: false,
          template_fingerprint: baseline_fp,
          parameter_overrides: existing_overrides,
          target: active_doc,
          existing: existing
        }

      true ->
        merged_vars =
          Map.merge(
            active_doc["variables"] || %{},
            Map.get(existing_overrides, "variables") || %{}
          )

        target_doc =
          active_doc
          |> Map.put("variables", merged_vars)
          |> Map.put("pack_id", manifest["id"])
          |> Map.put("pack_version", manifest["version"])
          |> Map.put("managed", true)
          |> Map.put("template_fingerprint", baseline_fp)
          |> Map.put("parameter_overrides", merged_overrides)

        %{
          key: res_key,
          kind: :dashboard,
          slug: slug,
          action:
            if(decision == :reset_to_upstream and diverged?,
              do: :reset_to_upstream,
              else: :update
            ),
          diverged?: diverged?,
          template_fingerprint: baseline_fp,
          parameter_overrides: merged_overrides,
          target: target_doc,
          existing: existing
        }
    end
  end

  defp plan_dashboard_packages(
         dashboard_deps,
         manifest,
         resolved_config,
         config_overrides,
         decisions,
         opts
       ) do
    caller_actor = extract_actor(opts)

    dashboard_deps
    |> Enum.filter(fn dep ->
      dep.status == :satisfied and is_binary(dep.route_slug) and dep.route_slug != ""
    end)
    |> Enum.reduce_while({:ok, []}, fn dep, {:ok, acc} ->
      route_slug = dep.route_slug
      res_key = "dashboard_package:#{route_slug}"
      decision = Map.get(decisions, res_key, :keep_customized)

      with {:ok, existing} <- lookup_existing_dashboard_instance(route_slug, opts),
           {:ok, active_name} <- resolve_dashboard_pkg_name(dep, resolved_config),
           {:ok, raw_settings} <- resolve_dashboard_pkg_settings(dep, resolved_config),
           {:ok, active_settings} <- validate_dashboard_pkg_settings(dep, raw_settings),
           :ok <-
             check_dashboard_route_ownership(
               existing,
               manifest["id"],
               dep.dashboard_id,
               route_slug,
               caller_actor,
               opts
             ),
           target_spec = %{
             "dashboard_id" => dep.dashboard_id,
             "dashboard_package_id" => dep.matched_package_id,
             "route_slug" => route_slug,
             "placement" => dep.placement || "dashboard",
             "name" => active_name,
             "settings" => active_settings,
             "enabled" => true
           },
           template_fp = dashboard_package_template_fingerprint(target_spec),
           {:ok, plan_item} <-
             classify_dashboard_package_action(
               res_key,
               dep,
               manifest,
               target_spec,
               template_fp,
               config_overrides,
               existing,
               decision,
               caller_actor,
               opts
             ) do
        {:cont, {:ok, [plan_item | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp resolve_dashboard_pkg_name(%{name: nil, dashboard_id: dashboard_id}, _resolved_config) do
    {:ok, dashboard_id}
  end

  defp resolve_dashboard_pkg_name(dep, resolved_config) do
    case PackManifest.resolve_pack_params(dep.name, resolved_config, "manifest.json") do
      {:ok, name} when is_binary(name) ->
        trimmed = String.trim(name)

        if trimmed == "" do
          {:error,
           {:invalid_dashboard_name, dep.route_slug, "name must resolve to a non-empty string"}}
        else
          {:ok, trimmed}
        end

      {:ok, _other} ->
        {:error,
         {:invalid_dashboard_name, dep.route_slug, "name must resolve to a non-empty string"}}

      {:error, errs} ->
        {:error, errs}
    end
  end

  defp resolve_dashboard_pkg_settings(%{settings: nil}, _resolved_config), do: {:ok, %{}}

  defp resolve_dashboard_pkg_settings(%{settings: raw_settings} = dep, resolved_config)
       when is_map(raw_settings) do
    case PackManifest.resolve_pack_params(raw_settings, resolved_config, "manifest.json") do
      {:ok, settings} when is_map(settings) ->
        {:ok, settings}

      {:ok, _other} ->
        {:error,
         {:invalid_dashboard_settings, dep.route_slug, ["settings must resolve to an object"]}}

      {:error, errs} ->
        {:error, errs}
    end
  end

  defp resolve_dashboard_pkg_settings(dep, _resolved_config) do
    {:error, {:invalid_dashboard_settings, dep.route_slug, ["settings must be an object"]}}
  end

  defp validate_dashboard_pkg_settings(dep, raw_settings) when is_map(raw_settings) do
    settings_schema =
      case Map.get(dep, :matched_settings_schema) do
        schema when is_map(schema) -> schema
        _ -> %{}
      end

    normalized = ConfigSchema.normalize_params(settings_schema, raw_settings)

    case ConfigSchema.validate_params(settings_schema, normalized) do
      :ok -> {:ok, normalized}
      {:error, errors} -> {:error, {:invalid_settings, errors}}
    end
  end

  defp check_dashboard_route_ownership(
         nil,
         _pack_id,
         _dashboard_id,
         _route_slug,
         _caller_actor,
         _opts
       ), do: :ok

  defp check_dashboard_route_ownership(
         existing,
         pack_id,
         dashboard_id,
         route_slug,
         caller_actor,
         opts
       ) do
    sp_meta = get_solution_pack_meta(existing)
    owned_by_this_pack? = is_map(sp_meta) and sp_meta["pack_id"] == pack_id
    existing_dashboard_id = resolve_existing_instance_dashboard_id(existing, sp_meta)

    cond do
      not owned_by_this_pack? ->
        {:error, {:dashboard_route_conflict, route_slug}}

      is_binary(existing_dashboard_id) and existing_dashboard_id != dashboard_id ->
        {:error, {:dashboard_route_conflict, route_slug}}

      true ->
        case caller_can_read_dashboard_instance(existing, caller_actor, opts) do
          {:ok, true} -> :ok
          {:ok, false} -> {:error, {:dashboard_route_conflict, route_slug}}
          {:error, err} -> {:error, err}
        end
    end
  end

  defp classify_dashboard_package_action(
         res_key,
         dep,
         manifest,
         target_spec,
         template_fp,
         config_overrides,
         nil,
         _decision,
         caller_actor,
         opts
       ) do
    with :ok <- require_dashboard_instance_create_auth(caller_actor, opts) do
      overrides = maybe_put_map(%{}, "config", config_overrides)

      sp_meta =
        build_solution_pack_meta(
          manifest,
          dep.dashboard_id,
          template_fp,
          overrides,
          dep
        )

      {:ok,
       %{
         key: res_key,
         kind: :dashboard_package,
         dashboard_id: dep.dashboard_id,
         dashboard_package_id: dep.matched_package_id,
         expected_content_hash: Map.get(dep, :expected_content_hash),
         route_slug: dep.route_slug,
         action: :create,
         diverged?: false,
         template_fingerprint: template_fp,
         parameter_overrides: overrides,
         target: Map.put(target_spec, "solution_pack", sp_meta),
         existing: nil
       }}
    end
  end

  defp classify_dashboard_package_action(
         res_key,
         dep,
         manifest,
         target_spec,
         template_fp,
         config_overrides,
         existing,
         decision,
         caller_actor,
         opts
       ) do
    sp_meta = get_solution_pack_meta(existing) || %{}
    managed_by_this_pack? = sp_meta["pack_id"] == manifest["id"]
    was_managed? = managed_by_this_pack? and sp_meta["managed"] == true
    stored_fp = sp_meta["template_fingerprint"]
    current_fp = current_dashboard_instance_fingerprint(existing, sp_meta)
    diverged? = not was_managed? or stored_fp != current_fp
    existing_overrides = stringify_flat_map(sp_meta["parameter_overrides"] || %{})
    merged_overrides = put_nested_config_overrides(existing_overrides, config_overrides)
    safe_existing = project_dashboard_instance_summary(existing)

    cond do
      diverged? and decision != :reset_to_upstream ->
        {:ok,
         %{
           key: res_key,
           kind: :dashboard_package,
           dashboard_id: dep.dashboard_id,
           dashboard_package_id: dep.matched_package_id,
           route_slug: dep.route_slug,
           action: if(was_managed?, do: :skipped_diverged, else: :skipped_detached),
           diverged?: true,
           template_fingerprint: stored_fp,
           parameter_overrides: existing_overrides,
           target: target_spec,
           existing: safe_existing
         }}

      not diverged? and stored_fp == template_fp and
        sp_meta["pack_version"] == manifest["version"] and
        field_val(existing, :dashboard_package_id) == dep.matched_package_id and
        field_val(existing, :enabled) == true and
          merged_overrides == existing_overrides ->
        {:ok,
         %{
           key: res_key,
           kind: :dashboard_package,
           dashboard_id: dep.dashboard_id,
           dashboard_package_id: dep.matched_package_id,
           route_slug: dep.route_slug,
           action: :unchanged,
           diverged?: false,
           template_fingerprint: template_fp,
           parameter_overrides: existing_overrides,
           target: target_spec,
           existing: safe_existing
         }}

      true ->
        act =
          if decision == :reset_to_upstream and diverged?,
            do: :reset_to_upstream,
            else: :update

        with :ok <- require_dashboard_instance_edit_auth(existing, act, caller_actor, opts) do
          next_sp_meta =
            build_solution_pack_meta(
              manifest,
              dep.dashboard_id,
              template_fp,
              merged_overrides,
              dep
            )

          {:ok,
           %{
             key: res_key,
             kind: :dashboard_package,
             dashboard_id: dep.dashboard_id,
             dashboard_package_id: dep.matched_package_id,
             expected_content_hash: Map.get(dep, :expected_content_hash),
             route_slug: dep.route_slug,
             action: act,
             diverged?: diverged?,
             template_fingerprint: template_fp,
             parameter_overrides: merged_overrides,
             target: Map.put(target_spec, "solution_pack", next_sp_meta),
             existing: safe_existing
           }}
        end
    end
  end

  defp current_dashboard_instance_fingerprint(existing, sp_meta) do
    existing_dashboard_id = resolve_existing_instance_dashboard_id(existing, sp_meta)

    dashboard_package_template_fingerprint(%{
      "dashboard_id" => existing_dashboard_id || "",
      "route_slug" => field_val(existing, :route_slug) || "",
      "placement" => to_string(field_val(existing, :placement) || "dashboard"),
      "name" => field_val(existing, :name) || "",
      "default_settings" => field_val(existing, :settings) || %{}
    })
  end

  defp dashboard_instance_unmodified_managed?(existing, pack_id) when is_map(existing) do
    sp_meta = get_solution_pack_meta(existing)

    is_map(sp_meta) and
      sp_meta["pack_id"] == pack_id and
      sp_meta["managed"] == true and
      is_binary(sp_meta["template_fingerprint"]) and
      current_dashboard_instance_fingerprint(existing, sp_meta) == sp_meta["template_fingerprint"]
  end

  defp dashboard_instance_unmodified_managed?(_, _), do: false

  defp project_dashboard_instance_summary(nil), do: nil

  defp project_dashboard_instance_summary(existing) when is_map(existing) do
    sp_meta = get_solution_pack_meta(existing) || %{}

    %{
      "dashboard_id" => resolve_existing_instance_dashboard_id(existing, sp_meta),
      "dashboard_package_id" => field_val(existing, :dashboard_package_id),
      "route_slug" => field_val(existing, :route_slug),
      "placement" => to_string(field_val(existing, :placement) || "dashboard"),
      "name" => field_val(existing, :name),
      "enabled" => field_val(existing, :enabled) == true,
      "managed" => sp_meta["managed"] == true,
      "pack_id" => sp_meta["pack_id"],
      "pack_version" => sp_meta["pack_version"]
    }
  end

  defp caller_can_read_dashboard_instance(existing, caller_actor, opts) do
    cond do
      is_nil(caller_actor) ->
        {:ok, false}

      match?(%{role: :system}, caller_actor) ->
        {:ok, true}

      cnpg_dashboard_policy_check?(existing, opts) ->
        DashboardInstance
        |> Ash.Query.for_read(:read, %{}, actor: caller_actor)
        |> Ash.Query.filter(id == ^existing.id)
        |> Ash.Query.limit(1)
        |> Ash.read_one(actor: caller_actor)
        |> case do
          {:ok, %DashboardInstance{}} -> {:ok, true}
          {:ok, nil} -> {:ok, false}
          {:error, %Forbidden{}} -> {:ok, false}
          {:error, err} -> {:error, err}
        end

      true ->
        visibility = field_val(existing, :visibility)
        owner_id = field_val(existing, :owner_id)
        actor_id = field_val(caller_actor, :id)

        allowed? =
          ActorHasPermission.match?(
            caller_actor,
            [permission: "dashboards.packages.view_all"],
            %{}
          ) or
            visibility in [:public, "public", nil] or
            (not is_nil(owner_id) and not is_nil(actor_id) and
               to_string(owner_id) == to_string(actor_id))

        {:ok, allowed?}
    end
  end

  defp require_dashboard_instance_create_auth(caller_actor, opts) do
    case caller_can_create_dashboard_instance(caller_actor, opts) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, Forbidden.exception([])}
    end
  end

  defp caller_can_create_dashboard_instance(caller_actor, opts) do
    cond do
      is_nil(caller_actor) ->
        {:ok, false}

      match?(%{role: :system}, caller_actor) ->
        {:ok, true}

      cnpg_dashboard_create_policy_check?(opts) ->
        case Ash.can({DashboardInstance, :create}, caller_actor, maybe_is: false) do
          {:ok, allowed?} when is_boolean(allowed?) -> {:ok, allowed?}
          {:error, %Forbidden{}} -> {:ok, false}
          {:error, _err} -> {:ok, false}
        end

      true ->
        allowed? =
          ActorHasPermission.match?(
            caller_actor,
            [permission: "dashboards.packages.publish"],
            %{}
          ) or
            ActorHasPermission.match?(
              caller_actor,
              [permission: "dashboards.packages.enable"],
              %{}
            )

        {:ok, allowed?}
    end
  end

  defp cnpg_dashboard_create_policy_check?(opts) do
    is_nil(Keyword.get(opts, :state_store)) and
      is_nil(Keyword.get(opts, :dashboard_instances_loader)) and
      is_pid(Process.whereis(Repo))
  end

  defp require_dashboard_instance_edit_auth(existing, act, caller_actor, opts) do
    ash_action = if act == :delete_orphan, do: :destroy, else: :update

    case caller_can_edit_dashboard_instance(existing, ash_action, caller_actor, opts) do
      {:ok, true} -> :ok
      {:ok, false} -> {:error, Forbidden.exception([])}
    end
  end

  defp caller_can_edit_dashboard_instance(existing, ash_action, caller_actor, opts) do
    cond do
      is_nil(caller_actor) ->
        {:ok, false}

      match?(%{role: :system}, caller_actor) ->
        {:ok, true}

      cnpg_dashboard_policy_check?(existing, opts) ->
        case Ash.can({existing, ash_action}, caller_actor, maybe_is: false) do
          {:ok, allowed?} when is_boolean(allowed?) -> {:ok, allowed?}
          {:error, %Forbidden{}} -> {:ok, false}
          {:error, _err} -> {:ok, false}
        end

      true ->
        owner_id = field_val(existing, :owner_id)
        actor_id = field_val(caller_actor, :id)

        allowed? =
          ActorHasPermission.match?(caller_actor, [permission: "dashboards.packages.enable"], %{}) or
            ActorHasPermission.match?(
              caller_actor,
              [permission: "dashboards.packages.share"],
              %{}
            ) or
            (not is_nil(owner_id) and not is_nil(actor_id) and
               to_string(owner_id) == to_string(actor_id))

        {:ok, allowed?}
    end
  end

  defp cnpg_dashboard_policy_check?(%DashboardInstance{}, opts) do
    is_nil(Keyword.get(opts, :state_store)) and
      is_nil(Keyword.get(opts, :dashboard_instances_loader)) and
      is_pid(Process.whereis(Repo))
  end

  defp cnpg_dashboard_policy_check?(_existing, _opts), do: false

  defp build_solution_pack_meta(manifest, dashboard_id, template_fp, overrides, dep) do
    base = %{
      "pack_id" => manifest["id"],
      "pack_version" => manifest["version"],
      "managed" => true,
      "template_fingerprint" => template_fp,
      "parameter_overrides" => overrides,
      "dashboard_id" => dashboard_id
    }

    maybe_put_binary(base, "content_hash", Map.get(dep, :expected_content_hash))
  end

  defp maybe_put_binary(map, key, val) when is_binary(val) and val != "",
    do: Map.put(map, key, val)

  defp maybe_put_binary(map, _key, _val), do: map

  defp get_solution_pack_meta(existing) when is_map(existing) do
    meta = field_val(existing, :metadata) || %{}

    case Map.get(meta, "solution_pack") || Map.get(meta, :solution_pack) do
      sp when is_map(sp) -> stringify_flat_map(sp)
      _ -> nil
    end
  end

  defp resolve_existing_instance_dashboard_id(existing, sp_meta) do
    assoc = field_val(existing, :dashboard_package)

    cond do
      is_map(assoc) and not is_nil(field_val(assoc, :dashboard_id)) ->
        to_string(field_val(assoc, :dashboard_id))

      not is_nil(field_val(existing, :dashboard_id)) ->
        to_string(field_val(existing, :dashboard_id))

      is_map(sp_meta) and is_binary(sp_meta["dashboard_id"]) ->
        sp_meta["dashboard_id"]

      true ->
        nil
    end
  end

  defp plan_orphans(nil, _manifest, _checks, _rules, _dashboards, _decisions, _opts),
    do: {:ok, []}

  defp plan_orphans(
         existing_pack,
         manifest,
         check_plans,
         rule_plans,
         dashboard_plans,
         decisions,
         opts
       ) do
    pack_id = manifest["id"]
    prev = field_val(existing_pack, :resource_manifest) || %{}
    next_checks = MapSet.new(check_plans, & &1.slug)
    next_rules = MapSet.new(rule_plans, &{&1.rule_kind, &1.name})
    next_dashboards = MapSet.new(dashboard_plans, & &1.slug)

    next_dashboard_packages =
      manifest
      |> DependencyChecker.collect_dashboard_dependencies()
      |> Enum.filter(&(is_binary(&1.route_slug) and &1.route_slug != ""))
      |> MapSet.new(& &1.route_slug)

    caller_actor = extract_actor(opts)

    orphan_checks =
      prev
      |> Map.get("checks", [])
      |> Enum.reject(&MapSet.member?(next_checks, &1))
      |> Enum.map(fn slug ->
        key = "check:#{slug}"
        %{key: key, kind: :check, slug: slug, action: orphan_action(decisions, key)}
      end)

    orphan_rules =
      prev
      |> Map.get("rules", [])
      |> Enum.reject(fn r ->
        MapSet.member?(next_rules, {r["kind"], r["name"]})
      end)
      |> Enum.map(fn r ->
        key = "rule:#{r["kind"]}:#{r["name"]}"

        %{
          key: key,
          kind: :rule,
          rule_kind: r["kind"],
          name: r["name"],
          action: orphan_action(decisions, key)
        }
      end)

    orphan_dashboards =
      prev
      |> Map.get("dashboards", [])
      |> Enum.reject(&MapSet.member?(next_dashboards, &1))
      |> Enum.map(fn slug ->
        key = "dashboard:#{slug}"
        %{key: key, kind: :dashboard, slug: slug, action: orphan_action(decisions, key)}
      end)

    orphan_dashboard_packages_res =
      prev
      |> Map.get("dashboard_packages", [])
      |> Enum.map(fn
        %{"route_slug" => slug} = entry -> {slug, entry["dashboard_id"]}
        %{route_slug: slug} = entry -> {slug, entry[:dashboard_id]}
        slug when is_binary(slug) -> {slug, nil}
        _ -> nil
      end)
      |> Enum.reject(fn
        nil -> true
        {slug, _} -> MapSet.member?(next_dashboard_packages, slug)
      end)
      |> Enum.reduce_while({:ok, []}, fn {slug, dash_id}, {:ok, acc} ->
        key = "dashboard_package:#{slug}"

        case plan_orphan_dashboard_package(
               slug,
               dash_id,
               key,
               pack_id,
               decisions,
               caller_actor,
               opts
             ) do
          {:ok, nil} -> {:cont, {:ok, acc}}
          {:ok, plan_item} -> {:cont, {:ok, [plan_item | acc]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)

    with {:ok, rev_dash_orphans} <- orphan_dashboard_packages_res do
      {:ok, orphan_checks ++ orphan_rules ++ orphan_dashboards ++ Enum.reverse(rev_dash_orphans)}
    end
  end

  defp plan_orphan_dashboard_package(slug, dash_id, key, pack_id, decisions, caller_actor, opts) do
    with {:ok, existing} <- lookup_existing_dashboard_instance(slug, opts) do
      case existing do
        nil ->
          {:ok, nil}

        inst ->
          sp_meta = get_solution_pack_meta(inst)

          if is_map(sp_meta) and sp_meta["pack_id"] == pack_id do
            case caller_can_read_dashboard_instance(inst, caller_actor, opts) do
              {:ok, false} ->
                {:ok, nil}

              {:error, err} ->
                {:error, err}

              {:ok, true} ->
                classify_orphan_dashboard_package(
                  inst,
                  sp_meta,
                  slug,
                  dash_id,
                  key,
                  pack_id,
                  decisions,
                  caller_actor,
                  opts
                )
            end
          else
            {:ok, nil}
          end
      end
    end
  end

  defp classify_orphan_dashboard_package(
         inst,
         sp_meta,
         slug,
         dash_id,
         key,
         pack_id,
         decisions,
         caller_actor,
         opts
       ) do
    requested = orphan_action(decisions, key)
    managed? = sp_meta["managed"] == true
    unmodified_managed? = dashboard_instance_unmodified_managed?(inst, pack_id)

    cond do
      not managed? ->
        {:ok,
         %{
           key: key,
           kind: :dashboard_package,
           route_slug: slug,
           dashboard_id: dash_id,
           action: :skipped_detached
         }}

      not unmodified_managed? ->
        {:ok,
         %{
           key: key,
           kind: :dashboard_package,
           route_slug: slug,
           dashboard_id: dash_id,
           action: :skipped_diverged
         }}

      requested == :delete_orphan ->
        with :ok <- require_dashboard_instance_edit_auth(inst, :delete_orphan, caller_actor, opts) do
          {:ok,
           %{
             key: key,
             kind: :dashboard_package,
             route_slug: slug,
             dashboard_id: dash_id,
             action: :delete_orphan
           }}
        end

      true ->
        with :ok <- require_dashboard_instance_edit_auth(inst, :detach_orphan, caller_actor, opts) do
          {:ok,
           %{
             key: key,
             kind: :dashboard_package,
             route_slug: slug,
             dashboard_id: dash_id,
             action: :detach_orphan
           }}
        end
    end
  end

  defp orphan_action(decisions, key) do
    case Map.get(decisions, key) do
      :delete -> :delete_orphan
      _ -> :detach_orphan
    end
  end

  ## Applying the Plan (CNPG Transaction or In-Memory Store)

  defp apply_plan(plan, validated, existing_pack, resolved_config, bindings, params, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) or is_function(store, 2) ->
        apply_plan_in_memory(
          plan,
          validated,
          existing_pack,
          resolved_config,
          bindings,
          params,
          store,
          opts
        )

      nil ->
        apply_plan_in_cnpg(
          plan,
          validated,
          existing_pack,
          resolved_config,
          bindings,
          params,
          opts
        )
    end
  end

  defp apply_plan_in_cnpg(plan, validated, existing_pack, resolved_config, bindings, params, opts) do
    caller_actor = extract_actor(opts) || @reconciler_actor
    source = stringify_flat_map(fetch_param(params, :source, %{}))

    tx_fun = fn ->
      with {:ok, check_results} <- apply_checks_cnpg(plan.checks, bindings, opts),
           {:ok, rule_results} <- apply_rules_cnpg(plan.rules),
           {:ok, dash_results} <- apply_dashboards_cnpg(plan.dashboards, caller_actor),
           {:ok, dash_pkg_results} <-
             apply_dashboard_packages_cnpg(
               plan.dashboard_packages,
               validated.manifest["id"],
               caller_actor,
               opts
             ),
           :ok <- apply_orphans_cnpg(plan.orphans, validated.manifest["id"], caller_actor, opts),
           {:ok, installed_pack} <-
             upsert_installed_pack_cnpg(
               validated.manifest,
               existing_pack,
               resolved_config,
               bindings,
               plan.dashboard_packages,
               source,
               caller_actor
             ) do
        {:ok,
         Map.merge(plan, %{
           dry_run: false,
           installed_pack: installed_pack,
           applied_checks: check_results,
           applied_rules: rule_results,
           applied_dashboards: dash_results,
           applied_dashboard_packages: dash_pkg_results
         })}
      end
    end

    if is_pid(Process.whereis(Repo)) do
      # Ash.transact, not Repo.transaction: it delivers the resources'
      # notifications once the transaction commits. Without them an installed
      # check is never scheduled and its alert rule is never reconciled.
      Ash.transact(@transaction_resources, fn ->
        case tx_fun.() do
          {:ok, res} -> res
          {:error, err} -> {:error, err}
        end
      end)
    else
      tx_fun.()
    end
  end

  defp apply_checks_cnpg(check_plans, pack_bindings, opts) do
    ctx_base = if Keyword.get(opts, :skip_srql_nif?, true), do: %{skip_srql_nif?: true}, else: %{}

    check_plans
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      res =
        case item.action do
          :create ->
            attrs = check_doc_to_ash_attrs(item.target, true)

            with {:ok, created} <-
                   DeclarativeCheck
                   |> Ash.Changeset.for_create(:create, attrs,
                     actor: @reconciler_actor,
                     context: ctx_base
                   )
                   |> Ash.create(actor: @reconciler_actor),
                 :ok <- project_check_bindings_cnpg(created, pack_bindings) do
              {:ok, %{slug: item.slug, action: :created, record: created}}
            end

          act when act in [:update, :reset_to_upstream] ->
            attrs = check_doc_to_ash_attrs(item.target, false)
            ctx = Map.put(ctx_base, :reconcile_managed, true)

            with {:ok, updated} <-
                   item.existing
                   |> Ash.Changeset.for_update(:update, attrs,
                     actor: @reconciler_actor,
                     context: ctx
                   )
                   |> Ash.update(actor: @reconciler_actor),
                 :ok <- project_check_bindings_cnpg(updated, pack_bindings) do
              {:ok, %{slug: item.slug, action: act, record: updated}}
            end

          other ->
            if item.existing do
              _ = project_check_bindings_cnpg(item.existing, pack_bindings)
            end

            {:ok, %{slug: item.slug, action: other, record: item.existing}}
        end

      case res do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp project_check_bindings_cnpg(check, pack_bindings) do
    declared_slots =
      check.credential_slots
      |> List.wrap()
      |> MapSet.new(&to_string(&1["slot"] || &1[:slot] || ""))

    relevant =
      Enum.filter(pack_bindings, fn b ->
        MapSet.member?(declared_slots, b.slot)
      end)

    Enum.reduce_while(relevant, :ok, fn b, :ok ->
      attrs = %{
        check_id: check.id,
        slot: b.slot,
        credential_secret_id: b.credential_secret_id,
        credential_rule_id: b.credential_rule_id
      }

      case DeclarativeCheckCredentialBinding.upsert_binding(attrs, actor: @reconciler_actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
  end

  defp apply_rules_cnpg(rule_plans) do
    rule_plans
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      res =
        case item.action do
          :create ->
            create_rule_cnpg(item.rule_kind, item.target)

          act when act in [:update, :reset_to_upstream] ->
            update_rule_cnpg(item.rule_kind, item.existing, item.target, act)

          other ->
            {:ok, %{name: item.name, kind: item.rule_kind, action: other, record: item.existing}}
        end

      case res do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp create_rule_cnpg(kind, doc) do
    {mod, attrs} = rule_module_and_attrs(kind, doc)

    case mod
         |> Ash.Changeset.for_create(:create, attrs, actor: @reconciler_actor)
         |> Ash.create(actor: @reconciler_actor) do
      {:ok, created} -> {:ok, %{name: doc["name"], kind: kind, action: :created, record: created}}
      {:error, err} -> {:error, err}
    end
  end

  defp update_rule_cnpg(kind, existing, doc, act) do
    {_mod, attrs} = rule_module_and_attrs(kind, doc)

    case existing
         |> Ash.Changeset.for_update(:update, attrs, actor: @reconciler_actor)
         |> Ash.update(actor: @reconciler_actor) do
      {:ok, updated} -> {:ok, %{name: doc["name"], kind: kind, action: act, record: updated}}
      {:error, err} -> {:error, err}
    end
  end

  defp rule_module_and_attrs("stateful_alert_rule", doc) do
    attrs = %{
      name: doc["name"],
      description: doc["description"],
      enabled: doc["enabled"] != false,
      priority: doc["priority"] || 100,
      signal: String.to_existing_atom(to_string(doc["signal"] || "log")),
      match: doc["match"] || %{},
      group_by: doc["group_by"] || ["serviceradar.sync.integration_source_id"],
      threshold: doc["threshold"] || 5,
      window_seconds: doc["window_seconds"] || 600,
      bucket_seconds: doc["bucket_seconds"] || 60,
      cooldown_seconds: doc["cooldown_seconds"] || 300,
      renotify_seconds: doc["renotify_seconds"] || 21_600,
      event: doc["event"] || %{},
      alert: doc["alert"] || %{},
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: doc["managed"] == true,
      template_fingerprint: doc["template_fingerprint"],
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    {StatefulAlertRule, attrs}
  end

  defp rule_module_and_attrs("event_rule", doc) do
    attrs = %{
      name: doc["name"],
      enabled: doc["enabled"] != false,
      priority: doc["priority"] || 100,
      source_type: String.to_existing_atom(to_string(doc["source_type"] || "log")),
      source: doc["source"] || %{},
      match: doc["match"] || %{},
      event: doc["event"] || %{},
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: doc["managed"] == true,
      template_fingerprint: doc["template_fingerprint"],
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    {EventRule, attrs}
  end

  defp rule_module_and_attrs("zen_rule", doc) do
    attrs = %{
      name: doc["name"],
      description: doc["description"],
      enabled: doc["enabled"] != false,
      order: doc["order"] || 100,
      stream_name: doc["stream_name"] || "events",
      subject: doc["subject"],
      template: doc["template"],
      builder_config: doc["builder_config"] || %{},
      jdm_definition: doc["jdm_definition"],
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: doc["managed"] == true,
      template_fingerprint: doc["template_fingerprint"],
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    {ZenRule, attrs}
  end

  defp apply_dashboards_cnpg(dashboard_plans, _caller_actor) do
    dashboard_plans
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      res =
        case item.action do
          :create ->
            create_dashboard_cnpg(item.target)

          act when act in [:update, :reset_to_upstream] ->
            update_dashboard_cnpg(item.existing, item.target, act)

          other ->
            {:ok, %{slug: item.slug, action: other, record: item.existing}}
        end

      case res do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp create_dashboard_cnpg(doc, attempts \\ 0)

  defp create_dashboard_cnpg(_doc, attempts) when attempts >= 8 do
    {:error, :dashboard_ref_generation_failed}
  end

  defp create_dashboard_cnpg(doc, attempts) do
    ref = Enum.random(1_000_000..9_999_999)

    attrs = %{
      dashboard_ref: ref,
      slug: doc["slug"],
      title: doc["title"],
      description: doc["description"],
      visibility: :public,
      status: :active,
      default_time_range: doc["default_time_range"] || "last_1h",
      layout: %{},
      variables: doc["variables"] || %{},
      metadata: doc["metadata"] || %{},
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: true,
      template_fingerprint: doc["template_fingerprint"],
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    case AuthoredDashboard
         |> Ash.Changeset.for_create(:create, attrs, actor: @reconciler_actor)
         |> Ash.create(actor: @reconciler_actor) do
      {:ok, dashboard} ->
        with :ok <- replace_dashboard_panels_cnpg(dashboard.id, doc["panels"] || []) do
          {:ok, %{slug: doc["slug"], action: :created, record: dashboard}}
        end

      {:error, err} ->
        if String.contains?(Exception.message(err), "dashboard_ref") do
          create_dashboard_cnpg(doc, attempts + 1)
        else
          {:error, err}
        end
    end
  end

  defp update_dashboard_cnpg(existing, doc, act) do
    attrs = %{
      title: doc["title"],
      description: doc["description"],
      default_time_range: doc["default_time_range"] || "last_1h",
      variables: doc["variables"] || %{},
      metadata: doc["metadata"] || %{},
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: true,
      template_fingerprint: doc["template_fingerprint"],
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    with {:ok, updated} <-
           existing
           |> Ash.Changeset.for_update(:update, attrs, actor: @reconciler_actor)
           |> Ash.update(actor: @reconciler_actor),
         :ok <- replace_dashboard_panels_cnpg(updated.id, doc["panels"] || []) do
      {:ok, %{slug: doc["slug"], action: act, record: updated}}
    end
  end

  defp replace_dashboard_panels_cnpg(dashboard_id, panels) do
    with {:ok, existing_panels} <-
           DashboardPanel.list_for_dashboard(dashboard_id, actor: @reconciler_actor),
         :ok <- destroy_all_panels(existing_panels) do
      panels
      |> Enum.with_index()
      |> Enum.reduce_while(:ok, fn {panel, idx}, :ok ->
        p_attrs = %{
          dashboard_id: dashboard_id,
          title: panel["title"],
          srql_query: panel["srql_query"],
          visual_type: String.to_existing_atom(to_string(panel["visual_type"])),
          data_binding: panel["data_binding"] || %{},
          display_config: panel["display_config"] || %{},
          visual_config: panel["visual_config"] || %{},
          layout: panel["layout"],
          position: panel["position"] || idx
        }

        case DashboardPanel.create_panel(p_attrs, actor: @reconciler_actor) do
          {:ok, _} -> {:cont, :ok}
          {:error, err} -> {:halt, {:error, err}}
        end
      end)
    end
  end

  defp destroy_all_panels(panels) do
    Enum.reduce_while(panels, :ok, fn p, :ok ->
      case Ash.destroy(p, actor: @reconciler_actor) do
        :ok -> {:cont, :ok}
        {:ok, _} -> {:cont, :ok}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
  end

  defp apply_dashboard_packages_cnpg(dashboard_package_plans, pack_id, caller_actor, opts) do
    dashboard_package_plans
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      res =
        case item.action do
          :create ->
            create_dashboard_instance_cnpg(item.target, caller_actor, opts)

          act when act in [:update, :reset_to_upstream] ->
            update_dashboard_instance_cnpg(
              item.route_slug,
              item.target,
              act,
              pack_id,
              caller_actor,
              opts
            )

          other ->
            {:ok, %{route_slug: item.route_slug, action: other, record: item.existing}}
        end

      case res do
        {:ok, entry} -> {:cont, {:ok, [entry | acc]}}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp create_dashboard_instance_cnpg(doc, caller_actor, opts) do
    with :ok <- require_dashboard_instance_create_auth(caller_actor, opts) do
      attrs = %{
        dashboard_package_id: doc["dashboard_package_id"],
        name: doc["name"],
        route_slug: doc["route_slug"],
        placement: coerce_placement_atom(doc["placement"]),
        enabled: true,
        settings: doc["settings"] || %{},
        metadata: %{"solution_pack" => doc["solution_pack"]}
      }

      case DashboardInstance
           |> Ash.Changeset.for_create(:create, attrs, actor: @reconciler_actor)
           |> Ash.create(actor: @reconciler_actor) do
        {:ok, instance} ->
          {:ok,
           %{
             route_slug: doc["route_slug"],
             action: :created,
             record: project_dashboard_instance_summary(instance)
           }}

        {:error, err} ->
          if unique_route_slug_error?(err) do
            {:error, {:dashboard_route_conflict, doc["route_slug"]}}
          else
            {:error, err}
          end
      end
    end
  end

  defp update_dashboard_instance_cnpg(route_slug, doc, act, pack_id, caller_actor, opts) do
    with {:ok, live} <- lookup_existing_dashboard_instance_cnpg(route_slug),
         :ok <-
           verify_live_dashboard_instance_for_update(
             live,
             doc,
             act,
             pack_id,
             route_slug,
             caller_actor,
             opts
           ) do
      existing_meta = field_val(live, :metadata) || %{}

      merged_meta =
        Map.put(stringify_flat_map(existing_meta), "solution_pack", doc["solution_pack"])

      # Omit owner_id, visibility, and is_default so operator choices are preserved across upgrades.
      attrs = %{
        dashboard_package_id: doc["dashboard_package_id"],
        name: doc["name"],
        placement: coerce_placement_atom(doc["placement"]),
        enabled: true,
        settings: doc["settings"] || %{},
        metadata: merged_meta
      }

      case live
           |> Ash.Changeset.for_update(:update, attrs, actor: @reconciler_actor)
           |> Ash.update(actor: @reconciler_actor) do
        {:ok, updated} ->
          {:ok,
           %{
             route_slug: route_slug,
             action: act,
             record: project_dashboard_instance_summary(updated)
           }}

        {:error, err} ->
          {:error, err}
      end
    end
  end

  defp verify_live_dashboard_instance_for_update(
         nil,
         _doc,
         _act,
         _pack_id,
         route_slug,
         _caller_actor,
         _opts
       ) do
    {:error, {:dashboard_route_conflict, route_slug}}
  end

  defp verify_live_dashboard_instance_for_update(
         live,
         doc,
         act,
         pack_id,
         route_slug,
         caller_actor,
         opts
       ) do
    with :ok <-
           check_dashboard_route_ownership(
             live,
             pack_id,
             doc["dashboard_id"],
             route_slug,
             caller_actor,
             opts
           ),
         :ok <- require_dashboard_instance_edit_auth(live, act, caller_actor, opts) do
      if act == :update and not dashboard_instance_unmodified_managed?(live, pack_id) do
        {:error, {:dashboard_route_conflict, route_slug}}
      else
        :ok
      end
    end
  end

  defp unique_route_slug_error?(err) do
    msg =
      try do
        Exception.message(err)
      rescue
        _ -> inspect(err)
      end

    String.contains?(msg, "unique_route_slug") or
      (String.contains?(msg, "route_slug") and String.contains?(String.downcase(msg), "unique"))
  end

  defp coerce_placement_atom(p) when p in [:dashboard, "dashboard"], do: :dashboard
  defp coerce_placement_atom(p) when p in [:map, "map"], do: :map
  defp coerce_placement_atom(p) when p in [:custom, "custom"], do: :custom
  defp coerce_placement_atom(_), do: :dashboard

  defp apply_orphans_cnpg(orphans, pack_id, caller_actor, opts) do
    Enum.reduce_while(orphans, :ok, fn orphan, :ok ->
      res =
        case {orphan.kind, orphan.action} do
          {:check, :detach_orphan} ->
            detach_check_cnpg(orphan.slug)

          {:check, :delete_orphan} ->
            delete_check_cnpg(orphan.slug)

          {:rule, :detach_orphan} ->
            detach_rule_cnpg(orphan.rule_kind, orphan.name)

          {:rule, :delete_orphan} ->
            delete_rule_cnpg(orphan.rule_kind, orphan.name)

          {:dashboard, :detach_orphan} ->
            detach_dashboard_cnpg(orphan.slug)

          {:dashboard, :delete_orphan} ->
            delete_dashboard_cnpg(orphan.slug)

          {:dashboard_package, :detach_orphan} ->
            detach_dashboard_package_cnpg(orphan.route_slug, pack_id, caller_actor, opts)

          {:dashboard_package, :delete_orphan} ->
            delete_dashboard_package_cnpg(orphan.route_slug, pack_id, caller_actor, opts)

          {:dashboard_package, skipped} when skipped in [:skipped_detached, :skipped_diverged] ->
            :ok
        end

      case res do
        :ok -> {:cont, :ok}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
  end

  defp detach_dashboard_package_cnpg(route_slug, pack_id, caller_actor, opts) do
    case lookup_existing_dashboard_instance_cnpg(route_slug) do
      {:ok, %DashboardInstance{} = inst} ->
        sp_meta = get_solution_pack_meta(inst)

        if is_map(sp_meta) and sp_meta["pack_id"] == pack_id and sp_meta["managed"] == true do
          with :ok <-
                 require_dashboard_instance_edit_auth(inst, :detach_orphan, caller_actor, opts) do
            existing_meta = stringify_flat_map(field_val(inst, :metadata) || %{})
            updated_sp = Map.put(sp_meta, "managed", false)
            merged_meta = Map.put(existing_meta, "solution_pack", updated_sp)

            inst
            |> Ash.Changeset.for_update(:update, %{metadata: merged_meta},
              actor: @reconciler_actor
            )
            |> Ash.update(actor: @reconciler_actor)
            |> case do
              {:ok, _} -> :ok
              {:error, err} -> {:error, err}
            end
          end
        else
          :ok
        end

      {:ok, nil} ->
        :ok

      {:error, err} ->
        {:error, err}
    end
  end

  defp delete_dashboard_package_cnpg(route_slug, pack_id, caller_actor, opts) do
    case lookup_existing_dashboard_instance_cnpg(route_slug) do
      {:ok, %DashboardInstance{} = inst} ->
        if dashboard_instance_unmodified_managed?(inst, pack_id) do
          with :ok <-
                 require_dashboard_instance_edit_auth(inst, :delete_orphan, caller_actor, opts) do
            case Ash.destroy(inst, actor: @reconciler_actor) do
              :ok -> :ok
              {:error, err} -> {:error, err}
            end
          end
        else
          :ok
        end

      {:ok, nil} ->
        :ok

      {:error, err} ->
        {:error, err}
    end
  end

  defp detach_check_cnpg(slug) do
    case DeclarativeCheck.get_by_slug(slug, actor: @reconciler_actor) do
      {:ok, %DeclarativeCheck{} = c} ->
        c
        |> Ash.Changeset.for_update(:update, %{managed: false},
          actor: @reconciler_actor,
          context: %{reconcile_managed: true}
        )
        |> Ash.update(actor: @reconciler_actor)
        |> case do
          {:ok, _} -> :ok
          {:error, err} -> {:error, err}
        end

      _ ->
        :ok
    end
  end

  defp delete_check_cnpg(slug) do
    case DeclarativeCheck.get_by_slug(slug, actor: @reconciler_actor) do
      {:ok, %DeclarativeCheck{} = c} ->
        case Ash.destroy(c, actor: @reconciler_actor) do
          :ok -> :ok
          {:error, err} -> {:error, err}
        end

      _ ->
        :ok
    end
  end

  defp detach_rule_cnpg(kind, name) do
    case lookup_existing_rule_cnpg(kind, name, nil) do
      nil ->
        :ok

      rule ->
        rule
        |> Ash.Changeset.for_update(:update, %{managed: false}, actor: @reconciler_actor)
        |> Ash.update(actor: @reconciler_actor)
        |> case do
          {:ok, _} -> :ok
          {:error, err} -> {:error, err}
        end
    end
  end

  defp delete_rule_cnpg(kind, name) do
    case lookup_existing_rule_cnpg(kind, name, nil) do
      nil ->
        :ok

      rule ->
        case Ash.destroy(rule, action: :destroy, actor: @reconciler_actor) do
          :ok -> :ok
          {:error, err} -> {:error, err}
        end
    end
  end

  defp detach_dashboard_cnpg(slug) do
    case AuthoredDashboard.get_by_slug(slug, actor: @reconciler_actor) do
      {:ok, %AuthoredDashboard{} = d} ->
        d
        |> Ash.Changeset.for_update(:update, %{managed: false}, actor: @reconciler_actor)
        |> Ash.update(actor: @reconciler_actor)
        |> case do
          {:ok, _} -> :ok
          {:error, err} -> {:error, err}
        end

      _ ->
        :ok
    end
  end

  defp delete_dashboard_cnpg(slug) do
    case AuthoredDashboard.get_by_slug(slug, actor: @reconciler_actor) do
      {:ok, %AuthoredDashboard{} = d} ->
        case Ash.destroy(d, actor: @reconciler_actor) do
          :ok -> :ok
          {:error, err} -> {:error, err}
        end

      _ ->
        :ok
    end
  end

  defp upsert_installed_pack_cnpg(
         manifest,
         existing_pack,
         resolved_config,
         bindings,
         dashboard_package_plans,
         source,
         caller_actor
       ) do
    now = DateTime.utc_now()

    resource_manifest = %{
      "checks" => Enum.map(manifest["resources"]["checks"] || [], & &1["slug"]),
      "rules" =>
        Enum.map(manifest["resources"]["rules"] || [], fn r ->
          %{"kind" => r["kind"], "name" => r["name"]}
        end),
      "dashboards" => Enum.map(manifest["resources"]["dashboards"] || [], & &1["slug"]),
      "dashboard_packages" =>
        build_resource_manifest_dashboard_packages(
          existing_pack,
          manifest,
          dashboard_package_plans
        )
    }

    source_type = coerce_source_type(Map.get(source, "source_type"))

    base_attrs = %{
      slug: manifest["slug"],
      name: manifest["name"],
      pack_version: manifest["version"],
      description: manifest["description"],
      categories: manifest["categories"] || [],
      icon: manifest["icon"],
      source_type: source_type,
      catalog_repository_id: Map.get(source, "catalog_repository_id"),
      source_commit_sha: Map.get(source, "source_commit_sha"),
      source_release_tag: Map.get(source, "source_release_tag"),
      source_branch: Map.get(source, "source_branch"),
      source_pr_url: Map.get(source, "source_pr_url"),
      content_hash: Map.get(source, "content_hash"),
      config_values: resolved_config,
      resource_manifest: resource_manifest,
      manifest_snapshot: Map.delete(manifest, "files"),
      last_synced_at: now
    }

    pack_res =
      case existing_pack do
        nil ->
          create_attrs =
            base_attrs
            |> Map.put(:pack_id, manifest["id"])
            |> Map.put(:installed_at, now)

          InstalledSolutionPack
          |> Ash.Changeset.for_create(:create, create_attrs, actor: caller_actor)
          |> Ash.create(actor: @reconciler_actor)

        existing ->
          update_attrs = Map.put(base_attrs, :upgraded_at, now)

          existing
          |> Ash.Changeset.for_update(:update, update_attrs, actor: caller_actor)
          |> Ash.update(actor: @reconciler_actor)
      end

    with {:ok, pack_record} <- pack_res,
         :ok <- sync_pack_bindings_cnpg(pack_record.id, bindings) do
      {:ok, pack_record}
    end
  end

  defp sync_pack_bindings_cnpg(installed_pack_id, bindings) do
    Enum.reduce_while(bindings, :ok, fn b, :ok ->
      attrs = %{
        installed_pack_id: installed_pack_id,
        slot: b.slot,
        credential_secret_id: b.credential_secret_id,
        credential_rule_id: b.credential_rule_id
      }

      case InstalledSolutionPackCredentialBinding.upsert_binding(attrs, actor: @reconciler_actor) do
        {:ok, _} -> {:cont, :ok}
        {:error, err} -> {:halt, {:error, err}}
      end
    end)
  end

  ## In-Memory Store Adapter (for fast hermetic unit tests)

  defp apply_plan_in_memory(
         plan,
         validated,
         existing_pack,
         resolved_config,
         bindings,
         params,
         store,
         opts
       )
       when is_pid(store) do
    manifest = validated.manifest
    source = stringify_flat_map(fetch_param(params, :source, %{}))
    caller_actor = extract_actor(opts)
    now = DateTime.utc_now()

    result =
      Agent.get_and_update(store, fn state ->
        with {:ok, next_state} <-
               apply_mem_dashboard_packages(
                 state,
                 plan.dashboard_packages,
                 manifest["id"],
                 caller_actor,
                 opts
               ),
             {:ok, next_state} <-
               apply_mem_orphans(next_state, plan.orphans, manifest["id"], caller_actor, opts) do
          final_state =
            next_state
            |> apply_mem_checks(plan.checks, bindings)
            |> apply_mem_rules(plan.rules)
            |> apply_mem_dashboards(plan.dashboards)
            |> apply_mem_installed_pack(
              manifest,
              existing_pack,
              resolved_config,
              bindings,
              plan.dashboard_packages,
              source,
              now
            )

          installed_pack = get_in(final_state, [:packs, manifest["id"]])
          {{:ok, installed_pack}, final_state}
        else
          {:error, reason} -> {{:error, reason}, state}
        end
      end)

    case result do
      {:ok, installed_pack} ->
        {:ok,
         Map.merge(plan, %{
           dry_run: false,
           installed_pack: installed_pack
         })}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp apply_mem_checks(state, check_plans, bindings) do
    Enum.reduce(check_plans, state, fn item, acc ->
      acc =
        case item.action do
          act when act in [:create, :update, :reset_to_upstream] ->
            put_in(acc, [:checks, item.slug], item.target)

          _ ->
            acc
        end

      target_check = get_in(acc, [:checks, item.slug])

      if is_map(target_check) do
        declared =
          target_check
          |> Map.get("credential_slots", [])
          |> MapSet.new(&to_string(&1["slot"] || ""))

        projected =
          bindings
          |> Enum.filter(&MapSet.member?(declared, &1.slot))
          |> Map.new(&{&1.slot, &1})

        put_in(acc, [:check_bindings, item.slug], projected)
      else
        acc
      end
    end)
  end

  defp apply_mem_rules(state, rule_plans) do
    Enum.reduce(rule_plans, state, fn item, acc ->
      case item.action do
        act when act in [:create, :update, :reset_to_upstream] ->
          put_in(acc, [:rules, {item.rule_kind, item.name}], item.target)

        _ ->
          acc
      end
    end)
  end

  defp apply_mem_dashboards(state, dash_plans) do
    Enum.reduce(dash_plans, state, fn item, acc ->
      case item.action do
        act when act in [:create, :update, :reset_to_upstream] ->
          put_in(acc, [:dashboards, item.slug], item.target)

        _ ->
          acc
      end
    end)
  end

  defp apply_mem_dashboard_packages(state, dashboard_package_plans, pack_id, caller_actor, opts) do
    Enum.reduce_while(dashboard_package_plans, {:ok, state}, fn item, {:ok, acc} ->
      instances = Map.get(acc, :dashboard_instances, %{})

      case item.action do
        :create ->
          case require_dashboard_instance_create_auth(caller_actor, opts) do
            :ok ->
              if Map.has_key?(instances, item.route_slug) do
                {:halt, {:error, {:dashboard_route_conflict, item.route_slug}}}
              else
                rec = %{
                  id: Ash.UUIDv7.generate(),
                  dashboard_package_id: item.target["dashboard_package_id"],
                  dashboard_id: item.target["dashboard_id"],
                  route_slug: item.route_slug,
                  name: item.target["name"],
                  placement: coerce_placement_atom(item.target["placement"]),
                  enabled: true,
                  is_default: false,
                  visibility: :public,
                  owner_id: nil,
                  settings: item.target["settings"] || %{},
                  metadata: %{"solution_pack" => item.target["solution_pack"]}
                }

                {:cont,
                 {:ok,
                  Map.put(acc, :dashboard_instances, Map.put(instances, item.route_slug, rec))}}
              end

            {:error, reason} ->
              {:halt, {:error, reason}}
          end

        act when act in [:update, :reset_to_upstream] ->
          live = Map.get(instances, item.route_slug)

          case verify_live_dashboard_instance_for_update(
                 live,
                 item.target,
                 act,
                 pack_id,
                 item.route_slug,
                 caller_actor,
                 opts
               ) do
            :ok ->
              existing_meta = stringify_flat_map(field_val(live, :metadata) || %{})
              merged_meta = Map.put(existing_meta, "solution_pack", item.target["solution_pack"])

              rec =
                live
                |> Map.put(:dashboard_package_id, item.target["dashboard_package_id"])
                |> Map.put(:dashboard_id, item.target["dashboard_id"])
                |> Map.put(:name, item.target["name"])
                |> Map.put(:placement, coerce_placement_atom(item.target["placement"]))
                |> Map.put(:enabled, true)
                |> Map.put(:settings, item.target["settings"] || %{})
                |> Map.put(:metadata, merged_meta)

              {:cont,
               {:ok, Map.put(acc, :dashboard_instances, Map.put(instances, item.route_slug, rec))}}

            {:error, reason} ->
              {:halt, {:error, reason}}
          end

        _ ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp apply_mem_orphans(state, orphans, pack_id, caller_actor, opts) do
    Enum.reduce_while(orphans, {:ok, state}, fn orphan, {:ok, acc} ->
      case {orphan.kind, orphan.action} do
        {:check, :detach_orphan} ->
          {:cont,
           {:ok,
            update_in(acc, [:checks, orphan.slug], fn c -> c && Map.put(c, "managed", false) end)}}

        {:check, :delete_orphan} ->
          {:cont, {:ok, update_in(acc, [:checks], &Map.delete(&1 || %{}, orphan.slug))}}

        {:rule, :detach_orphan} ->
          {:cont,
           {:ok,
            update_in(acc, [:rules, {orphan.rule_kind, orphan.name}], fn r ->
              r && Map.put(r, "managed", false)
            end)}}

        {:rule, :delete_orphan} ->
          {:cont,
           {:ok,
            update_in(acc, [:rules], &Map.delete(&1 || %{}, {orphan.rule_kind, orphan.name}))}}

        {:dashboard, :detach_orphan} ->
          {:cont,
           {:ok,
            update_in(acc, [:dashboards, orphan.slug], fn d ->
              d && Map.put(d, "managed", false)
            end)}}

        {:dashboard, :delete_orphan} ->
          {:cont, {:ok, update_in(acc, [:dashboards], &Map.delete(&1 || %{}, orphan.slug))}}

        {:dashboard_package, :detach_orphan} ->
          case detach_mem_dashboard_package(acc, orphan.route_slug, pack_id, caller_actor, opts) do
            {:ok, next} -> {:cont, {:ok, next}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:dashboard_package, :delete_orphan} ->
          case delete_mem_dashboard_package(acc, orphan.route_slug, pack_id, caller_actor, opts) do
            {:ok, next} -> {:cont, {:ok, next}}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:dashboard_package, skipped} when skipped in [:skipped_detached, :skipped_diverged] ->
          {:cont, {:ok, acc}}
      end
    end)
  end

  defp detach_mem_dashboard_package(state, route_slug, pack_id, caller_actor, opts) do
    instances = Map.get(state, :dashboard_instances, %{})

    case Map.get(instances, route_slug) do
      inst when is_map(inst) ->
        sp_meta = get_solution_pack_meta(inst)

        if is_map(sp_meta) and sp_meta["pack_id"] == pack_id and sp_meta["managed"] == true do
          with :ok <-
                 require_dashboard_instance_edit_auth(inst, :detach_orphan, caller_actor, opts) do
            existing_meta = stringify_flat_map(field_val(inst, :metadata) || %{})
            updated_sp = Map.put(sp_meta, "managed", false)

            updated =
              Map.put(inst, :metadata, Map.put(existing_meta, "solution_pack", updated_sp))

            {:ok, Map.put(state, :dashboard_instances, Map.put(instances, route_slug, updated))}
          end
        else
          {:ok, state}
        end

      _ ->
        {:ok, state}
    end
  end

  defp delete_mem_dashboard_package(state, route_slug, pack_id, caller_actor, opts) do
    instances = Map.get(state, :dashboard_instances, %{})

    case Map.get(instances, route_slug) do
      inst when is_map(inst) ->
        if dashboard_instance_unmodified_managed?(inst, pack_id) do
          with :ok <-
                 require_dashboard_instance_edit_auth(inst, :delete_orphan, caller_actor, opts) do
            {:ok, Map.put(state, :dashboard_instances, Map.delete(instances, route_slug))}
          end
        else
          {:ok, state}
        end

      _ ->
        {:ok, state}
    end
  end

  defp apply_mem_installed_pack(
         state,
         manifest,
         existing_pack,
         resolved_config,
         bindings,
         dashboard_package_plans,
         source,
         now
       ) do
    resource_manifest = %{
      "checks" => Enum.map(manifest["resources"]["checks"] || [], & &1["slug"]),
      "rules" =>
        Enum.map(manifest["resources"]["rules"] || [], fn r ->
          %{"kind" => r["kind"], "name" => r["name"]}
        end),
      "dashboards" => Enum.map(manifest["resources"]["dashboards"] || [], & &1["slug"]),
      "dashboard_packages" =>
        build_resource_manifest_dashboard_packages(
          existing_pack,
          manifest,
          dashboard_package_plans
        )
    }

    pack_rec = %{
      id: (existing_pack && field_val(existing_pack, :id)) || Ash.UUIDv7.generate(),
      pack_id: manifest["id"],
      slug: manifest["slug"],
      name: manifest["name"],
      pack_version: manifest["version"],
      source_type: coerce_source_type(Map.get(source, "source_type")),
      catalog_repository_id: Map.get(source, "catalog_repository_id"),
      source_commit_sha: Map.get(source, "source_commit_sha"),
      source_release_tag: Map.get(source, "source_release_tag"),
      config_values: resolved_config,
      resource_manifest: resource_manifest,
      credential_bindings: bindings,
      installed_at: (existing_pack && field_val(existing_pack, :installed_at)) || now,
      upgraded_at: if(existing_pack, do: now)
    }

    put_in(state, [:packs, manifest["id"]], pack_rec)
  end

  ## Lookups

  defp load_existing_pack(pack_id, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) ->
        Agent.get(store, &get_in(&1, [:packs, pack_id]))

      _ ->
        if is_pid(Process.whereis(Repo)) do
          case InstalledSolutionPack.get_by_pack_id(pack_id, actor: @reconciler_actor) do
            {:ok, %InstalledSolutionPack{} = p} -> p
            _ -> nil
          end
        end
    end
  end

  defp lookup_existing_check(slug, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) ->
        Agent.get(store, &get_in(&1, [:checks, slug]))

      _ ->
        if is_pid(Process.whereis(Repo)) do
          case DeclarativeCheck.get_by_slug(slug, actor: @reconciler_actor) do
            {:ok, %DeclarativeCheck{} = c} -> c
            _ -> nil
          end
        end
    end
  end

  defp lookup_existing_rule(kind, name, subject, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) ->
        Agent.get(store, &get_in(&1, [:rules, {kind, name}]))

      _ ->
        if is_pid(Process.whereis(Repo)) do
          lookup_existing_rule_cnpg(kind, name, subject)
        end
    end
  end

  defp lookup_existing_rule_cnpg("stateful_alert_rule", name, _subject) do
    StatefulAlertRule
    |> Ash.Query.for_read(:read, %{}, actor: @reconciler_actor)
    |> Ash.Query.filter(name == ^name)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: @reconciler_actor)
    |> case do
      {:ok, row} -> row
      _ -> nil
    end
  end

  defp lookup_existing_rule_cnpg("event_rule", name, _subject) do
    EventRule
    |> Ash.Query.for_read(:read, %{}, actor: @reconciler_actor)
    |> Ash.Query.filter(name == ^name)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: @reconciler_actor)
    |> case do
      {:ok, row} -> row
      _ -> nil
    end
  end

  defp lookup_existing_rule_cnpg("zen_rule", name, subject) do
    query =
      ZenRule
      |> Ash.Query.for_read(:read, %{}, actor: @reconciler_actor)
      |> Ash.Query.filter(name == ^name)

    query = if is_binary(subject), do: Ash.Query.filter(query, subject == ^subject), else: query

    query
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: @reconciler_actor)
    |> case do
      {:ok, row} -> row
      _ -> nil
    end
  end

  defp lookup_existing_dashboard(slug, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) ->
        Agent.get(store, &get_in(&1, [:dashboards, slug]))

      _ ->
        if is_pid(Process.whereis(Repo)) do
          case AuthoredDashboard.get_by_slug(slug, actor: @reconciler_actor) do
            {:ok, %AuthoredDashboard{} = dash} ->
              panels =
                case DashboardPanel.list_for_dashboard(dash.id, actor: @reconciler_actor) do
                  {:ok, list} -> list
                  _ -> []
                end

              Map.put(dash, :panels, panels)

            _ ->
              nil
          end
        end
    end
  end

  ## Helpers & Validation

  defp build_resource_manifest_dashboard_packages(
         existing_pack,
         manifest,
         dashboard_package_plans
       ) do
    declared_slugs =
      manifest
      |> DependencyChecker.collect_dashboard_dependencies()
      |> Enum.filter(&(is_binary(&1.route_slug) and &1.route_slug != ""))
      |> MapSet.new(& &1.route_slug)

    detached_slugs =
      dashboard_package_plans
      |> Enum.filter(&(&1.action == :skipped_detached))
      |> MapSet.new(& &1.route_slug)

    active_entries =
      dashboard_package_plans
      |> Enum.reject(&(&1.action == :skipped_detached))
      |> Enum.map(fn dp ->
        %{"dashboard_id" => dp.dashboard_id, "route_slug" => dp.route_slug}
      end)

    active_slugs = MapSet.new(active_entries, & &1["route_slug"])

    retained_entries =
      existing_pack
      |> previous_dashboard_package_entries()
      |> Enum.filter(fn %{"route_slug" => slug} ->
        MapSet.member?(declared_slugs, slug) and
          not MapSet.member?(active_slugs, slug) and
          not MapSet.member?(detached_slugs, slug)
      end)

    Enum.sort_by(active_entries ++ retained_entries, & &1["route_slug"])
  end

  defp previous_dashboard_package_entries(nil), do: []

  defp previous_dashboard_package_entries(existing_pack) do
    existing_pack
    |> field_val(:resource_manifest)
    |> Kernel.||(%{})
    |> Map.get("dashboard_packages", [])
    |> Enum.flat_map(fn
      %{"route_slug" => slug} = entry when is_binary(slug) and slug != "" ->
        [%{"dashboard_id" => entry["dashboard_id"], "route_slug" => slug}]

      %{route_slug: slug} = entry when is_binary(slug) and slug != "" ->
        [%{"dashboard_id" => entry[:dashboard_id], "route_slug" => slug}]

      _ ->
        []
    end)
  end

  defp ensure_validated_pack(
         %{manifest: %{}, files: %{}, checks: _, rules: _, dashboards: _} = v,
         _opts
       ),
       do: {:ok, Map.put_new(v, :dashboard_packages, [])}

  defp ensure_validated_pack(file_map, opts), do: PackManifest.validate_pack_tree(file_map, opts)

  defp authorize_reconcile(opts, true) do
    authorize_any(opts, ["catalog.view", "catalog.packs.install", "catalog.gitops.sync"])
  end

  defp authorize_reconcile(opts, false) do
    authorize_any(opts, ["catalog.packs.install", "catalog.gitops.sync"])
  end

  defp authorize_any(opts, perms) do
    case extract_actor(opts) do
      nil ->
        {:error, Forbidden.exception([])}

      %{role: :system} ->
        :ok

      actor ->
        if Enum.any?(perms, &ActorHasPermission.match?(actor, [permission: &1], %{})) do
          :ok
        else
          {:error, Forbidden.exception([])}
        end
    end
  end

  defp lookup_existing_dashboard_instance(route_slug, opts) do
    case Keyword.get(opts, :dashboard_instances_loader) do
      loader when is_function(loader, 1) ->
        case loader.(route_slug) do
          {:ok, row} -> {:ok, row}
          {:error, reason} -> {:error, reason}
          row -> {:ok, row}
        end

      _ ->
        case Keyword.get(opts, :state_store) do
          store when is_pid(store) ->
            row =
              Agent.get(store, fn state ->
                state
                |> Map.get(:dashboard_instances, %{})
                |> Map.get(route_slug)
              end)

            {:ok, row}

          _ ->
            if is_pid(Process.whereis(Repo)) do
              lookup_existing_dashboard_instance_cnpg(route_slug)
            else
              {:ok, nil}
            end
        end
    end
  end

  defp lookup_existing_dashboard_instance_cnpg(route_slug) do
    DashboardInstance
    |> Ash.Query.for_read(:read, %{}, actor: @reconciler_actor)
    |> Ash.Query.filter(route_slug == ^route_slug)
    |> Ash.Query.load(:dashboard_package)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: @reconciler_actor)
  end

  defp enforce_dependencies(%{ready?: true}, _dry_run?, _opts), do: :ok
  defp enforce_dependencies(_dep_report, true, _opts), do: :ok

  defp enforce_dependencies(dep_report, false, opts) do
    if Keyword.get(opts, :install_paused, false) == true do
      :ok
    else
      unsatisfied_plugins =
        dep_report
        |> Map.get(:dependencies, [])
        |> Enum.filter(fn d -> d.required and d.status != :satisfied end)

      unsatisfied_dashboards =
        dep_report
        |> Map.get(:dashboard_dependencies, [])
        |> Enum.filter(fn d -> d.required and d.status != :satisfied end)

      cond do
        unsatisfied_plugins != [] ->
          {:error, {:unsatisfied_plugin_dependencies, unsatisfied_plugins}}

        unsatisfied_dashboards != [] ->
          {:error, {:unsatisfied_dashboard_package_dependencies, unsatisfied_dashboards}}

        true ->
          :ok
      end
    end
  end

  defp merge_config_inputs(existing_pack, params) do
    prev =
      case existing_pack do
        nil -> %{}
        p -> stringify_flat_map(field_val(p, :config_values) || %{})
      end

    supplied = stringify_flat_map(fetch_param(params, :config, %{}))
    Map.merge(prev, supplied)
  end

  defp compute_config_overrides(defaults, resolved) do
    resolved
    |> Enum.reject(fn {k, v} -> Map.get(defaults, k) == v end)
    |> Map.new()
  end

  defp normalize_and_validate_bindings(declared_slots, existing_pack, params, dry_run?, opts) do
    declared_by_slot = Map.new(declared_slots, &{&1["slot"], &1})
    existing_bindings = load_existing_pack_bindings(existing_pack, opts)
    supplied_bindings = coerce_binding_input(fetch_param(params, :credential_bindings, nil))

    merged_map =
      existing_bindings
      |> Map.new(&{&1.slot, &1})
      |> Map.merge(Map.new(supplied_bindings, &{&1.slot, &1}))
      |> Enum.filter(fn {slot, _} -> Map.has_key?(declared_by_slot, slot) end)
      |> Map.new()

    xor_err =
      Enum.find_value(merged_map, fn {slot, b} ->
        cond do
          not is_nil(b.credential_secret_id) and not is_nil(b.credential_rule_id) ->
            {:invalid_credential_binding, slot,
             "cannot bind both credential_secret_id and credential_rule_id"}

          is_nil(b.credential_secret_id) and is_nil(b.credential_rule_id) ->
            {:invalid_credential_binding, slot,
             "must bind either credential_secret_id or credential_rule_id"}

          true ->
            nil
        end
      end)

    missing_required =
      declared_slots
      |> Enum.filter(fn s ->
        Map.get(s, "required", true) != false and not Map.has_key?(merged_map, s["slot"])
      end)
      |> Enum.map(& &1["slot"])

    cond do
      not is_nil(xor_err) ->
        {:error, xor_err}

      missing_required != [] and not dry_run? and
          Keyword.get(opts, :install_paused, false) != true ->
        {:error, {:missing_required_credential_slots, missing_required}}

      true ->
        sorted =
          merged_map
          |> Map.values()
          |> Enum.sort_by(& &1.slot)

        {:ok, sorted}
    end
  end

  defp load_existing_pack_bindings(nil, _opts), do: []

  defp load_existing_pack_bindings(existing_pack, opts) do
    case Keyword.get(opts, :state_store) do
      store when is_pid(store) ->
        _ = store
        List.wrap(field_val(existing_pack, :credential_bindings))

      _ ->
        if is_pid(Process.whereis(Repo)) and not is_nil(field_val(existing_pack, :id)) do
          case InstalledSolutionPackCredentialBinding.list_by_pack(
                 field_val(existing_pack, :id),
                 actor: @reconciler_actor
               ) do
            {:ok, rows} ->
              Enum.map(rows, fn r ->
                %{
                  slot: r.slot,
                  credential_secret_id: r.credential_secret_id,
                  credential_rule_id: r.credential_rule_id
                }
              end)

            _ ->
              []
          end
        else
          []
        end
    end
  end

  defp coerce_binding_input(nil), do: []

  defp coerce_binding_input(list) when is_list(list) do
    Enum.map(list, fn raw ->
      %{
        slot: to_string(field_val(raw, :slot) || ""),
        credential_secret_id: field_val(raw, :credential_secret_id),
        credential_rule_id: field_val(raw, :credential_rule_id)
      }
    end)
  end

  defp coerce_binding_input(map) when is_map(map) do
    Enum.map(map, fn {slot, target} ->
      %{
        slot: to_string(slot),
        credential_secret_id: field_val(target, :credential_secret_id),
        credential_rule_id: field_val(target, :credential_rule_id)
      }
    end)
  end

  defp check_doc_to_ash_attrs(doc, include_slug?) do
    base = %{
      name: doc["name"],
      description: doc["description"],
      state: String.to_existing_atom(to_string(doc["state"] || "enabled")),
      schedule: doc["schedule"] || %{},
      target_binding: doc["target_binding"] || %{},
      inputs: doc["inputs"] || [],
      credential_slots: doc["credential_slots"] || [],
      nodes: doc["nodes"] || [],
      edges: doc["edges"] || [],
      alert_policy: doc["alert_policy"] || %{},
      ui_layout: doc["ui_layout"],
      pack_id: doc["pack_id"],
      pack_version: doc["pack_version"],
      managed: doc["managed"] == true,
      parameter_overrides: doc["parameter_overrides"] || %{}
    }

    # The update action accepts neither: a check keeps its slug and schema version.
    if include_slug?,
      do: Map.merge(base, %{schema_version: 1, slug: doc["slug"]}),
      else: base
  end

  defp normalize_decisions(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), coerce_decision(v)} end)
  end

  defp normalize_decisions(_), do: %{}

  defp coerce_decision(d) when d in [:reset_to_upstream, "reset_to_upstream"],
    do: :reset_to_upstream

  defp coerce_decision(d) when d in [:delete, "delete"], do: :delete
  defp coerce_decision(_), do: :keep_customized

  defp coerce_source_type(s) when s in [:builtin, "builtin"], do: :builtin
  defp coerce_source_type(s) when s in [:release_catalog, "release_catalog"], do: :release_catalog
  defp coerce_source_type(s) when s in [:gitops_tree, "gitops_tree"], do: :gitops_tree
  defp coerce_source_type(s) when s in [:upload, "upload"], do: :upload
  defp coerce_source_type(_), do: :builtin

  defp maybe_put_map(acc, _key, empty) when empty == %{}, do: acc
  defp maybe_put_map(acc, key, map), do: Map.put(acc, key, map)

  defp maybe_put_paused_override(acc, "paused"), do: Map.put(acc, "enabled", false)
  defp maybe_put_paused_override(acc, _), do: acc

  defp put_nested_config_overrides(existing_overrides, empty) when empty == %{},
    do: Map.delete(existing_overrides, "config")

  defp put_nested_config_overrides(existing_overrides, config_overrides) do
    Map.put(existing_overrides, "config", config_overrides)
  end

  defp extract_actor(opts) do
    case Keyword.get(opts, :actor) do
      nil ->
        case Keyword.get(opts, :scope) do
          %{user: user, permissions: %MapSet{} = perms} when is_map(user) ->
            Map.put(user, :permissions, perms)

          %{user: user} when not is_nil(user) ->
            user

          _ ->
            nil
        end

      actor ->
        actor
    end
  end

  defp fetch_param(map, atom_key, default) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp field_val(map, atom_key) when is_map(map) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> nil
    end
  end

  defp stringify_flat_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp to_plain_string_map(%{__struct__: _} = s) do
    s
    |> Map.from_struct()
    |> Map.drop([:__meta__, :__lateral_join_source__, :calculations, :aggregates])
    |> to_plain_string_map()
  end

  defp to_plain_string_map(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), normalize_plain_val(v)} end)
  end

  defp normalize_plain_val(%{__struct__: _} = s), do: to_plain_string_map(s)
  defp normalize_plain_val(m) when is_map(m), do: to_plain_string_map(m)
  defp normalize_plain_val(l) when is_list(l), do: Enum.map(l, &normalize_plain_val/1)

  defp normalize_plain_val(a) when is_atom(a) and not is_boolean(a) and not is_nil(a),
    do: Atom.to_string(a)

  defp normalize_plain_val(other), do: other
end
