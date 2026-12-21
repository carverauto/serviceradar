defmodule ServiceRadarWebNG.Devices.CredentialRuleMatchPreview do
  @moduledoc """
  Evaluates which active `ServiceRadar.Credentials.NetworkCredentialRule` SRQL
  target queries match a batch of previewed or imported devices, and suggests a
  target query based on unmatched devices when any remain.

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
  @suggestable_tag_key ~r/^[a-z0-9_-]{1,64}$/
  @jsonb_key ~r/^[A-Za-z0-9_-]{1,64}$/
  @control_fields ~w(include_inactive include_retired)
  @negated_ops ~w(not_eq not_like not_in)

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

    unmatched_devices =
      for {index, device} <- normalized_devices, not MapSet.member?(matched_indices, index), do: device

    suggestion_devices =
      if unmatched_devices == [], do: Enum.map(normalized_devices, &elem(&1, 1)), else: unmatched_devices

    suggested_query = build_suggested_query(suggestion_devices)
    suggested_provider = suggest_provider(suggestion_devices)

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
  Derives a concise SRQL target query matching a batch of devices from clauses
  the SRQL device filter supports: shared lowercase `tags.<key>` values
  (preferring `vendor`, `site`, `role`, `zone`, `env`), then shared
  `vendor_name`, non-default `partition`, or camera `type_id:7`.
  """
  @spec suggest_target_query([map()], String.t()) :: String.t()
  def suggest_target_query(devices, default_partition \\ "default") when is_list(devices) do
    devices
    |> Enum.map(&normalize_device(&1, default_partition))
    |> build_suggested_query()
  end

  defp build_suggested_query([]), do: "in:devices"

  defp build_suggested_query(normalized) do
    tag_clauses = shared_tag_clauses(normalized)
    has_vendor_tag? = Enum.any?(tag_clauses, &String.starts_with?(&1, "tags.vendor:"))

    has_site_or_zone_tag? =
      Enum.any?(tag_clauses, &(String.starts_with?(&1, "tags.site:") or String.starts_with?(&1, "tags.zone:")))

    extra_clauses =
      []
      |> maybe_append_clause(not has_vendor_tag?, "vendor_name", shared_value(normalized, & &1.vendor_name))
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
    suggested_query = build_suggested_query(normalized)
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
    case SRQLAst.parse(query, Keyword.take(opts, [:parse_fn])) do
      {:ok, %{"filters" => filters}} when is_list(filters) ->
        {:ok, Enum.map(filters, &normalize_ast_filter/1)}

      {:ok, %{}} ->
        {:ok, []}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  defp normalize_ast_filter(filter) when is_map(filter) do
    %{
      field: to_string(Map.get(filter, "field") || ""),
      op: to_string(Map.get(filter, "op") || ""),
      value: Map.get(filter, "value")
    }
  end

  defp in_rule_scope?(device, rule) do
    scope_type = rule_scope_type(rule)
    scope_value = rule_string(rule, :scope_value)

    case scope_type do
      :agent ->
        is_nil(device.agent_id) or device.agent_id == scope_value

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

  defp matches_filter?(device, %{field: field, op: op, value: value}) do
    case field_value(device, field) do
      :control -> true
      {:text, actual} -> text_match?(actual, op, value)
      {:scalar_text, actual} -> not is_list(value) and text_match?(actual, op, value)
      {:equality, actual} -> op in ["eq", "not_eq"] and text_match?(actual, op, value)
      {:ip, actual} -> ip_match?(actual, op, value)
      {:mac, actual} -> mac_match?(actual, op, value)
      {:integer, actual} -> integer_match?(actual, op, value)
      {:boolean, actual} -> boolean_match?(actual, op, value)
      :unsupported -> false
    end
  end

  defp field_value(_device, field) when field in @control_fields, do: :control

  defp field_value(device, field) when field in ["uid", "partition", "model"],
    do: {:text, Map.get(device, String.to_existing_atom(field))}

  defp field_value(device, field) when field in ["vendor_name", "vendor"], do: {:text, device.vendor_name}
  defp field_value(device, "hostname"), do: {:scalar_text, device.hostname}
  defp field_value(device, "agent_id"), do: {:equality, device.agent_id}
  defp field_value(device, "gateway_id"), do: {:equality, device.gateway_id}
  defp field_value(device, "ip"), do: {:ip, device.ip}
  defp field_value(device, "mac"), do: {:mac, device.mac}
  defp field_value(device, field) when field in ["type", "device_type"], do: {:text, device.type || "Unknown"}
  defp field_value(device, "type_id"), do: {:integer, device.type_id}
  defp field_value(_device, "is_active"), do: {:boolean, true}
  defp field_value(device, "tags." <> key), do: jsonb_field(device.tags, key)
  defp field_value(device, "metadata." <> key), do: jsonb_field(device.metadata, key)
  defp field_value(_device, _field), do: :unsupported

  defp jsonb_field(map, key) do
    if Regex.match?(@jsonb_key, key), do: {:text, jsonb_text(Map.get(map, key))}, else: :unsupported
  end

  defp jsonb_text(nil), do: nil
  defp jsonb_text(value) when is_binary(value), do: value
  defp jsonb_text(value) when is_boolean(value), do: to_string(value)
  defp jsonb_text(value) when is_number(value), do: to_string(value)
  defp jsonb_text(_structured), do: :structured

  defp text_match?(:structured, op, _value), do: op in @negated_ops
  defp text_match?(actual, "eq", value) when is_binary(value), do: actual == value
  defp text_match?(actual, "not_eq", value) when is_binary(value), do: actual != value
  defp text_match?(nil, "like", _value), do: false
  defp text_match?(actual, "like", value) when is_binary(value), do: like?(actual, value, true)
  defp text_match?(nil, "not_like", _value), do: true
  defp text_match?(actual, "not_like", value) when is_binary(value), do: not like?(actual, value, true)
  defp text_match?(_actual, op, []) when op in ["in", "not_in"], do: true
  defp text_match?(actual, "in", values) when is_list(values), do: actual in values
  defp text_match?(actual, "not_in", values) when is_list(values), do: actual not in values
  defp text_match?(_actual, _op, _value), do: false

  defp like?(actual, pattern, case_insensitive?) do
    regex_source = like_regex_source(String.graphemes(pattern), "")
    flags = if case_insensitive?, do: "isu", else: "su"
    Regex.match?(Regex.compile!("^" <> regex_source <> "$", flags), actual)
  end

  defp like_regex_source([], acc), do: acc
  defp like_regex_source(["\\", char | rest], acc), do: like_regex_source(rest, acc <> Regex.escape(char))
  defp like_regex_source(["%" | rest], acc), do: like_regex_source(rest, acc <> ".*")
  defp like_regex_source(["_" | rest], acc), do: like_regex_source(rest, acc <> ".")
  defp like_regex_source([char | rest], acc), do: like_regex_source(rest, acc <> Regex.escape(char))

  defp ip_match?(actual, op, value) when op in ["eq", "not_eq"] and is_binary(value) do
    case parse_cidr(value) do
      {:ok, network, prefix} ->
        case parse_address(actual) do
          {:ok, address} -> op == "eq" == cidr_contains?(address, network, prefix)
          :error -> false
        end

      :error ->
        text_match?(actual, op, value)
    end
  end

  defp ip_match?(actual, op, value) when op in ["like", "not_like"], do: text_match?(actual, op, value)
  defp ip_match?(_actual, _op, _value), do: false

  defp parse_cidr(value) do
    with [network_str, prefix_str] <- String.split(String.trim(value), "/", parts: 2),
         {:ok, network} <- parse_address(network_str),
         {prefix, ""} <- Integer.parse(prefix_str),
         true <- prefix >= 0 and prefix <= address_bits(network) do
      {:ok, network, prefix}
    else
      _ -> :error
    end
  end

  defp parse_address(nil), do: :error

  defp parse_address(value) do
    case :inet.parse_strict_address(String.to_charlist(value)) do
      {:ok, address} -> {:ok, address}
      {:error, _} -> :error
    end
  end

  defp address_bits(address) when tuple_size(address) == 4, do: 32
  defp address_bits(_address), do: 128

  defp cidr_contains?(address, network, prefix) do
    bits = address_bits(network)

    if tuple_size(address) == tuple_size(network) do
      shift = bits - prefix
      ip_to_int(address) >>> shift == ip_to_int(network) >>> shift
    else
      false
    end
  end

  defp ip_to_int({a, b, c, d}), do: (a <<< 24) + (b <<< 16) + (c <<< 8) + d

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    (a <<< 112) + (b <<< 96) + (c <<< 80) + (d <<< 64) +
      (e <<< 48) + (f <<< 32) + (g <<< 16) + h
  end

  defp mac_match?(actual, op, value) when op in ["eq", "not_eq", "like", "not_like"] and is_binary(value) do
    wildcards? = op in ["like", "not_like"]

    case normalize_mac(value, wildcards?) do
      "" ->
        false

      target ->
        actual_norm = if is_nil(actual), do: nil, else: normalize_mac(actual, false)

        case op do
          "eq" -> actual_norm == target
          "not_eq" -> actual_norm != target
          "like" -> not is_nil(actual_norm) and like?(actual_norm, target, false)
          "not_like" -> is_nil(actual_norm) or not like?(actual_norm, target, false)
        end
    end
  end

  defp mac_match?(_actual, _op, _value), do: false

  defp normalize_mac(value, wildcards?) do
    value
    |> String.graphemes()
    |> Enum.filter(fn char -> Regex.match?(~r/^[0-9A-Fa-f]$/, char) or (wildcards? and char in ["%", "_"]) end)
    |> Enum.join()
    |> String.downcase()
  end

  defp integer_match?(actual, op, value) when op in ["eq", "not_eq"] and is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> op == "eq" == (parsed == actual)
      _ -> false
    end
  end

  defp integer_match?(_actual, _op, _value), do: false

  defp boolean_match?(actual, op, value) when op in ["eq", "not_eq"] and is_binary(value) do
    case String.downcase(value) do
      v when v in ["true", "1", "yes"] -> op == "eq" == (actual == true)
      v when v in ["false", "0", "no"] -> op == "eq" == (actual == false)
      _ -> false
    end
  end

  defp boolean_match?(_actual, _op, _value), do: false

  defp normalize_device(device, default_partition) when is_map(device) do
    raw_partition = string_field(device, :partition)
    partition = if is_nil(raw_partition), do: default_partition, else: String.downcase(raw_partition)
    type = string_field(device, :type)

    %{
      uid: string_field(device, :uid),
      hostname: string_field(device, :hostname),
      ip: string_field(device, :ip),
      mac: string_field(device, :mac),
      vendor_name: string_field(device, :vendor_name),
      model: string_field(device, :model),
      partition: partition,
      agent_id: string_field(device, :agent_id),
      gateway_id: string_field(device, :gateway_id),
      type: type,
      type_id: device_type_id(device, type),
      tags: normalize_tags_map(Map.get(device, :tags) || Map.get(device, "tags")),
      metadata: normalize_metadata_map(Map.get(device, :metadata) || Map.get(device, "metadata"))
    }
  end

  defp device_type_id(device, type) do
    case Map.get(device, :type_id) || Map.get(device, "type_id") do
      type_id when is_integer(type_id) -> type_id
      _ -> ManualDeviceCreator.parse_type_id(type)
    end
  end

  defp normalize_tags_map(tags) when is_map(tags) do
    Map.new(tags, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_tags_map(tags) when is_list(tags) do
    Enum.reduce(tags, %{}, fn tag, acc ->
      if is_binary(tag) do
        case String.split(tag, "=", parts: 2) do
          [k, v] -> Map.put(acc, String.trim(k), String.trim(v))
          [k] -> Map.put(acc, String.trim(k), nil)
        end
      else
        acc
      end
    end)
  end

  defp normalize_tags_map(_tags), do: %{}

  defp normalize_metadata_map(metadata) when is_map(metadata) do
    Map.new(metadata, fn {k, v} -> {to_string(k), v} end)
  end

  defp normalize_metadata_map(_metadata), do: %{}

  defp shared_tag_clauses([first | rest]) do
    common_tags =
      first.tags
      |> Enum.filter(fn {k, v} -> Regex.match?(@suggestable_tag_key, k) and suggestable_value?(v) end)
      |> Enum.filter(fn {k, v} -> Enum.all?(rest, &(Map.get(&1.tags, k) == v)) end)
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
    case devices |> Enum.map(fun) |> Enum.uniq() do
      [single] -> if suggestable_value?(single), do: single
      _ -> nil
    end
  end

  defp suggestable_value?(value) when is_binary(value) do
    value != "" and not String.contains?(value, "%") and not String.starts_with?(value, ["<", ">"])
  end

  defp suggestable_value?(_value), do: false

  defp maybe_append_clause(clauses, true, field, value) when is_binary(value) do
    clauses ++ ["#{field}:#{format_srql_value(value)}"]
  end

  defp maybe_append_clause(clauses, _condition, _field, _value), do: clauses

  defp maybe_append_partition_clause(clauses, devices, false) do
    case shared_value(devices, & &1.partition) do
      partition when is_binary(partition) and partition != "default" ->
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
        vendor = tag_string(device.tags, "vendor") || device.vendor_name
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

  defp tag_string(tags, key) do
    case Map.get(tags, key) do
      value when is_binary(value) -> value
      _ -> nil
    end
  end

  defp format_srql_value(value) do
    if Regex.match?(~r/^[A-Za-z0-9._-]+$/, value) do
      value
    else
      escaped = value |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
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
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end
end
