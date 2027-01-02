defmodule ServiceRadar.NetworkConfig.Compliance do
  @moduledoc """
  Declarative configuration compliance evaluator backed exclusively by
  `network_config_nif`, built-in hardening policy pack seeding, and
  revision evaluation persistence.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.CompliancePack
  alias ServiceRadar.NetworkConfig.ComplianceResult
  alias ServiceRadar.NetworkConfig.GnmiPath
  alias ServiceRadar.NetworkConfig.Native
  alias ServiceRadar.NetworkConfig.Revision
  alias ServiceRadar.NetworkConfig.Stanza

  @valid_scopes ~w(full stanza)
  @valid_requirements ~w(required forbidden)
  @valid_modes ~w(all any none)
  @cli_match_kinds ~w(whole_line literal regex)
  @yang_match_kinds ~w(yang_path_exists yang_path_absent yang_path_equals yang_path_regex yang_path_cidr)
  @valid_match_kinds @cli_match_kinds ++ @yang_match_kinds

  @spec evaluate(String.t(), [map()], [map()]) :: {:ok, map()} | {:error, String.t()}
  def evaluate(body, stanzas, rules)
      when is_binary(body) and is_list(stanzas) and is_list(rules) do
    with :ok <- validate_rules(rules) do
      stanzas_json = Jason.encode!(Enum.map(stanzas, &stanza_wire/1))
      rules_json = Jason.encode!(Enum.map(rules, &rule_wire/1))

      case Native.evaluate_compliance_json(body, stanzas_json, rules_json) do
        {:ok, json} -> json |> Jason.decode() |> format_decode()
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    error -> handle_nif_error(error)
  end

  @spec validate_rules([map()]) :: :ok | {:error, String.t()}
  def validate_rules(rules) when is_list(rules) do
    Enum.reduce_while(rules, :ok, fn rule, :ok ->
      case validate_rule(rule) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  def validate_rules(_), do: {:error, "rules must be a list"}

  @doc "Seed all built-in hardening policy packs idempotently in CNPG."
  @spec seed_builtin_packs(keyword()) :: {:ok, [CompliancePack.t()]} | {:error, term()}
  def seed_builtin_packs(opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_compliance))

    builtin_packs()
    |> Enum.reduce_while({:ok, []}, fn attrs, {:ok, acc} ->
      case CompliancePack.seed(attrs, actor: actor) do
        {:ok, pack} -> {:cont, {:ok, [pack | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, packs} -> {:ok, Enum.reverse(packs)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Evaluate a captured revision against every enabled compliance pack whose
  `vendor_syntaxes` applies to `revision.vendor_syntax` (or empty list for all
  vendors) and persist each verdict via `ComplianceResult.record/2`.
  """
  @spec evaluate_revision(Revision.t(), [map()], keyword()) ::
          {:ok, [ComplianceResult.t()]} | {:error, term()}
  def evaluate_revision(%Revision{} = revision, stanzas, opts \\ []) when is_list(stanzas) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_compliance))
    now = Keyword.get(opts, :evaluated_at, DateTime.utc_now())

    with {:ok, packs} <- load_enabled_packs(actor),
         {:ok, existing_results} <- ComplianceResult.list_for_revision(revision.id, actor: actor) do
      existing_by_pack = Map.new(existing_results, &{&1.pack_id, &1})
      applicable = applicable_packs_for_revision(packs, revision, stanzas)

      applicable
      |> Enum.reduce_while({:ok, []}, fn {pack, rules}, {:ok, acc} ->
        evaluated_at =
          case Map.get(existing_by_pack, pack.id) do
            %{evaluated_at: prev} when not is_nil(prev) ->
              if DateTime.after?(prev, now), do: prev, else: now

            _ ->
              now
          end

        with {:ok, eval} <- evaluate(revision.body, stanzas, rules),
             {:ok, result} <-
               ComplianceResult.record(
                 %{
                   pack_id: pack.id,
                   pack_name: pack.name,
                   device_uid: revision.device_uid,
                   revision_id: revision.id,
                   status:
                     if(eval["status"] == "compliant", do: :compliant, else: :non_compliant),
                   passed_count: eval["passed_count"] || 0,
                   failed_count: eval["failed_count"] || 0,
                   findings: eval["findings"] || [],
                   evaluated_at: evaluated_at
                 },
                 actor: actor
               ) do
          {:cont, {:ok, [result | acc]}}
        else
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, results} -> {:ok, Enum.reverse(results)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Return only the compliance results for `revision_id` that belong to currently
  enabled packs applicable to that revision (excluding stale results from
  disabled or no-longer-applicable packs on reused revisions).
  """
  @spec current_results_for_revision(String.t(), keyword()) ::
          {:ok, [ComplianceResult.t()]} | {:error, term()}
  def current_results_for_revision(revision_id, opts \\ []) when is_binary(revision_id) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_compliance))

    with {:ok, %Revision{} = revision} <- Revision.get_by_id(revision_id, actor: actor),
         {:ok, packs} <- load_enabled_packs(actor),
         {:ok, stanzas} <- load_stanzas_if_scoped(revision, actor),
         {:ok, results} <- ComplianceResult.list_for_revision(revision.id, actor: actor) do
      applicable_pack_ids =
        packs
        |> applicable_packs_for_revision(revision, stanzas)
        |> MapSet.new(fn {pack, _rules} -> pack.id end)

      {:ok, Enum.filter(results, &MapSet.member?(applicable_pack_ids, &1.pack_id))}
    end
  end

  defp load_stanzas_if_scoped(%Revision{config_kind: :scoped_gnmi, id: rev_id}, actor) do
    Stanza.list_by_revision(rev_id, actor: actor)
  end

  defp load_stanzas_if_scoped(_revision, _actor), do: {:ok, []}

  defp applicable_packs_for_revision(packs, %Revision{} = revision, stanzas) do
    rev_vendor = ChasmCompiler.normalize_vendor(revision.vendor_syntax)

    Enum.flat_map(packs, fn pack ->
      normalized = ChasmCompiler.normalize_vendor_list(pack.vendor_syntaxes || [])

      if normalized == [] or rev_vendor in normalized do
        case applicable_rules_for_revision(pack.rules || [], revision, stanzas) do
          [] -> []
          rules -> [{pack, rules}]
        end
      else
        []
      end
    end)
  end

  @doc "Filter pack rules applicable to `revision`'s `config_format` and captured `scope_paths`."
  @spec applicable_rules_for_revision([map()], Revision.t(), [map()]) :: [map()]
  def applicable_rules_for_revision(rules, %Revision{} = revision, stanzas \\ [])
      when is_list(rules) do
    fmt = revision.config_format || "cli_text"

    cond do
      fmt == "cli_text" ->
        Enum.reject(rules, &(get_field(&1, "match_kind", "") in @yang_match_kinds))

      fmt in ["yang_json_ietf", "yang_json"] ->
        yang_rules = Enum.filter(rules, &(get_field(&1, "match_kind", "") in @yang_match_kinds))
        filter_yang_rules_by_scope(yang_rules, revision, stanzas)

      true ->
        []
    end
  end

  defp filter_yang_rules_by_scope(
         rules,
         %Revision{config_kind: :scoped_gnmi, scope_paths: scopes},
         stanzas
       )
       when is_list(scopes) and scopes != [] do
    parsed_scopes =
      Enum.flat_map(scopes, fn s ->
        {origin, p} =
          if is_map(s),
            do:
              {Map.get(s, "origin") || Map.get(s, :origin),
               Map.get(s, "path") || Map.get(s, :path)},
            else: {nil, s}

        case GnmiPath.parse_path_segments(p) do
          {:ok, segs} -> [{origin, segs}]
          _ -> []
        end
      end)

    if parsed_scopes == [] or Enum.any?(parsed_scopes, &(elem(&1, 1) == [])) do
      rules
    else
      Enum.flat_map(rules, &scope_yang_rule(&1, parsed_scopes, stanzas))
    end
  end

  defp filter_yang_rules_by_scope(rules, _revision, _stanzas), do: rules

  defp scope_yang_rule(rule, parsed_scopes, stanzas) do
    {rule_origin, rel} = split_optional_origin(get_field(rule, "yang_path", ""))

    if get_field(rule, "scope", "full") == "stanza" do
      kind = get_field(rule, "stanza_kind", nil)

      covered_paths =
        (stanzas || [])
        |> Enum.filter(fn s ->
          get_field(s, "stanza_kind", nil) == kind and is_binary(get_field(s, "yang_path", nil))
        end)
        |> Enum.flat_map(fn stanza ->
          yp = get_field(stanza, "yang_path", "")
          {stanza_origin, stanza_rel} = split_optional_origin(yp)
          effective_origin = rule_origin || stanza_origin

          with {:ok, joined} <- GnmiPath.join_paths(stanza_rel, rel),
               {:ok, joined_segs} <- GnmiPath.parse_path_segments(joined),
               true <- scope_matches_segments?(parsed_scopes, effective_origin, joined_segs) do
            [yp]
          else
            _ -> []
          end
        end)
        |> Enum.uniq()

      if covered_paths == [], do: [], else: [Map.put(rule, "target_stanza_paths", covered_paths)]
    else
      case GnmiPath.parse_path_segments(rel) do
        {:ok, r_segs} ->
          if scope_matches_segments?(parsed_scopes, rule_origin, r_segs), do: [rule], else: []

        _ ->
          []
      end
    end
  end

  defp scope_matches_segments?(parsed_scopes, req_origin, target_segs) do
    Enum.any?(parsed_scopes, fn {scope_origin, scope_segs} ->
      origin_ok? =
        is_nil(req_origin) or is_nil(scope_origin) or
          String.downcase(req_origin) == String.downcase(scope_origin)

      origin_ok? and GnmiPath.segments_prefix_match?(scope_segs, target_segs)
    end)
  end

  defp split_optional_origin(path) when is_binary(path) do
    trimmed = String.trim(path)

    case String.split(trimmed, ":/", parts: 2) do
      ["", rest] -> {"", "/" <> rest}
      [origin, rest] when origin != "" -> {origin, "/" <> rest}
      _ -> {nil, trimmed}
    end
  end

  defp split_optional_origin(_), do: {nil, ""}

  @doc "Built-in baseline hardening policy packs."
  @spec builtin_packs() :: [map()]
  defdelegate builtin_packs(), to: ServiceRadar.NetworkConfig.Compliance.BuiltinPacks

  defp load_enabled_packs(actor) do
    CompliancePack.list_enabled(actor: actor)
  end

  defp validate_rule(rule) when is_map(rule) do
    id = get_field(rule, "id", "")
    title = get_field(rule, "title", "")
    severity = get_field(rule, "severity", "medium")
    scope = get_field(rule, "scope", "")
    stanza_kind = get_field(rule, "stanza_kind", nil)
    requirement = get_field(rule, "requirement", "")
    mode = get_field(rule, "mode", "")
    match_kind = get_field(rule, "match_kind", "")
    patterns = get_field(rule, "patterns", [])
    remediation = get_field(rule, "remediation", nil)

    cond do
      not is_binary(id) or String.trim(id) == "" ->
        {:error, "compliance rule is missing id"}

      not is_binary(title) or String.trim(title) == "" ->
        {:error, "compliance rule '#{id}' title must be a non-empty string"}

      not is_binary(severity) or String.trim(severity) == "" ->
        {:error, "compliance rule '#{id}' severity must be a non-empty string"}

      scope not in @valid_scopes ->
        {:error, "compliance rule '#{id}' has invalid scope '#{inspect(scope)}'"}

      not is_nil(stanza_kind) and (not is_binary(stanza_kind) or String.trim(stanza_kind) == "") ->
        {:error, "compliance rule '#{id}' stanza_kind must be a non-empty string or nil"}

      scope == "stanza" and (not is_binary(stanza_kind) or String.trim(stanza_kind) == "") ->
        {:error, "compliance rule '#{id}' with scope 'stanza' requires stanza_kind"}

      requirement not in @valid_requirements ->
        {:error, "compliance rule '#{id}' has invalid requirement '#{inspect(requirement)}'"}

      mode not in @valid_modes ->
        {:error, "compliance rule '#{id}' has invalid mode '#{inspect(mode)}'"}

      match_kind not in @valid_match_kinds ->
        {:error, "compliance rule '#{id}' has invalid match_kind '#{inspect(match_kind)}'"}

      not is_nil(remediation) and not is_binary(remediation) ->
        {:error, "compliance rule '#{id}' remediation must be a string or nil"}

      match_kind in @yang_match_kinds ->
        validate_yang_rule(rule, id, match_kind, patterns)

      not is_list(patterns) or patterns == [] ->
        {:error, "compliance rule '#{id}' must declare at least one pattern"}

      true ->
        validate_patterns_with_native(rule, id, match_kind, patterns)
    end
  end

  defp validate_rule(_), do: {:error, "compliance rule must be a map"}

  defp validate_yang_rule(rule, id, match_kind, patterns) do
    yang_path = get_field(rule, "yang_path", nil)
    value = get_field(rule, "value", :missing)

    with true <-
           (is_binary(yang_path) and String.starts_with?(String.trim(yang_path), "/")) ||
             {:error, "compliance rule '#{id}' requires a yang_path starting with '/'"},
         :ok <- GnmiPath.validate_path_syntax(yang_path),
         true <- is_list(patterns) || {:error, "compliance rule '#{id}' patterns must be a list"},
         true <-
           (match_kind != "yang_path_equals" or value not in [:missing, nil]) ||
             {:error, "compliance rule '#{id}' requires value"},
         true <-
           (match_kind != "yang_path_regex" or patterns != []) ||
             {:error, "compliance rule '#{id}' must declare at least one pattern"},
         true <-
           (match_kind != "yang_path_cidr" or patterns != [] or is_binary(value)) ||
             {:error, "compliance rule '#{id}' requires a CIDR pattern or string value"},
         true <-
           Enum.all?(patterns, &(is_binary(&1) and String.trim(&1) != "")) ||
             {:error, "compliance rule '#{id}' contains an empty or non-string pattern"},
         {:ok, _} <- Native.evaluate_compliance_json("{}", "[]", Jason.encode!([rule_wire(rule)])) do
      :ok
    end
  end

  defp validate_patterns_with_native(rule, id, match_kind, patterns) do
    cond do
      Enum.any?(patterns, &(not is_binary(&1) or String.trim(&1) == "")) ->
        {:error, "compliance rule '#{id}' contains an empty or non-string pattern"}

      match_kind == "regex" ->
        case Native.evaluate_compliance_json("", "[]", Jason.encode!([rule_wire(rule)])) do
          {:ok, _} -> :ok
          {:error, reason} -> {:error, reason}
        end

      true ->
        :ok
    end
  end

  defp stanza_wire(stanza) do
    %{
      stanza_kind: get_field(stanza, "stanza_kind", ""),
      stanza_key: get_field(stanza, "stanza_key", ""),
      parent_stanza_key: get_field(stanza, "parent_stanza_key", nil),
      ordinal: get_field(stanza, "ordinal", 0),
      line_start: get_field(stanza, "line_start", 1),
      line_end: get_field(stanza, "line_end", 1),
      body_hash: get_field(stanza, "body_hash", ""),
      body: get_field(stanza, "body", ""),
      yang_path: get_field(stanza, "yang_path", nil),
      config_format: get_field(stanza, "config_format", nil),
      facts_json:
        get_field(stanza, "facts_json", nil) ||
          case get_field(stanza, "facts", nil) do
            m when is_map(m) -> Jason.encode!(m)
            _ -> "{}"
          end
    }
  end

  defp rule_wire(rule) do
    %{
      id: get_field(rule, "id", ""),
      title: get_field(rule, "title", ""),
      severity: get_field(rule, "severity", "medium"),
      scope: get_field(rule, "scope", ""),
      stanza_kind: get_field(rule, "stanza_kind", nil),
      requirement: get_field(rule, "requirement", ""),
      mode: get_field(rule, "mode", ""),
      match_kind: get_field(rule, "match_kind", ""),
      patterns: get_field(rule, "patterns", []) || [],
      remediation: get_field(rule, "remediation", nil),
      yang_path: get_field(rule, "yang_path", nil),
      value: get_field(rule, "value", nil),
      target_stanza_paths: get_field(rule, "target_stanza_paths", nil)
    }
  end

  defp get_field(map, key, default) do
    case Map.fetch(map, key) do
      {:ok, nil} ->
        default

      {:ok, val} ->
        val

      :error ->
        atom =
          try do
            String.to_existing_atom(key)
          rescue
            ArgumentError -> nil
          end

        if (atom && Map.has_key?(map, atom)) and not is_nil(Map.get(map, atom)),
          do: Map.get(map, atom),
          else: default
    end
  end

  defp format_decode({:ok, val}), do: {:ok, val}
  defp format_decode({:error, err}), do: {:error, Exception.message(err)}

  defp handle_nif_error(error) do
    message = Exception.message(error)

    if String.contains?(message, "nif"),
      do: {:error, "network config nif is not loaded"},
      else: {:error, message}
  end
end
