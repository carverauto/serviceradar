defmodule ServiceRadar.TelemetryWriter.StateOwners.Router do
  @moduledoc """
  Decodes, validates, deduplicates, lease-checks, and routes `STATE_V1`
  (`serviceradar.writer.v1.StateInput`) envelopes across all 18 core state
  families.

  Family atoms are the `ServiceRadar.TelemetryWriter.StateStreamSpec` subject
  tokens (`:bgp_routing_observation`, `:mtr_path_observation`, ...), so the
  router, the durable specs, and the Rust writer share one family definition.

    * **Commuting** families (`StateStreamSpec` mode `:shared`) share one durable.
    * **Block-leased** families (`StateStreamSpec` mode `:leased_block`) require a
      fenced block lease whose family and block match the envelope.
  """

  alias ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.BlockLease
  alias ServiceRadar.TelemetryWriter.StateOwners.EdgeLedgerOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.IdempotencyCache
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners, as: Owners
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.FencedMetrics
  alias ServiceRadar.TelemetryWriter.StateOwners.InventoryAndTelemetryOwners.Persist
  alias ServiceRadar.TelemetryWriter.StateOwners.PromotionAlertOwner
  alias ServiceRadar.TelemetryWriter.StateOwners.Router.Decoder
  alias ServiceRadar.TelemetryWriter.StateOwners.TrivyOwner
  alias ServiceRadar.TelemetryWriter.StateStreamSpec
  alias ServiceRadar.TelemetryWriter.TraceSummaryRefreshHandler

  @supported_contract_version 1
  @valid_blocks 0..127

  @commuting_families for {_, token, :shared, _, _} <- StateStreamSpec.families(),
                          do: String.to_atom(token)

  @block_leased_families for {_, token, :leased_block, _, _} <- StateStreamSpec.families(),
                             do: String.to_atom(token)

  @all_families @commuting_families ++ @block_leased_families

  @envelope_context_fields [
    :idempotency_key,
    :source_stream,
    :source_sequence,
    :source_subject,
    :received_at_ns
  ]

  @type family :: atom()

  @doc "All 18 supported `STATE_V1` families."
  @spec families() :: [family()]
  def families, do: @all_families

  @doc "The 12 commuting (shared durable) families."
  @spec commuting_families() :: [family()]
  def commuting_families, do: @commuting_families

  @doc "The 6 block-leased families requiring a fenced block lease per key."
  @spec block_leased_families() :: [family()]
  def block_leased_families, do: @block_leased_families

  @doc "Returns `{:ok, :commuting | :block_leased}` or `{:error, {:unknown_family, family}}`."
  @spec family_mode(atom() | integer() | String.t()) ::
          {:ok, :commuting | :block_leased} | {:error, term()}
  def family_mode(family) do
    case Decoder.normalize_family(family) do
      {:ok, f} when f in @commuting_families -> {:ok, :commuting}
      {:ok, f} when f in @block_leased_families -> {:ok, :block_leased}
      {:error, _} = err -> err
    end
  end

  @doc """
  Decodes a `StateInput` from either a map or protobuf wire bytes, including the
  oneof payload message.
  """
  @spec decode_state_input(binary() | map()) :: {:ok, map()} | {:error, term()}
  def decode_state_input(input), do: Decoder.decode(input)

  @doc """
  Decodes, validates, checks idempotency & block lease, and dispatches one
  `StateInput` envelope to its owning handler module.

  ## Options

    * `:idempotency_seen_fn` - `fn family, idempotency_key -> boolean() end`
    * `:idempotency_record_fn` - `fn family, idempotency_key -> :ok end`
    * `:lease` - lease map for block-leased families (`%{family:, block:, fencing_token:, holder_id:}`)
    * `:lease_lookup_fn` / `:current_lease` - forwarded to `BlockLease.verify/2`
    * `:handler_opts` - keyword options forwarded to the target owner handler
    * `:handlers` - optional map overriding handler funs by family atom

  Handlers receive `:envelope` (source stream, sequence, subject, received time,
  and block) in their options.
  """
  @spec route(binary() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def route(raw_input, opts \\ []) do
    with {:ok, envelope} <- decode_state_input(raw_input),
         {:ok, contract_version} <- validate_contract_version(envelope),
         {:ok, family} <- envelope |> get_field(:family) |> Decoder.normalize_family(),
         {:ok, idempotency_key} <- validate_idempotency_key(envelope),
         {:ok, block} <- validate_block(envelope),
         {:ok, mode} <- family_mode(family),
         {:ok, lease} <- maybe_verify_lease(mode, family, block, opts) do
      summary = %{
        family: family,
        mode: mode,
        contract_version: contract_version,
        idempotency_key: idempotency_key,
        block: block
      }

      seen_fn = Keyword.get(opts, :idempotency_seen_fn, &IdempotencyCache.seen?/2)

      if seen_fn.(family, idempotency_key) do
        {:ok, Map.put(summary, :status, :duplicate)}
      else
        apply_envelope(envelope, summary, lease, opts)
      end
    end
  end

  def route_edge_batch(bodies) do
    inputs = Enum.map(bodies, &edge_input/1)

    inputs
    |> Enum.chunk_while({[], MapSet.new()}, &chunk_edge/2, fn {batch, _} ->
      {:cont, Enum.reverse(batch), nil}
    end)
    |> Enum.flat_map(&commit_edges/1)
  end

  defp edge_input(body) do
    with {:ok, %{family: :edge_record_ledger, payload: payload} = env} <- decode_state_input(body),
         {:ok, _} <- validate_contract_version(env),
         {:ok, _} <- validate_idempotency_key(env),
         {:ok, _} <- validate_block(env) do
      Map.merge(payload, Map.take(env, @envelope_context_fields))
    else
      _ -> nil
    end
  end

  defp chunk_edge(input, {batch, keys}) do
    ids =
      case input do
        nil -> []
        p -> [{p.scope, p.event_id}, {p.scope, p.agent_id, p.spool_id, p.sequence}]
      end

    if Enum.any?(ids, &MapSet.member?(keys, &1)) do
      {:cont, Enum.reverse(batch), {[input], MapSet.new(ids)}}
    else
      {:cont, {[input | batch], Enum.reduce(ids, keys, &MapSet.put(&2, &1))}}
    end
  end

  defp commit_edges(inputs) do
    ordinary = Enum.reject(inputs, &(is_nil(&1) or &1.decoded_contract_type == "late_admission"))

    result = EdgeLedgerOwner.apply_batch(ordinary)

    Enum.map(inputs, fn
      nil ->
        false

      %{decoded_contract_type: "late_admission"} = p ->
        match?({:ok, _}, EdgeLedgerOwner.apply(p, envelope: p))

      p ->
        case result do
          {:ok, %{retained: retained}} -> not List.keymember?(retained, p, 0)
          _ -> false
        end
    end)
  end

  defp apply_envelope(envelope, summary, lease, opts) do
    record_fn = Keyword.get(opts, :idempotency_record_fn, &IdempotencyCache.record/2)
    payload = get_field(envelope, :payload) || %{}
    handler_opts = build_handler_opts(opts, envelope, summary.block, lease)

    with {:ok, outcome} <- dispatch(summary.family, payload, handler_opts, opts) do
      record_fn.(summary.family, summary.idempotency_key)
      {:ok, Map.merge(summary, %{status: :applied, result: outcome})}
    end
  end

  defp build_handler_opts(opts, envelope, block, lease) do
    context =
      @envelope_context_fields
      |> Map.new(fn key -> {key, get_field(envelope, key)} end)
      |> Map.put(:block, block)

    opts
    |> Keyword.get(:handler_opts, [])
    |> Keyword.put(:envelope, context)
    |> maybe_put_opt(:lease, lease)
    |> maybe_put_opt(:lease_lookup_fn, lease && Keyword.get(opts, :lease_lookup_fn))
    |> maybe_put_opt(:current_lease, lease && Keyword.get(opts, :current_lease))
  end

  def route_snmp_fact_batch(bodies, opts \\ []) when is_list(bodies) do
    seen_fn = Keyword.get(opts, :idempotency_seen_fn, &IdempotencyCache.seen?/2)
    record_fn = Keyword.get(opts, :idempotency_record_fn, &IdempotencyCache.record/2)
    handler_opts = Keyword.get(opts, :handler_opts, [])

    classified = Enum.map(bodies, &classify_snmp_fact_body(&1, seen_fn))

    valid_items =
      for {:ready, body, key, entries} <- classified, do: {body, key, entries}

    batch_entries = Enum.flat_map(valid_items, fn {_body, _key, entries} -> entries end)

    batch_ok =
      if batch_entries == [] do
        true
      else
        try do
          match?({:ok, _}, FencedMetrics.write_snmp_facts(batch_entries, handler_opts))
        rescue
          _ -> false
        end
      end

    if batch_ok do
      Enum.each(valid_items, fn {_body, key, _entries} ->
        record_fn.(:device_snmp_fact, key)
      end)

      Enum.map(classified, fn
        {:duplicate, _body} -> true
        {:ready, _body, _key, _entries} -> true
        {:error, _body} -> false
        {:fallback, body} -> match?({:ok, _}, route(body, opts))
      end)
    else
      Enum.map(classified, fn
        {:duplicate, _body} -> true
        {:error, _body} -> false
        {:ready, body, _key, _entries} -> match?({:ok, _}, route(body, opts))
        {:fallback, body} -> match?({:ok, _}, route(body, opts))
      end)
    end
  end

  defp classify_snmp_fact_body(body, seen_fn) do
    with {:ok, %{family: :device_snmp_fact, payload: payload} = env} <- decode_state_input(body),
         {:ok, _} <- validate_contract_version(env),
         {:ok, key} <- validate_idempotency_key(env),
         {:ok, _} <- validate_block(env) do
      if seen_fn.(:device_snmp_fact, key) do
        {:duplicate, body}
      else
        case Persist.snmp_fact_entries(payload) do
          {:ok, entries} -> {:ready, body, key, entries}
          {:error, _} -> {:error, body}
        end
      end
    else
      _ -> {:fallback, body}
    end
  end

  defp maybe_verify_lease(:commuting, _family, _block, _opts), do: {:ok, nil}

  defp maybe_verify_lease(:block_leased, family, block, opts) do
    case Keyword.get(opts, :lease) do
      lease when is_map(lease) ->
        with :ok <- match_lease_family(lease, family),
             :ok <- match_lease_block(lease, block) do
          verify_block =
            if get_field(lease, :family_wide) == true,
              do: get_field(lease, :block) || 0,
              else: block

          lease
          |> Map.merge(%{family: family, block: verify_block})
          |> BlockLease.verify(opts)
        end

      _ ->
        {:error, :missing_block_lease}
    end
  end

  defp match_lease_family(lease, family) do
    case get_field(lease, :family) do
      nil ->
        :ok

      lease_family ->
        case Decoder.normalize_family(lease_family) do
          {:ok, ^family} -> :ok
          _ -> {:error, {:lease_family_mismatch, %{lease: lease_family, envelope: family}}}
        end
    end
  end

  defp match_lease_block(lease, block) do
    case {get_field(lease, :family_wide), get_field(lease, :block)} do
      {true, lease_block} when lease_block in [nil, 0] and block in @valid_blocks -> :ok
      {_, nil} -> :ok
      {_, ^block} -> :ok
      {_, other} -> {:error, {:lease_block_mismatch, %{lease: other, envelope: block}}}
    end
  end

  defp dispatch(family, payload, handler_opts, opts) do
    handlers = Keyword.get(opts, :handlers, %{})

    case Map.fetch(handlers, family) do
      {:ok, fun} when is_function(fun, 2) -> normalize_result(fun.(payload, handler_opts))
      {:ok, fun} when is_function(fun, 1) -> normalize_result(fun.(payload))
      :error -> family |> default_dispatch(payload, handler_opts) |> normalize_result()
    end
  end

  defp normalize_result({:ok, _status, value}), do: {:ok, value}
  defp normalize_result({:ok, _} = ok), do: ok
  defp normalize_result({:error, _} = err), do: err
  defp normalize_result(:ok), do: {:ok, :ok}

  defp default_dispatch(:service_catalog, p, o), do: Owners.service_catalog(p, o)
  defp default_dispatch(:promotion_alert, p, o), do: PromotionAlertOwner.apply(p, o)
  defp default_dispatch(:device_snmp_fact, p, o), do: Owners.device_snmp_fact(p, o)

  defp default_dispatch(:interface_host_observation, p, o),
    do: Owners.interface_host_observation(p, o)

  defp default_dispatch(:trace_summary_refresh, p, o),
    do: TraceSummaryRefreshHandler.handle_batch([p], o)

  defp default_dispatch(:netflow_interface_cache, p, o), do: Owners.netflow_interface_cache(p, o)
  defp default_dispatch(:bgp_routing_observation, p, o), do: Owners.bgp_routing(p, o)
  defp default_dispatch(:mtr_path_observation, p, o), do: Owners.mtr_path(p, o)
  defp default_dispatch(:adhoc_scan_result, p, o), do: Owners.adhoc_scan(p, o)
  defp default_dispatch(:exposure_delivery, p, o), do: Owners.exposure_delivery(p, o)
  defp default_dispatch(:trivy_report, p, o), do: TrivyOwner.apply(p, o)
  defp default_dispatch(:k8s_node_snapshot, p, o), do: Owners.k8s_node_snapshot(p, o)
  defp default_dispatch(:k8s_public_endpoints, p, o), do: Owners.k8s_public_endpoints(p, o)
  defp default_dispatch(:bmp_router_state, p, o), do: Owners.bmp_router_state(p, o)
  defp default_dispatch(:bmp_peer_session, p, o), do: Owners.bmp_peer_session(p, o)
  defp default_dispatch(:analytics_prediction, p, o), do: AnalyticsOwner.apply_prediction(p, o)
  defp default_dispatch(:analytics_inventory, p, o), do: AnalyticsOwner.apply_inventory(p, o)

  defp default_dispatch(:edge_record_ledger, p, o),
    do: EdgeLedgerOwner.apply(Map.merge(p, o[:envelope]), o)

  defp validate_contract_version(envelope) do
    case get_field(envelope, :contract_version) do
      @supported_contract_version -> {:ok, @supported_contract_version}
      other -> {:error, {:unsupported_contract_version, other}}
    end
  end

  defp validate_idempotency_key(envelope) do
    case get_field(envelope, :idempotency_key) do
      key when is_binary(key) ->
        case String.trim(key) do
          "" -> {:error, :missing_idempotency_key}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_idempotency_key}
    end
  end

  defp validate_block(envelope) do
    case get_field(envelope, :block) do
      nil -> {:ok, 0}
      block when block in @valid_blocks -> {:ok, block}
      other -> {:error, {:invalid_block, other}}
    end
  end

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
