defmodule ServiceRadarWebNG.Devices.CredentialRuleMatchPreview do
  @moduledoc """
  Evaluates which active `ServiceRadar.Credentials.NetworkCredentialRule` SRQL
  target queries match a batch of previewed or imported devices, and suggests a
  pre-filled SRQL target query when zero rules match.

  Authorization is enforced via Ash policies when reading
  `NetworkCredentialRule` with the caller's `scope`. Callers lacking
  `settings.credentials.manage` receive `authorized: false` with an empty rule
  list so credential rule details are never leaked.
  """

  import Bitwise

  alias Ash.Error.Forbidden
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.SRQLAst
  alias ServiceRadarWebNG.Devices.ManualDeviceCreator

  require Ash.Query
  require Logger

  @type rule_match :: %{
          id: String.t(),
          name: String.t(),
          provider: String.t(),
          purpose: String.t(),
          target_query: String.t(),
          scope_type: String.t(),
          scope_value: String.t(),
          priority: integer(),
          matched_count: non_neg_integer()
        }

  @type preview_result :: %{
          authorized: boolean(),
          total_devices: non_neg_integer(),
          matched_device_count: non_neg_integer(),
          unmatched_device_count: non_neg_integer(),
          matched_rules: [rule_match()],
          suggested_target_query: String.t(),
          suggested_provider: String.t() | nil,
          new_rule_path: String.t()
        }

  @priority_suggestion_tags ~w(vendor site role zone env)
  @control_fields MapSet.new(~w(include_inactive include_retired))

  @doc """
  Loads enabled `NetworkCredentialRule` records authorized for `scope` and
  evaluates them against `devices`.
  """
  @spec preview_batch(term(), [map()], keyword()) :: {:ok, preview_result()}
  def preview_batch(scope, devices, opts \\ []) when is_list(devices) do
    case Keyword.fetch(opts, :rules) do
      {:ok, rules} when is_list(rules) ->
        {:ok, evaluate_rules(devices, rules, opts)}

      :error ->
        case load_enabled_rules(scope) do
          {:ok, rules} ->
            {:ok, evaluate_rules(devices, rules, opts)}

          {:error, :unauthorized} ->
            {:ok, unauthorized_preview(devices, opts)}

          {:error, reason} ->
            Logger.warning("Credential rule match preview failed to load rules: #{inspect(reason)}")
            {:ok, unauthorized_preview(devices, opts)}
        end
    end
  end

  @doc """
  Pure in-memory evaluation of active `NetworkCredentialRule` target queries
  against a batch of normalized or raw import device maps.
  """
  @spec evaluate_rules([map()], [map()], keyword()) :: preview_result()
  def evaluate_rules(devices, rules, opts \\ []) when is_list(devices) and is_list(rules) do
    default_partition =
      ManualDeviceCreator.coerce_partition(Keyword.get(opts, :default_partition, "default"))

    normalized_devices =
      devices
      |> Enum.with_index()
      |> Enum.map(fn {device, index} -> {index, normalize_device(device, default_partition)} end)

    {matched_rules, matched_indices} =
      rules
      |> Enum.filter(&active_device_rule?/1)
      |> Enum.reduce({[], MapSet.new()}, fn rule, {acc_rules, acc_indices} ->
        case match_rule_against_batch(rule, normalized_devices, opts) do
          {:ok, indices} when indices != [] ->
            summary = summarize_rule(rule, length(indices))
            {[summary | acc_rules], Enum.reduce(indices, acc_indices, &MapSet.put(&2, &1))}

          _ ->
            {acc_rules, acc_indices}
        end
      end)

    sorted_rules =
      Enum.sort_by(matched_rules, fn rule ->
        {rule.priority, -rule.matched_count, rule.name}
      end)

    total = length(normalized_devices)
    matched_count = MapSet.size(matched_indices)
    only_devices = Enum.map(normalized_devices, &elem(&1, 1))
    suggested_query = suggest_target_query(only_devices, default_partition)
    suggested_provider = suggest_provider(only_devices)

    %{
      authorized: true,
      total_devices: total,
      matched_device_count: matched_count,
      unmatched_device_count: max(total - matched_count, 0),
      matched_rules: sorted_rules,
      suggested_target_query: suggested_query,
      suggested_provider: suggested_provider,
      new_rule_path: new_rule_path(suggested_query, suggested_provider)
    }
  end

  @doc """
  Serializes matched rule summaries into string-keyed maps safe for JSON API
  responses (never includes secrets, trust bundles, or internal metadata).
  """
  @spec serialize_rules([rule_match()]) :: [map()]
  def serialize_rules(matched_rules) when is_list(matched_rules) do
    Enum.map(matched_rules, fn rule ->
      %{
        "id" => rule.id,
        "name" => rule.name,
        "provider" => rule.provider,
        "purpose" => rule.purpose,
        "target_query" => rule.target_query,
        "scope_type" => rule.scope_type,
        "scope_value" => rule.scope_value,
        "priority" => rule.priority,
        "matched_count" => rule.matched_count
      }
    end)
  end

  @doc """
  Builds a pre-filled `/settings/networks/credentials/new` path carrying the
  suggested SRQL target query (and optional provider).
  """
  @spec new_rule_path(String.t(), String.t() | nil) :: String.t()
  def new_rule_path(target_query, provider \\ nil) when is_binary(target_query) do
    params = maybe_prepend_param([{"target_query", target_query}], "provider", provider)

    "/settings/networks/credentials/new?" <> URI.encode_query(params)
  end

  @doc """
  Derives a concise SRQL target query matching a batch of devices, preferring
  shared `tags.<key>` values (`vendor`, `site`, `role`, `zone`, `env`), then
  shared `vendor_name`, `zone`, non-default `partition`, or camera `type_id:7`.
  """
  @spec suggest_target_query([map()], String.t()) :: String.t()
  def suggest_target_query(devices, default_partition \\ "default")

  def suggest_target_query([], _default_partition), do: "in:devices"

  def suggest_target_query(devices, default_partition) when is_list(devices) do
    normalized = Enum.map(devices, &normalize_device(&1, default_partition))

    tag_clauses = shared_tag_clauses(normalized)
    has_vendor_tag? = Enum.any?(tag_clauses, &String.starts_with?(&1, "tags.vendor:"))

    has_site_or_zone_tag? =
      Enum.any?(tag_clauses, &(String.starts_with?(&1, "tags.site:") or String.starts_with?(&1, "tags.zone:")))

    extra_clauses =
      []
      |> maybe_append_clause(not has_vendor_tag?, "vendor_name", shared_value(normalized, & &1.vendor_name))
      |> maybe_append_clause(not has_site_or_zone_tag?, "zone", shared_value(normalized, & &1.zone))
      |> maybe_append_partition_clause(normalized, has_site_or_zone_tag?)

    clauses = tag_clauses ++ extra_clauses

    clauses =
      if clauses == [] and all_cameras?(normalized) do
        ["type_id:7"]
      else
        clauses
      end

    Enum.join(["in:devices" | clauses], " ")
  end

  defp unauthorized_preview(devices, opts) do
    default_partition =
      ManualDeviceCreator.coerce_partition(Keyword.get(opts, :default_partition, "default"))

    normalized = Enum.map(devices, &normalize_device(&1, default_partition))
    suggested_query = suggest_target_query(normalized, default_partition)
    suggested_provider = suggest_provider(normalized)

    %{
      authorized: false,
      total_devices: length(devices),
      matched_device_count: 0,
      unmatched_device_count: length(devices),
      matched_rules: [],
      suggested_target_query: suggested_query,
      suggested_provider: suggested_provider,
      new_rule_path: new_rule_path(suggested_query, suggested_provider)
    }
  end

  defp load_enabled_rules(nil), do: {:error, :unauthorized}

  defp load_enabled_rules(scope) do
    NetworkCredentialRule
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(enabled == true)
    |> Ash.read(scope: scope)
    |> Page.unwrap()
    |> case do
      {:ok, rules} when is_list(rules) -> {:ok, rules}
      {:error, %Forbidden{}} -> {:error, :unauthorized}
      {:error, reason} -> {:error, reason}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp active_device_rule?(rule) when is_map(rule) do
    enabled = Map.get(rule, :enabled, Map.get(rule, "enabled", true))
    query = rule_string(rule, :target_query)

    enabled == true and query != "" and SRQLAst.entity(query) == "devices"
  end

  defp active_device_rule?(_rule), do: false

  defp match_rule_against_batch(rule, normalized_devices, opts) do
    query = rule_string(rule, :target_query)

    with {:ok, filters} <- parse_target_filters(query, opts) do
      indices =
        for {index, device} <- normalized_devices,
            in_rule_scope?(device, rule),
            matches_all_filters?(device, filters),
            do: index

      {:ok, indices}
    end
  end

  defp parse_target_filters(query, opts) do
    case parse_with_ast(query, opts) do
      {:ok, %{"filters" => filters}} when is_list(filters) ->
        {:ok, Enum.map(filters, &normalize_ast_filter/1)}

      {:ok, %{}} ->
        {:ok, []}

      {:error, :nif_unavailable} ->
        parse_fallback_filters(query)

      {:error, {:parse_error, :nif_not_loaded}} ->
        parse_fallback_filters(query)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_with_ast(query, opts) do
    case Keyword.fetch(opts, :parse_fn) do
      {:ok, parse_fn} ->
        SRQLAst.parse(query, parse_fn: parse_fn)

      :error ->
        if Code.ensure_loaded?(ServiceRadarSRQL.Native) and
             function_exported?(ServiceRadarSRQL.Native, :parse_ast, 1) do
          try do
            SRQLAst.parse(query)
          rescue
            ErlangError -> {:error, :nif_unavailable}
          catch
            :error, :nif_not_loaded -> {:error, :nif_unavailable}
          end
        else
          {:error, :nif_unavailable}
        end
    end
  end

  defp normalize_ast_filter(filter) when is_map(filter) do
    %{
      field: to_string(Map.get(filter, "field") || Map.get(filter, :field) || ""),
      op: to_string(Map.get(filter, "op") || Map.get(filter, :op) || "eq"),
      value: Map.get(filter, "value", Map.get(filter, :value))
    }
  end

  # Pure-Elixir fallback parser for standard SRQL filter tokens when the Rustler
  # NIF is unavailable (e.g., db_free unit tests without a compiled native .so).
  defp parse_fallback_filters(query) when is_binary(query) do
    filters =
      query
      |> String.trim()
      |> tokenize_srql()
      |> Enum.flat_map(fn token ->
        case parse_token(token) do
          :skip -> []
          {:ok, filter} -> [filter]
        end
      end)

    {:ok, filters}
  end

  defp tokenize_srql(query) do
    ~r/(?:[^\s"']+|"[^"]*"|'[^']*')+/
    |> Regex.scan(query)
    |> Enum.map(&hd/1)
  end

  defp parse_token(token) do
    {negated?, raw} =
      case token do
        "!" <> rest -> {true, rest}
        "-" <> rest -> {true, rest}
        other -> {false, other}
      end

    case String.split(raw, ":", parts: 2) do
      [field, value] when field != "" and value != "" ->
        lower_field = String.downcase(field)

        if lower_field in ["in", "sort", "limit", "time"] do
          :skip
        else
          build_token_filter(field, value, negated?)
        end

      _ ->
        :skip
    end
  end

  defp build_token_filter(field, value, negated?) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "(") and String.ends_with?(trimmed, ")") do
      values =
        trimmed
        |> String.slice(1..-2//1)
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> unquote_srql()))
        |> Enum.reject(&(&1 == ""))

      {:ok, %{field: field, op: if(negated?, do: "not_in", else: "in"), value: values}}
    else
      unquoted = unquote_srql(trimmed)

      op =
        cond do
          negated? -> "neq"
          String.contains?(unquoted, "%") or String.contains?(unquoted, "*") -> "like"
          true -> "eq"
        end

      {:ok, %{field: field, op: op, value: unquoted}}
    end
  end

  defp unquote_srql(value) do
    cond do
      String.starts_with?(value, "\"") and String.ends_with?(value, "\"") and byte_size(value) >= 2 ->
        String.slice(value, 1..-2//1)

      String.starts_with?(value, "'") and String.ends_with?(value, "'") and byte_size(value) >= 2 ->
        String.slice(value, 1..-2//1)

      true ->
        value
    end
  end

  defp in_rule_scope?(device, rule) do
    scope_type = rule_scope_type(rule)
    scope_value = rule_string(rule, :scope_value)

    case scope_type do
      :agent ->
        device.agent_id in [nil, ""] or device.agent_id == scope_value

      :partition ->
        device.partition == scope_value

      :gateway ->
        device.gateway_id == scope_value

      _ ->
        false
    end
  end

  defp matches_all_filters?(device, filters) do
    Enum.all?(filters, &matches_filter?(device, &1))
  end

  defp matches_filter?(device, %{field: field, op: op, value: value}) when is_binary(field) do
    normalized_field = String.downcase(String.trim(field))
    normalized_op = String.downcase(String.trim(to_string(op || "eq")))

    cond do
      MapSet.member?(@control_fields, normalized_field) ->
        true

      String.starts_with?(normalized_field, "tags.") ->
        tag_key = String.replace_prefix(normalized_field, "tags.", "")
        match_string_op(Map.get(device.tags, tag_key), normalized_op, value)

      String.starts_with?(normalized_field, "metadata.") ->
        meta_key = String.replace_prefix(normalized_field, "metadata.", "")
        match_string_op(Map.get(device.metadata, meta_key), normalized_op, value)

      normalized_field == "ip" ->
        match_ip_op(device.ip, normalized_op, value)

      normalized_field in ["vendor", "vendor_name"] ->
        match_string_op(device.vendor_name, normalized_op, value)

      normalized_field == "type" ->
        match_type_op(device, normalized_op, value)

      normalized_field == "type_id" ->
        match_int_op(device.type_id, normalized_op, value)

      normalized_field in ["is_active", "active"] ->
        match_bool_op(true, normalized_op, value)

      normalized_field in ["is_managed", "managed"] ->
        match_bool_op(true, normalized_op, value)

      normalized_field in ["hostname", "name", "mac", "model", "zone", "partition", "uid", "agent_id", "gateway_id"] ->
        actual = Map.get(device, String.to_existing_atom(normalized_field))
        match_string_op(actual, normalized_op, value)

      true ->
        false
    end
  end

  defp matches_filter?(_device, _filter), do: false

  defp match_type_op(device, op, value) when is_list(value) do
    matched = Enum.any?(value, &single_type_match?(device, &1))
    apply_negation(matched, op)
  end

  defp match_type_op(device, op, value) do
    matched =
      case op do
        o when o in ["contains", "like", "ilike", "not_like", "not_ilike"] ->
          wildcard_match?(device.type, to_string(value))

        _ ->
          single_type_match?(device, value)
      end

    apply_negation(matched, op)
  end

  defp single_type_match?(device, target) do
    target_str = target |> to_string() |> String.trim() |> String.downcase()
    device_type = String.downcase(device.type || "")

    cond do
      target_str == "" ->
        false

      device_type == target_str ->
        true

      Integer.parse(target_str) == {device.type_id, ""} and device.type_id > 0 ->
        true

      parse_type_id(target_str) > 0 and parse_type_id(target_str) == device.type_id ->
        true

      true ->
        false
    end
  end

  defp match_int_op(actual, op, values) when is_list(values) do
    matched =
      Enum.any?(values, fn v ->
        case parse_integer(v) do
          {:ok, parsed} -> parsed == actual
          :error -> false
        end
      end)

    apply_negation(matched, op)
  end

  defp match_int_op(actual, op, value) do
    matched =
      case parse_integer(value) do
        {:ok, parsed} -> parsed == actual
        :error -> false
      end

    apply_negation(matched, op)
  end

  defp match_bool_op(actual, op, value) do
    case normalize_bool(value) do
      bool when is_boolean(bool) -> apply_negation(actual == bool, op)
      _ -> false
    end
  end

  defp match_ip_op("", _op, _value), do: false
  defp match_ip_op(nil, _op, _value), do: false

  defp match_ip_op(ip, op, values) when is_list(values) do
    matched = Enum.any?(values, &ip_matches_target?(ip, to_string(&1)))
    apply_negation(matched, op)
  end

  defp match_ip_op(ip, op, value) when is_binary(value) do
    matched =
      if op in ["contains", "like", "ilike", "not_like", "not_ilike"] do
        wildcard_match?(ip, value)
      else
        ip_matches_target?(ip, value)
      end

    apply_negation(matched, op)
  end

  defp match_ip_op(_ip, _op, _value), do: false

  defp ip_matches_target?(ip, target) do
    target = String.trim(target)

    case String.split(target, "/", parts: 2) do
      [network_str, prefix_str] ->
        cidr_contains?(ip, network_str, prefix_str)

      [_single] ->
        String.downcase(ip) == String.downcase(target)
    end
  end

  defp cidr_contains?(ip_str, network_str, prefix_str) do
    with {:ok, ip_tuple} <- :inet.parse_strict_address(String.to_charlist(ip_str)),
         {:ok, net_tuple} <- :inet.parse_strict_address(String.to_charlist(network_str)),
         {prefix, ""} <- Integer.parse(prefix_str),
         true <- tuple_size(ip_tuple) == tuple_size(net_tuple) do
      bits = if tuple_size(ip_tuple) == 4, do: 32, else: 128

      if prefix >= 0 and prefix <= bits do
        shift = bits - prefix
        ip_int = ip_to_int(ip_tuple)
        net_int = ip_to_int(net_tuple)
        ip_int >>> shift == net_int >>> shift
      else
        false
      end
    else
      _ -> false
    end
  end

  defp ip_to_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    (a <<< 112) + (b <<< 96) + (c <<< 80) + (d <<< 64) +
      (e <<< 48) + (f <<< 32) + (g <<< 16) + h
  end

  defp match_string_op(nil, op, _value), do: negated_op?(op)
  defp match_string_op("", op, _value), do: negated_op?(op)

  defp match_string_op(actual, op, values) when is_list(values) do
    actual_down = actual |> to_string() |> String.trim() |> String.downcase()

    matched =
      Enum.any?(values, fn v ->
        v |> to_string() |> String.trim() |> String.downcase() == actual_down
      end)

    apply_negation(matched, op)
  end

  defp match_string_op(actual, op, value) do
    actual_str = actual |> to_string() |> String.trim()
    target_str = value |> to_string() |> String.trim()

    matched =
      case op do
        o when o in ["contains", "like", "ilike", "not_like", "not_ilike"] ->
          wildcard_match?(actual_str, target_str)

        _ ->
          String.downcase(actual_str) == String.downcase(target_str)
      end

    apply_negation(matched, op)
  end

  defp wildcard_match?(actual, pattern) when is_binary(actual) and is_binary(pattern) do
    down_actual = String.downcase(actual)
    down_pattern = String.downcase(pattern)

    if String.contains?(down_pattern, "%") or String.contains?(down_pattern, "*") do
      regex_src =
        down_pattern
        |> Regex.escape()
        |> String.replace("%", ".*")
        |> String.replace("\\*", ".*")

      case Regex.compile("^" <> regex_src <> "$") do
        {:ok, regex} -> Regex.match?(regex, down_actual)
        {:error, _} -> false
      end
    else
      String.contains?(down_actual, down_pattern)
    end
  end

  defp wildcard_match?(_actual, _pattern), do: false

  defp apply_negation(matched, op) do
    if negated_op?(op), do: not matched, else: matched
  end

  defp negated_op?(op), do: op in ["neq", "not_eq", "not_equals", "not_in", "not_like", "not_ilike"]

  defp normalize_device(device, default_partition) when is_map(device) do
    raw_partition = string_field(device, :partition)
    partition = if raw_partition == "", do: default_partition, else: String.downcase(raw_partition)
    type = string_field(device, :type)

    %{
      uid: string_field(device, :uid),
      name: string_field(device, :name),
      hostname: string_field(device, :hostname),
      ip: string_field(device, :ip),
      mac: string_field(device, :mac),
      vendor_name: string_field(device, :vendor_name),
      model: string_field(device, :model),
      zone: string_field(device, :zone),
      partition: partition,
      agent_id: string_field(device, :agent_id),
      gateway_id: string_field(device, :gateway_id),
      type: type,
      type_id: parse_type_id(type),
      tags: normalize_tags_map(Map.get(device, :tags) || Map.get(device, "tags")),
      metadata: normalize_metadata_map(Map.get(device, :metadata) || Map.get(device, "metadata"))
    }
  end

  defp normalize_tags_map(tags) when is_map(tags) do
    Map.new(tags, fn {k, v} ->
      {k |> to_string() |> String.trim() |> String.downcase(),
       if(is_nil(v), do: "", else: v |> to_string() |> String.trim())}
    end)
  end

  defp normalize_tags_map(tags) when is_list(tags) do
    Enum.reduce(tags, %{}, fn tag, acc ->
      if is_binary(tag) do
        case String.split(tag, "=", parts: 2) do
          [k, v] -> Map.put(acc, k |> String.trim() |> String.downcase(), String.trim(v))
          [k] -> Map.put(acc, k |> String.trim() |> String.downcase(), "")
        end
      else
        acc
      end
    end)
  end

  defp normalize_tags_map(_tags), do: %{}

  defp normalize_metadata_map(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} ->
      {k |> to_string() |> String.trim() |> String.downcase(),
       if(is_nil(v), do: "", else: v |> to_string() |> String.trim())}
    end)
  end

  defp normalize_metadata_map(_metadata), do: %{}

  defp shared_tag_clauses([]), do: []

  defp shared_tag_clauses([first | rest]) do
    common_tags =
      rest
      |> Enum.reduce(first.tags, fn device, acc ->
        Map.filter(acc, fn {k, v} -> v != "" and Map.get(device.tags, k) == v end)
      end)
      |> Enum.reject(fn {_k, v} -> v == "" end)
      |> Map.new()

    ordered_keys =
      @priority_suggestion_tags
      |> Enum.filter(&Map.has_key?(common_tags, &1))
      |> Kernel.++(
        common_tags
        |> Map.keys()
        |> Enum.reject(&(&1 in @priority_suggestion_tags))
        |> Enum.sort()
      )
      |> Enum.take(3)

    Enum.map(ordered_keys, fn key -> "tags.#{key}:#{format_srql_value(common_tags[key])}" end)
  end

  defp shared_value([], _fun), do: nil

  defp shared_value(devices, fun) do
    values =
      devices
      |> Enum.map(fun)
      |> Enum.map(&String.trim/1)
      |> Enum.uniq()

    case values do
      [single] when single != "" -> single
      _ -> nil
    end
  end

  defp maybe_append_clause(clauses, true, field, value) when is_binary(value) and value != "" do
    clauses ++ ["#{field}:#{format_srql_value(value)}"]
  end

  defp maybe_append_clause(clauses, _condition, _field, _value), do: clauses

  defp maybe_append_partition_clause(clauses, devices, false) do
    case shared_value(devices, & &1.partition) do
      partition when is_binary(partition) and partition not in ["", "default"] ->
        clauses ++ ["partition:#{format_srql_value(partition)}"]

      _ ->
        clauses
    end
  end

  defp maybe_append_partition_clause(clauses, _devices, true), do: clauses

  defp all_cameras?(devices) do
    devices != [] and Enum.all?(devices, &(&1.type_id == 7))
  end

  defp suggest_provider([]), do: nil

  defp suggest_provider(devices) do
    vendors =
      devices
      |> Enum.map(fn device ->
        vendor = Map.get(device.tags, "vendor") || device.vendor_name
        String.downcase(String.trim(vendor || ""))
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case vendors do
      [vendor] ->
        if String.contains?(vendor, "axis"), do: "axis"

      _ ->
        nil
    end
  end

  defp format_srql_value(value) do
    if Regex.match?(~r/^[A-Za-z0-9._-]+$/, value) do
      value
    else
      escaped = String.replace(value, "\"", "\\\"")
      "\"#{escaped}\""
    end
  end

  defp maybe_prepend_param(params, _key, nil), do: params
  defp maybe_prepend_param(params, _key, ""), do: params
  defp maybe_prepend_param(params, key, value), do: [{key, value} | params]

  defp summarize_rule(rule, matched_count) do
    %{
      id: to_string(Map.get(rule, :id) || Map.get(rule, "id") || ""),
      name: rule_string(rule, :name),
      provider: rule_string(rule, :provider),
      purpose: rule_string(rule, :purpose),
      target_query: rule_string(rule, :target_query),
      scope_type: to_string(Map.get(rule, :scope_type) || Map.get(rule, "scope_type") || ""),
      scope_value: rule_string(rule, :scope_value),
      priority: rule_int(rule, :priority, 100),
      matched_count: matched_count
    }
  end

  defp rule_scope_type(rule) do
    case rule_string(rule, :scope_type) do
      "agent" -> :agent
      "gateway" -> :gateway
      "partition" -> :partition
      _ -> nil
    end
  end

  defp rule_string(rule, key) do
    case Map.get(rule, key) || Map.get(rule, Atom.to_string(key)) do
      nil -> ""
      value -> value |> to_string() |> String.trim()
    end
  end

  defp rule_int(rule, key, default) do
    case Map.get(rule, key) || Map.get(rule, Atom.to_string(key)) do
      value when is_integer(value) -> value
      _ -> default
    end
  end

  defp string_field(map, key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp parse_integer(value) when is_integer(value), do: {:ok, value}

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> {:ok, parsed}
      _ -> :error
    end
  end

  defp parse_integer(_value), do: :error

  defp normalize_bool(value) when is_boolean(value), do: value

  defp normalize_bool(value) when is_binary(value) do
    case String.downcase(String.trim(value)) do
      "true" -> true
      "1" -> true
      "yes" -> true
      "false" -> false
      "0" -> false
      "no" -> false
      _ -> value
    end
  end

  defp normalize_bool(value), do: value

  defp parse_type_id(type) when is_binary(type) do
    case type |> String.trim() |> String.downcase() do
      "server" -> 1
      "desktop" -> 2
      "laptop" -> 3
      "iot" -> 7
      "camera" -> 7
      "firewall" -> 9
      "switch" -> 10
      "router" -> 12
      _ -> 0
    end
  end

  defp parse_type_id(_type), do: 0
end
