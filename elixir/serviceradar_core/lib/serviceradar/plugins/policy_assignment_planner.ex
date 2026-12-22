defmodule ServiceRadar.Plugins.PolicyAssignmentPlanner do
  @moduledoc """
  Plans desired plugin assignments from policy-resolved input rows.

  This module does not persist assignments. It deterministically produces
  assignment specs keyed by policy/agent/chunk so a reconciler can upsert and
  disable stale rows.

  Pass `single_assignment: true` for a policy whose plugin does the same work
  regardless of which targets resolved -- an inventory sync against one API
  endpoint named by the policy itself, rather than a poll of each target.
  Chunking such a policy does not divide its work: `assignment_key/3` includes
  `chunk_index`, so every chunk becomes a separate assignment and the plugin
  runs the same whole-instance job once per chunk. The option collapses the
  plan to exactly one un-chunked assignment per agent.
  """

  alias ServiceRadar.Plugins.MapUtils
  alias ServiceRadar.Plugins.PluginInputPayloadBuilder
  alias ServiceRadar.Plugins.PluginInputs
  alias ServiceRadar.Plugins.ValueUtils

  @type policy_config :: %{
          required(:policy_id) => String.t(),
          required(:policy_version) => pos_integer(),
          required(:plugin_package_id) => String.t(),
          optional(:params_template) => map(),
          optional(:enabled) => boolean(),
          optional(:interval_seconds) => pos_integer(),
          optional(:timeout_seconds) => pos_integer()
        }

  @spec plan(policy_config(), [map()], keyword()) ::
          {:ok, %{assignments: [map()], summary: map()}} | {:error, [String.t()]}
  def plan(policy, resolved_inputs, opts \\ [])

  def plan(policy, resolved_inputs, opts) when is_map(policy) and is_list(resolved_inputs) do
    with {:ok, normalized_policy} <- normalize_policy(policy),
         target_agent_uid = Keyword.get(opts, :target_agent_uid),
         grouped =
           group_rows_by_agent(
             resolved_inputs,
             target_agent_uid,
             Keyword.get(opts, :restrict_agent_uid),
             sharding_pool(resolved_inputs, target_agent_uid, opts)
           ),
         {:ok, assignments} <- build_assignments(normalized_policy, grouped, opts) do
      summary = %{
        matched_rows: grouped.total_rows,
        agents: map_size(grouped.by_agent),
        generated_assignments: length(assignments)
      }

      {:ok, %{assignments: assignments, summary: summary}}
    end
  end

  def plan(_policy, _resolved_inputs, _opts),
    do: {:error, ["policy must be an object and resolved inputs must be a list"]}

  @doc """
  Returns the flattened rows owned by `agent_id` after applying the same
  ownership and sharding rules as `plan/3`.
  """
  @spec rows_for_agent([map()], String.t(), keyword()) :: [map()]
  def rows_for_agent(resolved_inputs, agent_id, opts \\ [])
      when is_list(resolved_inputs) and is_binary(agent_id) do
    target_agent_uid = Keyword.get(opts, :target_agent_uid)
    restrict_agent_uid = Keyword.get(opts, :restrict_agent_uid)
    sharding = sharding_pool(resolved_inputs, target_agent_uid, opts)

    resolved_inputs
    |> group_rows_by_agent(target_agent_uid, restrict_agent_uid, sharding)
    |> Map.get(:by_agent, %{})
    |> Map.get(agent_id, [])
    |> Enum.flat_map(&(ValueUtils.list_value(&1, [:rows, "rows"]) || []))
  end

  @doc """
  Returns the native owners of the resolved rows before `plan/3` applies
  agent overrides, sharding or recovery filters.
  """
  @spec resolved_agent_uids([map()]) :: MapSet.t(String.t())
  def resolved_agent_uids(resolved_inputs) when is_list(resolved_inputs) do
    for input <- resolved_inputs,
        row <- ValueUtils.list_value(input, [:rows, "rows"]) || [],
        is_map(row),
        agent_uid = agent_id_for_row(row),
        is_binary(agent_uid) and agent_uid != "",
        into: MapSet.new(),
        do: agent_uid
  end

  # A credential rule supplies its in-scope agent pool and every row is sharded
  # across it. An ordinary paginated target policy has no such scope: only rows
  # without native ownership are sharded, and only across the agents that
  # already natively own rows of the same policy, so ownership never widens
  # beyond `resolved_agent_uids/1`.
  defp sharding_pool(resolved_inputs, target_agent_uid, opts) do
    case normalize_eligible_agents(Keyword.get(opts, :eligible_agents)) do
      [_ | _] = agents ->
        {:all, agents}

      [] ->
        if paginated_targets?(opts) and blank?(target_agent_uid) do
          {:unowned,
           resolved_inputs
           |> resolved_agent_uids()
           |> MapSet.to_list()
           |> normalize_eligible_agents()}
        else
          :none
        end
    end
  end

  defp blank?(value), do: not (is_binary(value) and value != "")

  defp paginated_targets?(opts), do: Keyword.get(opts, :paginated_targets, false) == true

  # Paginated delivery needs the receiving agent's runtime to serve
  # `get_target_page`. `:paginated_agent?` reports that per agent; an agent
  # without it keeps legacy inline chunks even when the package opted in.
  defp agent_paginated_targets?(agent_id, opts) do
    checker = Keyword.get(opts, :paginated_agent?)

    cond do
      not paginated_targets?(opts) -> {:ok, false}
      is_function(checker, 1) -> checker.(agent_id)
      true -> {:ok, true}
    end
  end

  defp build_assignments(policy, grouped, opts) do
    generated_at = Keyword.get(opts, :generated_at, DateTime.to_iso8601(DateTime.utc_now()))
    hard_limit_bytes = Keyword.get(opts, :hard_limit_bytes)
    single_assignment? = Keyword.get(opts, :single_assignment, false)

    grouped.by_agent
    |> Enum.sort_by(fn {agent_id, _} -> agent_id end)
    |> Enum.reduce_while({:ok, []}, fn {agent_id, inputs_for_agent}, {:ok, acc} ->
      case agent_paginated_targets?(agent_id, opts) do
        {:ok, paginated_targets?} ->
          chunk_size =
            if paginated_targets?,
              do:
                Keyword.get(opts, :paginated_chunk_size) ||
                  PluginInputs.paginated_default_chunk_size(),
              else: Keyword.get(opts, :chunk_size) || 100

          builder_opts =
            maybe_put(
              [
                chunk_size: chunk_size,
                single_chunk: single_assignment?,
                paginated_targets: paginated_targets?
              ],
              :hard_limit_bytes,
              hard_limit_bytes
            )

          build_agent_assignments(
            policy,
            agent_id,
            inputs_for_agent,
            generated_at,
            builder_opts,
            acc
          )

        {:error, reason} ->
          {:halt, {:error, reason}}
      end
    end)
  end

  defp build_agent_assignments(
         policy,
         agent_id,
         inputs_for_agent,
         generated_at,
         builder_opts,
         acc
       ) do
    base_payload = %{
      "policy_id" => policy.policy_id,
      "policy_version" => policy.policy_version,
      "agent_id" => agent_id,
      "generated_at" => generated_at,
      "template" => policy.params_template
    }

    case PluginInputPayloadBuilder.build_payloads(base_payload, inputs_for_agent, builder_opts) do
      {:ok, payloads} ->
        assignment_specs =
          Enum.map(payloads, &assignment_spec(policy, agent_id, &1))

        {:cont, {:ok, acc ++ assignment_specs}}

      {:error, errors} ->
        {:halt, {:error, errors}}
    end
  end

  defp normalize_policy(policy) do
    with {:ok, policy_id} <- required_string(policy, [:policy_id, "policy_id"], "policy_id"),
         {:ok, policy_version} <-
           required_positive_int(policy, [:policy_version, "policy_version"], "policy_version"),
         {:ok, plugin_package_id} <-
           required_string(policy, [:plugin_package_id, "plugin_package_id"], "plugin_package_id") do
      {:ok,
       %{
         policy_id: policy_id,
         policy_version: policy_version,
         plugin_package_id: plugin_package_id,
         params_template:
           ValueUtils.map_value(policy, [:params_template, "params_template"]) || %{},
         enabled: ValueUtils.bool_value(policy, [:enabled, "enabled"], true),
         interval_seconds:
           ValueUtils.int_value(policy, [:interval_seconds, "interval_seconds"], 60),
         timeout_seconds: ValueUtils.int_value(policy, [:timeout_seconds, "timeout_seconds"], 10)
       }}
    end
  end

  # `target_agent_uid` is an intentional ownership override used by credential
  # rules: every resolved target is delivered to the credential rule's edge
  # agent. It must not be reused by a recovery flow for a generic target
  # policy, because doing so could retarget another agent's rows.
  #
  # `restrict_agent_uid` is the recovery-safe counterpart. It retains only
  # rows whose *native* agent ownership matches the requested agent and never
  # rewrites that ownership.
  defp group_rows_by_agent(resolved_inputs, target_agent_uid, restrict_agent_uid, sharding) do
    Enum.reduce(resolved_inputs, %{by_agent: %{}, total_rows: 0}, fn input, acc ->
      name = ValueUtils.string_value(input, [:name, "name"])
      entity = ValueUtils.string_value(input, [:entity, "entity"]) || "unknown"
      query = ValueUtils.string_value(input, [:query, "query"]) || ""
      rows = ValueUtils.list_value(input, [:rows, "rows"]) || []

      Enum.reduce(rows, acc, fn row, input_acc ->
        accumulate_agent_row(
          input_acc,
          name,
          entity,
          query,
          MapUtils.stringify_keys(row),
          target_agent_uid,
          restrict_agent_uid,
          sharding
        )
      end)
    end)
  end

  defp accumulate_agent_row(
         acc,
         name,
         entity,
         query,
         row,
         target_agent_uid,
         restrict_agent_uid,
         sharding
       ) do
    {resolved_agent_id, ownership_agent_id} =
      resolve_row_agent(row, target_agent_uid, sharding)

    case resolved_agent_id do
      nil ->
        acc

      agent_id ->
        if restricts_other_agent?(restrict_agent_uid, ownership_agent_id) do
          acc
        else
          item =
            acc.by_agent
            |> Map.get(agent_id, [])
            |> ensure_input(name, entity, query, row)

          %{
            by_agent: Map.put(acc.by_agent, agent_id, item),
            total_rows: acc.total_rows + 1
          }
        end
    end
  end

  defp resolve_row_agent(row, target_agent_uid, sharding) do
    native_agent_id = agent_id_for_row(row)

    cond do
      not blank?(target_agent_uid) ->
        {target_agent_uid, native_agent_id}

      match?({:all, _}, sharding) ->
        sharded_agent_id = shard_agent_for_row(row, elem(sharding, 1))
        {sharded_agent_id, sharded_agent_id}

      blank?(native_agent_id) and match?({:unowned, [_ | _]}, sharding) ->
        sharded_agent_id = shard_agent_for_row(row, elem(sharding, 1))
        {sharded_agent_id, sharded_agent_id}

      true ->
        {native_agent_id, native_agent_id}
    end
  end

  defp assignment_spec(policy, agent_id, payload) do
    input = hd(payload["inputs"])
    key = assignment_key(policy.policy_id, agent_id, input)

    metadata =
      maybe_put_paginated_assignment_metadata(
        %{
          "source" => "policy",
          "policy_id" => policy.policy_id,
          "input_name" => input["name"],
          "input_entity" => input["entity"],
          "chunk_index" => input["chunk_index"],
          "chunk_total" => input["chunk_total"],
          "chunk_hash" => input["chunk_hash"]
        },
        input
      )

    %{
      assignment_key: key,
      agent_uid: agent_id,
      plugin_package_id: policy.plugin_package_id,
      enabled: policy.enabled,
      interval_seconds: policy.interval_seconds,
      timeout_seconds: policy.timeout_seconds,
      params: payload,
      metadata: metadata
    }
  end

  defp maybe_put_paginated_assignment_metadata(metadata, %{"delivery" => "paginated"} = input) do
    item_count = Map.get(input, "item_count") || length(Map.get(input, "items") || [])

    metadata
    |> Map.put("target_delivery", "paginated")
    |> Map.put("item_count", item_count)
  end

  defp maybe_put_paginated_assignment_metadata(metadata, _input), do: metadata

  # Deterministic recording/site agent-affinity sharding:
  # 1. Explicit recording/relay agent ownership on the target row
  # 2. Longest-prefix CIDR match against an eligible agent's recording subnets
  # 3. Site/zone affinity ((site, zone), then zone, then site)
  # 4. Native row agent_uid/agent_id when present in the eligible pool
  # 5. Rendezvous (HRW) consistent hashing across eligible candidates so
  #    reconciles stay stable and adding/removing an agent moves minimal targets.
  defp shard_agent_for_row(row, eligible_agents) do
    candidates =
      explicit_recording_agent_candidates(row, eligible_agents) ||
        recording_subnet_candidates(row, eligible_agents) ||
        site_zone_candidates(row, eligible_agents) ||
        native_agent_candidates(row, eligible_agents) ||
        eligible_agents

    select_consistent_agent(row, candidates)
  end

  defp explicit_recording_agent_candidates(row, eligible_agents) do
    recording_uid =
      row_nested_string(row, [
        "recording_agent_uid",
        "recording_agent_id",
        "relay_agent_uid",
        "relay_agent_id"
      ])

    if is_binary(recording_uid) and recording_uid != "" do
      case Enum.filter(eligible_agents, &(&1.uid == recording_uid)) do
        [] -> nil
        matched -> matched
      end
    end
  end

  defp recording_subnet_candidates(row, eligible_agents) do
    with ip when is_binary(ip) <- ValueUtils.string_value(row, ["ip", "device_ip"]),
         {:ok, addr} <- parse_ip_address(ip) do
      matches =
        for agent <- eligible_agents,
            prefix_len = best_matching_prefix_len(addr, agent.recording_subnets),
            not is_nil(prefix_len) do
          {prefix_len, agent}
        end

      case matches do
        [] ->
          nil

        _ ->
          max_prefix = matches |> Enum.map(&elem(&1, 0)) |> Enum.max()

          matches
          |> Enum.filter(fn {prefix_len, _agent} -> prefix_len == max_prefix end)
          |> Enum.map(&elem(&1, 1))
      end
    else
      _ -> nil
    end
  end

  defp site_zone_candidates(row, eligible_agents) do
    site = normalize_affinity_tag(row_nested_string(row, ["site"]))
    zone = normalize_affinity_tag(row_nested_string(row, ["zone"]))

    exact =
      if site && zone do
        Enum.filter(eligible_agents, &(site in &1.sites and zone in &1.zones))
      else
        []
      end

    by_zone =
      if exact == [] and zone do
        Enum.filter(eligible_agents, &(zone in &1.zones))
      else
        []
      end

    by_site =
      if exact == [] and by_zone == [] and site do
        Enum.filter(eligible_agents, &(site in &1.sites))
      else
        []
      end

    cond do
      exact != [] -> exact
      by_zone != [] -> by_zone
      by_site != [] -> by_site
      true -> nil
    end
  end

  defp native_agent_candidates(row, eligible_agents) do
    case agent_id_for_row(row) do
      uid when is_binary(uid) and uid != "" ->
        case Enum.filter(eligible_agents, &(&1.uid == uid)) do
          [] -> nil
          matched -> matched
        end

      _ ->
        nil
    end
  end

  defp select_consistent_agent(_row, [only]), do: only.uid

  defp select_consistent_agent(row, candidates) do
    key = row_shard_key(row)

    candidates
    |> Enum.max_by(fn agent ->
      {:crypto.hash(:sha256, "shard:v1:" <> key <> <<0>> <> agent.uid), agent.uid}
    end)
    |> Map.fetch!(:uid)
  end

  defp row_shard_key(row) do
    cond do
      uid =
          ValueUtils.string_value(row, [
            "uid",
            "device_uid",
            "id",
            "interface_uid",
            "if_uid"
          ]) ->
        "uid:" <> uid

      ip = ValueUtils.string_value(row, ["ip", "device_ip"]) ->
        "ip:" <> ip

      true ->
        row
        |> :erlang.term_to_binary([:deterministic])
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
    end
  end

  defp normalize_eligible_agents(agents) when is_list(agents) do
    agents
    |> Enum.map(&normalize_eligible_agent/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.uid)
    |> Enum.sort_by(& &1.uid)
  end

  defp normalize_eligible_agents(_), do: []

  defp normalize_eligible_agent(uid) when is_binary(uid) do
    case String.trim(uid) do
      "" -> nil
      trimmed -> %{uid: trimmed, sites: [], zones: [], recording_subnets: []}
    end
  end

  defp normalize_eligible_agent(agent) when is_map(agent) do
    agent_map =
      if is_struct(agent) do
        agent |> Map.from_struct() |> MapUtils.stringify_keys()
      else
        MapUtils.stringify_keys(agent)
      end

    metadata = MapUtils.stringify_keys_or_empty(Map.get(agent_map, "metadata"))

    uid =
      ValueUtils.string_value(agent_map, ["uid", "agent_uid", "agent_id"]) ||
        ValueUtils.string_value(metadata, ["uid", "agent_uid", "agent_id"])

    if is_binary(uid) and uid != "" do
      %{
        uid: uid,
        sites: collect_affinity_tags(agent_map, metadata, ["site", "sites"]),
        zones: collect_affinity_tags(agent_map, metadata, ["zone", "zones"]),
        recording_subnets:
          collect_cidrs(agent_map, metadata, [
            "recording_subnets",
            "recording_cidrs"
          ])
      }
    end
  end

  defp normalize_eligible_agent(_), do: nil

  defp collect_affinity_tags(agent, metadata, keys) do
    keys
    |> Enum.flat_map(fn key ->
      raw_tag_values(Map.get(agent, key)) ++ raw_tag_values(Map.get(metadata, key))
    end)
    |> Enum.map(&normalize_affinity_tag/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp raw_tag_values(value) when is_binary(value), do: [value]
  defp raw_tag_values(values) when is_list(values), do: values
  defp raw_tag_values(_), do: []

  defp normalize_affinity_tag(value) when is_binary(value) do
    case value |> String.trim() |> String.downcase() do
      "" -> nil
      normalized -> normalized
    end
  end

  defp normalize_affinity_tag(_), do: nil

  defp collect_cidrs(agent, metadata, keys) do
    keys
    |> Enum.flat_map(fn key ->
      raw_tag_values(Map.get(agent, key)) ++ raw_tag_values(Map.get(metadata, key))
    end)
    |> Enum.map(&parse_cidr/1)
    |> Enum.reject(&is_nil/1)
  end

  defp parse_cidr(value) when is_binary(value) do
    case String.split(String.trim(value), "/", parts: 2) do
      [ip_str, prefix_str] ->
        with {:ok, addr} <- parse_ip_address(ip_str),
             {prefix_len, ""} <- Integer.parse(prefix_str),
             max_bits = ip_bit_size(addr),
             true <- prefix_len >= 0 and prefix_len <= max_bits do
          {addr, prefix_len, ip_to_int(addr)}
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp parse_cidr(_), do: nil

  defp parse_ip_address(ip_str) when is_binary(ip_str) do
    ip_str
    |> String.trim()
    |> String.to_charlist()
    |> :inet.parse_address()
  end

  defp parse_ip_address(_), do: {:error, :einval}

  defp best_matching_prefix_len(_addr, []), do: nil

  defp best_matching_prefix_len(addr, cidrs) do
    addr_bits = ip_bit_size(addr)
    addr_int = ip_to_int(addr)

    cidrs
    |> Enum.filter(fn {cidr_addr, prefix_len, cidr_int} ->
      ip_bit_size(cidr_addr) == addr_bits and
        cidr_contains?(addr_int, cidr_int, addr_bits, prefix_len)
    end)
    |> Enum.map(&elem(&1, 1))
    |> case do
      [] -> nil
      prefix_lens -> Enum.max(prefix_lens)
    end
  end

  defp cidr_contains?(_addr_int, _cidr_int, _total_bits, 0), do: true

  defp cidr_contains?(addr_int, cidr_int, total_bits, prefix_len) do
    shift = total_bits - prefix_len
    Bitwise.bsr(addr_int, shift) == Bitwise.bsr(cidr_int, shift)
  end

  defp ip_bit_size({_, _, _, _}), do: 32
  defp ip_bit_size({_, _, _, _, _, _, _, _}), do: 128

  defp ip_to_int({a, b, c, d}) do
    Bitwise.bsl(a, 24) + Bitwise.bsl(b, 16) + Bitwise.bsl(c, 8) + d
  end

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    Bitwise.bsl(a, 112) + Bitwise.bsl(b, 96) + Bitwise.bsl(c, 80) + Bitwise.bsl(d, 64) +
      Bitwise.bsl(e, 48) + Bitwise.bsl(f, 32) + Bitwise.bsl(g, 16) + h
  end

  defp row_nested_string(row, keys) do
    metadata = Map.get(row, "metadata") || %{}
    labels = Map.get(row, "labels") || Map.get(row, "tags") || %{}

    ValueUtils.string_value(row, keys) ||
      ValueUtils.string_value(metadata, keys) ||
      ValueUtils.string_value(labels, keys)
  end

  defp ensure_input(existing_inputs, name, entity, query, row) do
    case Enum.find_index(existing_inputs, &(&1.name == name)) do
      nil ->
        existing_inputs ++ [%{name: name, entity: entity, query: query, rows: [row]}]

      index ->
        List.update_at(existing_inputs, index, fn input ->
          %{input | rows: input.rows ++ [row]}
        end)
    end
  end

  defp agent_id_for_row(row) do
    ValueUtils.string_value(row, [:agent_uid, "agent_uid", :agent_id, "agent_id"])
  end

  defp restricts_other_agent?(nil, _native_agent_id), do: false
  defp restricts_other_agent?("", _native_agent_id), do: false

  defp restricts_other_agent?(restrict_agent_uid, native_agent_id)
       when is_binary(restrict_agent_uid) do
    native_agent_id != restrict_agent_uid
  end

  defp restricts_other_agent?(_restrict_agent_uid, _native_agent_id), do: true

  defp assignment_key(policy_id, agent_id, input) do
    payload =
      %{
        policy_id: policy_id,
        agent_id: agent_id,
        input_name: input["name"],
        chunk_index: input["chunk_index"]
      }
      |> :erlang.term_to_binary()
      |> then(&:crypto.hash(:sha256, &1))

    Base.encode16(payload, case: :lower)
  end

  defp maybe_put(list, _key, nil), do: list
  defp maybe_put(list, key, value), do: Keyword.put(list, key, value)

  defp required_string(map, keys, label) do
    case ValueUtils.string_value(map, keys) do
      nil -> {:error, ["missing required policy field: #{label}"]}
      "" -> {:error, ["missing required policy field: #{label}"]}
      value -> {:ok, value}
    end
  end

  defp required_positive_int(map, keys, label) do
    case ValueUtils.int_value(map, keys, nil) do
      value when is_integer(value) and value > 0 ->
        {:ok, value}

      _ ->
        {:error, ["missing or invalid required policy field: #{label}"]}
    end
  end
end
