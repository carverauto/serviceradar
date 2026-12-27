defmodule ServiceRadar.Observability.MtrAutomationDispatcher do
  @moduledoc """
  Shared dispatch orchestration for automated MTR baseline and incident runs.
  """

  import Ash.Expr

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.AgentCommandBus
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Observability.MtrDispatchWindow
  alias ServiceRadar.Observability.MtrPolicy
  alias ServiceRadar.Observability.MtrVantageSelector
  alias ServiceRadar.Observability.SRQLRunner
  alias ServiceRadar.Repo
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLQuery

  require Ash.Query
  require Logger

  # Target selection is uncapped by default: a profile that declares a scope is
  # asking for every device in that scope, and the dashboards consuming these
  # targets do not paginate. A selector `limit` is therefore an OPTIONAL operator
  # ceiling, and its absence means "all matches" rather than a built-in cap.
  #
  # A default cap here is actively harmful rather than merely conservative: it
  # silently shrinks a profile's coverage to the first N matches with nothing
  # logged and nothing in the UI to indicate truncation, so the profile looks
  # healthy while most of its scope is never traced.
  @target_page_size 500

  # Keyset page size for the managed-device enforcement stream. Any single page is
  # the wrong tool here regardless of size: Ash clamps a requested page to the
  # action's `max_page_size` silently and then reports the short page as complete.
  # See enforce_managed_baseline_targets/1, which streams for that reason.
  @managed_enforcement_batch_size 250

  @type target_ctx :: %{
          optional(:target) => String.t(),
          optional(:target_ip) => String.t(),
          optional(:target_device_uid) => String.t(),
          optional(:partition_id) => String.t(),
          optional(:gateway_id) => String.t(),
          optional(:target_key) => String.t()
        }

  # Link-local addresses (IPv4 169.254.0.0/16, IPv6 fe80::/10) are dropped from
  # every automatically selected target set. A link-local address is only
  # meaningful on one link and, for IPv6, only together with an interface zone
  # that inventory never records; it is not a routed path, so a trace to it
  # carries no path information, and a TCP probe to a zone-less IPv6 link-local
  # address cannot even open its socket. Dropping them here, before any operator
  # ceiling is applied, keeps a profile's target count and failure count about
  # addresses that can actually be traced.

  @doc """
  Resolves a policy's `target_selector` into the targets an automated baseline
  run traces, returning them with the number of link-local addresses dropped.

  Both resolution paths (an SRQL `srql_query`, or the managed-device read) apply
  the same link-local exclusion before any selector `limit`.
  """
  @spec baseline_target_selection(map()) :: {[target_ctx()], non_neg_integer()}
  def baseline_target_selection(policy) when is_map(policy) do
    actor = SystemActor.system(:mtr_automation)
    selector = Map.get(policy, :target_selector, %{}) || %{}
    limit = normalize_target_limit(selector_int(selector, "limit", nil))
    ips = selector_list(selector, "ips")
    device_uids = selector_list(selector, "device_uids")
    srql_query = selector_string(selector, "srql_query")

    if is_binary(srql_query) and srql_query != "" do
      baseline_targets_from_srql(srql_query, limit)
    else
      Device
      |> Ash.Query.for_read(:read, %{include_deleted: false})
      |> Ash.Query.filter(expr(is_managed == true and not is_nil(ip)))
      |> maybe_filter_uids(device_uids)
      |> maybe_filter_ips(ips)
      |> read_baseline_devices(limit, actor)
    end
  end

  # Streams rather than reading one page, and applies any ceiling to the stream
  # instead of pushing it into the query.
  #
  # Uncapped (`limit` nil): a bare `Ash.read/2` would reimpose the action's page
  # size as the very cap this path exists to remove, and Ash clamps it silently
  # while reporting the short page as complete. `Ash.stream!/2` opts out of that
  # clamp and pages internally, so there is no ceiling other than the scope.
  #
  # Capped: `Ash.Query.limit/2` is clamped to the action's `max_page_size` exactly
  # as a requested page is, so an operator ceiling above that produced a short
  # target set which reported itself complete: the profile traced the cap while
  # the UI showed the larger number. Taking from the stream honours whatever
  # ceiling the operator sets, and the stream stays paged underneath.
  defp read_baseline_devices(query, limit, actor) do
    query
    |> Ash.stream!(actor: actor, batch_size: page_size_for(limit, []))
    |> Stream.map(&device_to_target_ctx/1)
    |> take_traceable(limit)
  rescue
    error ->
      Logger.warning("MTR baseline target query failed", reason: Exception.message(error))
      {[], 0}
  end

  # Consumes `targets` until `limit` traceable targets are kept (or the input is
  # exhausted when `limit` is nil), counting the link-local ones it drops. Halting
  # at the ceiling keeps the underlying stream lazy, as `Enum.take/2` did.
  #
  # Public (but undocumented) so the managed-device path's exclusion and ceiling
  # can be tested without the Ash read that feeds it.
  @doc false
  @spec take_traceable(Enumerable.t(), pos_integer() | nil) ::
          {[target_ctx()], non_neg_integer()}
  def take_traceable(targets, limit) do
    {kept, _kept_count, skipped} =
      Enum.reduce_while(targets, {[], 0, 0}, fn target, {kept, kept_count, skipped} ->
        cond do
          not traceable_target?(target) ->
            {:cont, {kept, kept_count, skipped + 1}}

          is_integer(limit) and kept_count + 1 >= limit ->
            {:halt, {[target | kept], kept_count + 1, skipped}}

          true ->
            {:cont, {[target | kept], kept_count + 1, skipped}}
        end
      end)

    {Enum.reverse(kept), skipped}
  end

  @doc """
  Whether an automatically selected target can be traced.

  A target whose address is link-local (IPv4 169.254.0.0/16, IPv6 fe80::/10,
  including the IPv4-mapped form) is not a routed path target and is excluded
  from automated selection. A hostname or other non-literal target is kept.
  """
  @spec traceable_target?(target_ctx()) :: boolean()
  def traceable_target?(target_ctx) when is_map(target_ctx) do
    addresses = [Map.get(target_ctx, :target_ip), Map.get(target_ctx, :target)]
    not Enum.any?(addresses, &link_local_address?/1)
  end

  # Any zone suffix ("fe80::1%eth0") names an interface on the host that recorded
  # the address, not on the agent that would trace it, so it is stripped before
  # classifying rather than treated as making the address traceable.
  defp link_local_address?(value) when is_binary(value) do
    [address | _zone] = value |> String.trim() |> String.split("%", parts: 2)

    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} -> link_local_ip?(ip)
      {:error, _} -> false
    end
  end

  defp link_local_address?(_value), do: false

  defp link_local_ip?({169, 254, _, _}), do: true
  defp link_local_ip?({first, _, _, _, _, _, _, _}) when first in 0xFE80..0xFEBF, do: true
  # ::ffff:169.254.x.x -- 0xA9FE is 169.254 in the mapped address's high word.
  defp link_local_ip?({0, 0, 0, 0, 0, 0xFFFF, 0xA9FE, _}), do: true
  defp link_local_ip?(_ip), do: false

  @spec target_contexts_from_srql(String.t(), pos_integer() | nil, keyword()) ::
          {:ok, [target_ctx()]} | {:error, term()}
  def target_contexts_from_srql(srql_query, limit, opts \\ [])
      when is_binary(srql_query) and is_list(opts) and
             (is_nil(limit) or (is_integer(limit) and limit > 0)) do
    case srql_target_selection(srql_query, limit, opts) do
      {:ok, targets, skipped} ->
        log_link_local_skips(skipped, srql_query)
        {:ok, targets}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp srql_target_selection(srql_query, limit, opts) do
    with {:ok, query_limit} <- explicit_query_limit(srql_query) do
      limit = min_target_limit(limit, query_limit)
      query = normalize_srql_target_query(srql_query, page_size_for(limit, opts))
      collect_target_contexts(query, 0, limit, nil, [], MapSet.new(), MapSet.new(), opts)
    end
  end

  defp explicit_query_limit(srql_query) do
    query = srql_query |> String.trim() |> normalize_srql_entity_prefix()

    with {:ok, ast} <- SRQLAst.parse(query) do
      {:ok, normalize_target_limit(ast["limit"])}
    end
  end

  defp min_target_limit(nil, query_limit), do: query_limit
  defp min_target_limit(limit, nil), do: limit
  defp min_target_limit(limit, query_limit), do: min(limit, query_limit)

  defp log_link_local_skips(0, _srql_query), do: :ok

  defp log_link_local_skips(skipped, srql_query) do
    Logger.info(
      "MTR target selection skipped #{skipped} link-local target(s); " <>
        "link-local addresses are not routable path targets",
      query: srql_query
    )
  end

  # A stored zero or negative ceiling is treated as no ceiling, so a legacy or
  # hand-edited selector cannot silently select nothing.
  defp normalize_target_limit(limit) when is_integer(limit) and limit > 0, do: limit
  defp normalize_target_limit(_), do: nil

  # Page size is independent of the optional ceiling: `nil` means walk every page
  # the cursor offers, it does not mean "ask for everything in one page". A
  # ceiling below one page shrinks the request so the last page is not oversized.
  defp page_size_for(limit, opts) do
    page_size = Keyword.get(opts, :page_size, @target_page_size)

    if is_integer(limit) and limit > 0 do
      min(limit, page_size)
    else
      page_size
    end
  end

  defp baseline_targets_from_srql(srql_query, limit) do
    case srql_target_selection(srql_query, limit, []) do
      {:ok, targets, skipped} ->
        {targets, skipped}

      {:error, reason} ->
        Logger.warning("MTR baseline SRQL query failed",
          query: srql_query,
          reason: inspect(reason)
        )

        {[], 0}
    end
  end

  defp collect_target_contexts(
         query,
         skipped,
         limit,
         cursor,
         acc,
         seen_targets,
         seen_cursors,
         opts
       ) do
    page_opts =
      opts
      |> Keyword.put(:limit, page_size_for(limit, opts))
      |> maybe_put_cursor(cursor)

    case SRQLRunner.query_page(query, page_opts) do
      {:ok, %{rows: rows, next_cursor: next_cursor}} when is_list(rows) ->
        {traceable, link_local} =
          rows
          |> Enum.map(&row_to_target_ctx/1)
          |> Enum.reject(&is_nil/1)
          |> Enum.split_with(&traceable_target?/1)

        skipped = skipped + length(link_local)

        {acc, seen_targets} =
          traceable
          |> managed_target_filter(opts).()
          |> Enum.reduce({acc, seen_targets}, fn target, {targets, seen} ->
            target_id = Map.get(target, :target_key) || Map.get(target, :target_ip)

            if is_binary(target_id) and MapSet.member?(seen, target_id) do
              {targets, seen}
            else
              {targets ++ [target], MapSet.put(seen, target_id)}
            end
          end)

        cond do
          is_integer(limit) and length(acc) >= limit ->
            {:ok, Enum.take(acc, limit), skipped}

          is_binary(next_cursor) and next_cursor != "" and
              not MapSet.member?(seen_cursors, next_cursor) ->
            collect_target_contexts(
              query,
              skipped,
              limit,
              next_cursor,
              acc,
              seen_targets,
              MapSet.put(seen_cursors, next_cursor),
              opts
            )

          true ->
            {:ok, acc, skipped}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec dispatch_for_mode(
          target_ctx(),
          map(),
          :baseline | :incident | :recovery,
          String.t() | nil,
          keyword()
        ) ::
          {:ok, [String.t()]} | {:error, term()}
  def dispatch_for_mode(target_ctx, policy, mode, incident_correlation_id \\ nil, opts \\ [])
      when mode in [:baseline, :incident, :recovery] do
    transition_class = Keyword.get(opts, :transition_class, transition_class(mode))

    with {:ok, target_ctx} <- normalize_target_ctx(target_ctx),
         :ok <- ensure_in_policy_scope(target_ctx, policy),
         {:ok, selected_agents} <- select_agents(target_ctx, policy, mode, opts),
         false <- cooldown_active?(target_ctx, mode, transition_class),
         {:ok, _} <-
           dispatch_to_agents(
             selected_agents,
             target_ctx,
             policy,
             mode,
             incident_correlation_id,
             transition_class,
             Keyword.get(opts, :actor) || SystemActor.system(:mtr_automation)
           ) do
      {:ok, selected_agents}
    else
      true ->
        {:error, :cooldown_active}

      {:error, _} = error ->
        error
    end
  end

  @spec classify_transition(atom() | nil, atom() | nil) ::
          {:incident, String.t()} | {:recovery, String.t()} | :ignore
  def classify_transition(old_state, new_state) do
    degraded_states = [:degraded, :unhealthy]
    unavailable_states = [:unavailable, :offline, :down]
    baseline_states = [:healthy, :available]

    cond do
      old_state in baseline_states and new_state in degraded_states ->
        {:incident, "degraded"}

      old_state in baseline_states and new_state in unavailable_states ->
        {:incident, "unavailable"}

      old_state in (degraded_states ++ unavailable_states) and new_state in baseline_states ->
        {:recovery, "recovery"}

      true ->
        :ignore
    end
  end

  @spec target_ctx_from_health_event(struct() | map()) :: {:ok, target_ctx()} | {:error, term()}
  def target_ctx_from_health_event(event) do
    metadata = event_metadata(event)
    entity_id = Map.get(event, :entity_id)
    entity_type = Map.get(event, :entity_type)
    target_ip = health_event_target_ip(metadata, entity_id)
    target_device_uid = health_event_target_device_uid(metadata)

    normalize_target_ctx(%{
      target: metadata_value(metadata, "target") || target_ip,
      target_ip: target_ip,
      target_device_uid: target_device_uid,
      partition_id: health_event_partition_id(metadata),
      gateway_id: metadata_value(metadata, "gateway_id"),
      target_key: target_key(target_device_uid, target_ip, entity_type, entity_id)
    })
  end

  # Public (but undocumented) so agent selection over an injected
  # `:session_lister` can be tested without the cooldown read and the dispatch
  # window write that follow it in dispatch_for_mode/5, both of which need the
  # database.
  @doc false
  @spec select_agents(target_ctx(), map(), :baseline | :incident | :recovery, keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def select_agents(target_ctx, policy, :baseline, opts) do
    candidates = candidate_agents(target_ctx, opts)

    with {:ok, preferred} <- select_preferred_agents(policy, candidates) do
      if preferred == [] do
        MtrVantageSelector.select_baseline_vantages(target_ctx, policy, candidates)
      else
        {:ok, preferred}
      end
    end
  end

  def select_agents(target_ctx, policy, mode, opts) when mode in [:incident, :recovery] do
    candidates = candidate_agents(target_ctx, opts)

    with {:ok, preferred} <- select_preferred_agents(policy, candidates) do
      if preferred == [] do
        MtrVantageSelector.select_incident_vantages(target_ctx, policy, candidates)
      else
        {:ok, preferred}
      end
    end
  end

  defp select_preferred_agents(policy, candidates) do
    selector = Map.get(policy, :target_selector, %{}) || %{}
    preferred = selector_list(selector, "agent_ids")
    preferred_single = selector_string(selector, "agent_id")

    preferred =
      if is_binary(preferred_single) and preferred_single != "" do
        Enum.uniq([preferred_single | preferred])
      else
        preferred
      end

    if preferred == [] do
      {:ok, []}
    else
      selected =
        candidates
        |> Enum.filter(fn candidate -> candidate.agent_id in preferred end)
        |> Enum.map(& &1.agent_id)
        |> Enum.uniq()

      if selected == [] do
        {:error, :preferred_agent_unavailable}
      else
        {:ok, selected}
      end
    end
  end

  defp dispatch_to_agents(
         [],
         _target_ctx,
         _policy,
         _mode,
         _incident_correlation_id,
         _transition_class,
         _actor
       ),
       do: {:error, :no_selected_agents}

  defp dispatch_to_agents(
         agent_ids,
         target_ctx,
         policy,
         mode,
         incident_correlation_id,
         transition_class,
         actor
       ) do
    target = target_from_ctx(target_ctx)

    if is_binary(target) and target != "" do
      trigger_mode = trigger_mode(mode)
      partition_id = blank_to_nil(Map.get(target_ctx, :partition_id))

      payloads = protocol_payloads(target, policy, mode)
      context = dispatch_context(target_ctx, trigger_mode, incident_correlation_id)
      now = DateTime.utc_now()

      # An agent counts as dispatched when at least one protocol's trace was
      # accepted; each protocol is its own mtr.run command.
      dispatched =
        Enum.filter(agent_ids, fn agent_id ->
          payloads
          |> Enum.map(&dispatch_agent(agent_id, &1, context, partition_id, actor, trigger_mode))
          |> Enum.any?()
        end)

      finalize_dispatch(
        dispatched,
        target_ctx,
        policy,
        mode,
        %{
          transition_class: transition_class,
          incident_correlation_id: incident_correlation_id,
          trigger_mode: trigger_mode,
          partition_id: partition_id || "default",
          now: now
        }
      )
    else
      {:error, :missing_target}
    end
  end

  # Candidates come from the command bus's online-session listing, not a direct
  # ProcessRegistry read: web-ng dispatches here too and does not join the Horde
  # registry, so a local select there raises on the missing ETS table. The
  # listing reads locally on registry members and over RPC everywhere else.
  @doc false
  @spec candidate_agents(target_ctx(), keyword()) :: [map()]
  def candidate_agents(target_ctx, opts \\ []) do
    target_partition = blank_to_nil(Map.get(target_ctx, :partition_id))
    list_sessions = Keyword.get(opts, :session_lister, &AgentCommandBus.list_online_agents/0)

    list_sessions.()
    |> Enum.map(&session_to_candidate/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.filter(fn candidate ->
      is_nil(target_partition) or candidate.partition_id == target_partition
    end)
  end

  defp session_to_candidate(%{
         key: {:agent_control, partition_id, agent_id, _gateway_node},
         metadata: metadata
       })
       when is_binary(partition_id) and is_binary(agent_id) do
    metadata = metadata || %{}
    metadata_agent_id = metadata_value(metadata, "agent_id")
    metadata_partition_id = normalize_partition(metadata_value(metadata, "partition_id"))

    if metadata_agent_id == agent_id and metadata_partition_id == partition_id do
      %{
        agent_id: agent_id,
        partition_id: partition_id,
        gateway_id: metadata_value(metadata, "gateway_id"),
        status: metadata_value(metadata, "status") || "connected",
        capabilities: List.wrap(metadata_value(metadata, "capabilities")),
        mtr_capable:
          metadata_value(metadata, "mtr_capable") ||
            "mtr" in Enum.map(List.wrap(metadata_value(metadata, "capabilities")), &to_string/1),
        in_flight: metadata_value(metadata, "in_flight") || 0,
        control_rtt_ms: metadata_value(metadata, "control_rtt_ms") || 0,
        last_success_at: metadata_value(metadata, "last_success_at")
      }
    end
  end

  defp session_to_candidate(_), do: nil

  defp normalize_target_ctx(ctx) when is_map(ctx) do
    target = read_ctx_value(ctx, :target)
    target_ip = read_ctx_value(ctx, :target_ip)
    target_device_uid = read_ctx_value(ctx, :target_device_uid)
    partition_id = read_ctx_value(ctx, :partition_id)
    gateway_id = read_ctx_value(ctx, :gateway_id)

    target_key =
      read_ctx_value(ctx, :target_key) || target_key(target_device_uid, target_ip, nil, nil)

    if missing_target_context?(target_key, target, target_ip) do
      {:error, :missing_target}
    else
      {:ok,
       normalized_target_ctx(
         target,
         target_ip,
         target_device_uid,
         partition_id,
         gateway_id,
         target_key
       )}
    end
  end

  defp normalize_target_ctx(_), do: {:error, :invalid_target_context}

  defp ensure_in_policy_scope(target_ctx, policy) do
    if target_matches_policy_scope?(target_ctx, policy), do: :ok, else: {:error, :out_of_scope}
  end

  defp target_matches_policy_scope?(target_ctx, policy) do
    selector = Map.get(policy, :target_selector, %{}) || %{}
    srql_query = selector_string(selector, "srql_query")

    case scope_constraint(target_ctx) do
      nil ->
        true

      constraint when is_binary(srql_query) and srql_query != "" ->
        scope_query_matches?(srql_query, constraint)

      _ ->
        true
    end
  end

  defp cooldown_active?(target_ctx, mode, transition_class) do
    actor = SystemActor.system(:mtr_automation)
    trigger_mode = trigger_mode(mode)
    partition_id = normalize_partition(Map.get(target_ctx, :partition_id))
    target_key = Map.get(target_ctx, :target_key)

    query =
      MtrDispatchWindow
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(
        expr(
          target_key == ^target_key and
            trigger_mode == ^trigger_mode and
            transition_class == ^transition_class and
            partition_id == ^partition_id
        )
      )
      |> Ash.Query.limit(1)

    case Ash.read(query, actor: actor) do
      {:ok, [%{cooldown_until: %DateTime{} = cooldown_until}]} ->
        DateTime.after?(cooldown_until, DateTime.utc_now())

      _ ->
        false
    end
  end

  defp put_dispatch_window(
         target_key,
         trigger_mode,
         transition_class,
         partition_id,
         now,
         cooldown_seconds,
         incident_correlation_id,
         source_agent_ids
       ) do
    cooldown_until = DateTime.shift(now, second: cooldown_seconds)

    sql = """
    INSERT INTO platform.mtr_dispatch_windows (
      target_key,
      trigger_mode,
      transition_class,
      partition_id,
      last_dispatched_at,
      cooldown_until,
      incident_correlation_id,
      source_agent_ids,
      dispatch_count
    )
    VALUES ($1, $2, $3, $4, $5, $6, $7, $8, 1)
    ON CONFLICT (
      target_key,
      trigger_mode,
      COALESCE(transition_class, ''),
      COALESCE(partition_id, '')
    )
    DO UPDATE SET
      last_dispatched_at = EXCLUDED.last_dispatched_at,
      cooldown_until = EXCLUDED.cooldown_until,
      incident_correlation_id = EXCLUDED.incident_correlation_id,
      source_agent_ids = EXCLUDED.source_agent_ids,
      dispatch_count = platform.mtr_dispatch_windows.dispatch_count + 1,
      updated_at = now()
    RETURNING id
    """

    params = [
      target_key,
      trigger_mode,
      transition_class,
      partition_id,
      now,
      cooldown_until,
      incident_correlation_id,
      List.wrap(source_agent_ids)
    ]

    case Repo.query(sql, params) do
      {:ok, _result} ->
        {:ok, :upserted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp device_to_target_ctx(device) do
    target_ip = blank_to_nil(device.ip)
    target = target_ip || blank_to_nil(device.hostname)
    device_uid = blank_to_nil(device.uid)

    %{
      target: target,
      target_ip: target_ip,
      target_device_uid: device_uid,
      partition_id: nil,
      gateway_id: blank_to_nil(device.gateway_id),
      target_key: target_key(device_uid, target_ip, :device, device_uid)
    }
  end

  defp row_to_target_ctx(row) when is_map(row) do
    target_ip = row_value(row, ["ip", "target_ip"])
    target = target_ip || blank_to_nil(Map.get(row, "hostname"))
    device_uid = row_value(row, ["uid", "device_uid", "id"])
    partition_id = normalize_partition(row_value(row, ["partition_id", "partition"]))
    gateway_id = blank_to_nil(Map.get(row, "gateway_id"))
    target_key = target_key(device_uid, target_ip, :device, device_uid)

    if valid_row_target?(target_key, target_ip) do
      %{
        target: target,
        target_ip: target_ip,
        target_device_uid: device_uid,
        partition_id: partition_id,
        gateway_id: gateway_id,
        target_key: target_key
      }
    end
  end

  defp row_to_target_ctx(_), do: nil

  defp enforce_managed_baseline_targets(targets) when is_list(targets) do
    device_uids =
      targets
      |> Enum.map(&Map.get(&1, :target_device_uid))
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if device_uids == [] do
      targets
    else
      actor = SystemActor.system(:mtr_automation)

      query =
        Device
        |> Ash.Query.for_read(:read, %{include_deleted: false})
        |> Ash.Query.filter(expr(uid in ^device_uids and is_managed == true and not is_nil(ip)))

      # Stream rather than take one big page. `Device.read` declares
      # `pagination keyset?: true, default_limit: 5000`, so a bare `Ash.read/2`
      # asks for a single 5000-row keyset page -- and that page silently comes
      # back short. Measured against a live deployment on this exact query:
      #
      #   Ash.count!(query)                                   => 345
      #   Ash.read!(query, page: [limit: 5000, count: true])   => 251 results,
      #                                                          page count 345,
      #                                                          more? FALSE
      #
      # The limit was never the binding constraint, and `more? == false` means a
      # caller cannot tell it lost 94 rows. Walking the same query in 50-row
      # pages returned all 345 distinct uids, as does `Ash.stream!/2`, which
      # pages internally. Because a dropped device simply fails the
      # `device_map` lookup below, every lost row was silently treated as
      # UNMANAGED and excluded from the baseline sweep -- the observed symptom
      # was an MTR profile that traced 251 of 345 eligible devices every run,
      # with nothing logged.
      devices =
        query
        |> Ash.stream!(actor: actor, batch_size: @managed_enforcement_batch_size)
        |> Enum.to_list()

      filter_targets_by_devices(targets, devices)
    end
  rescue
    error ->
      # Preserve the previous fail-open contract: enforcement is advisory, and a
      # read failure must not stop a baseline sweep.
      Logger.warning("MTR baseline SRQL managed-device enforcement failed",
        reason: Exception.message(error)
      )

      targets
  end

  defp enforce_managed_baseline_targets(targets), do: targets

  defp managed_target_filter(opts) do
    Keyword.get(opts, :managed_target_filter_fn, &enforce_managed_baseline_targets/1)
  end

  defp filter_targets_by_devices(targets, devices) do
    device_map = Map.new(devices, fn device -> {blank_to_nil(device.uid), device} end)

    Enum.filter(targets, &target_allowed?(&1, device_map))
  end

  defp target_allowed?(target, device_map) do
    case Map.get(target, :target_device_uid) do
      uid when is_binary(uid) and uid != "" ->
        device_allowed?(Map.get(device_map, uid))

      _ ->
        true
    end
  end

  defp device_allowed?(nil), do: false

  defp device_allowed?(device),
    do: device.is_managed == true and is_binary(blank_to_nil(device.ip))

  defp maybe_filter_uids(query, []), do: query

  defp maybe_filter_uids(query, uids) do
    Ash.Query.filter(query, expr(uid in ^uids))
  end

  defp maybe_filter_ips(query, []), do: query

  defp maybe_filter_ips(query, ips) do
    Ash.Query.filter(query, expr(ip in ^ips))
  end

  defp target_from_ctx(target_ctx) do
    Map.get(target_ctx, :target) || Map.get(target_ctx, :target_ip)
  end

  defp dispatch_context(target_ctx, trigger_mode, incident_correlation_id) do
    %{
      "trigger_mode" => trigger_mode,
      "target_device_uid" => Map.get(target_ctx, :target_device_uid),
      "target_ip" => Map.get(target_ctx, :target_ip),
      "target_key" => Map.get(target_ctx, :target_key),
      "incident_correlation_id" => incident_correlation_id
    }
  end

  defp dispatch_agent(agent_id, payload, context, partition_id, actor, trigger_mode) do
    case AgentCommandBus.dispatch(agent_id, "mtr.run", payload,
           context: context,
           partition_id: partition_id,
           required_partition: partition_id,
           required_capability: "mtr",
           actor: actor,
           source: :automation
         ) do
      {:ok, _command_id} ->
        true

      {:error, reason} ->
        Logger.error(
          "MTR automated dispatch failed " <>
            "trigger_mode=#{trigger_mode} " <>
            "agent_id=#{agent_id} " <>
            "target=#{Map.get(payload, "target")} " <>
            "protocol=#{Map.get(payload, "protocol")} " <>
            "partition_id=#{partition_id} " <>
            "target_key=#{Map.get(context, "target_key")} " <>
            "incident_correlation_id=#{Map.get(context, "incident_correlation_id")} " <>
            "reason=#{inspect(reason)}"
        )

        false
    end
  end

  defp finalize_dispatch([], _target_ctx, _policy, _mode, _meta), do: {:error, :dispatch_failed}

  defp finalize_dispatch(dispatched, target_ctx, policy, mode, meta) do
    transition_class = Map.fetch!(meta, :transition_class)
    incident_correlation_id = Map.fetch!(meta, :incident_correlation_id)
    trigger_mode = Map.fetch!(meta, :trigger_mode)
    partition_id = Map.fetch!(meta, :partition_id)
    now = Map.fetch!(meta, :now)

    case put_dispatch_window(
           Map.get(target_ctx, :target_key),
           trigger_mode,
           transition_class,
           partition_id,
           now,
           cooldown_seconds(policy, mode),
           incident_correlation_id,
           dispatched
         ) do
      {:ok, _window} ->
        {:ok, :dispatched}

      {:error, reason} ->
        Logger.error(
          "Failed to persist MTR dispatch window",
          reason: inspect(reason),
          target_key: Map.get(target_ctx, :target_key),
          trigger_mode: trigger_mode,
          transition_class: transition_class,
          partition_id: partition_id
        )

        {:error, {:window_persist_failed, reason}}
    end
  end

  defp read_ctx_value(ctx, key) do
    blank_to_nil(Map.get(ctx, key) || Map.get(ctx, Atom.to_string(key)))
  end

  defp missing_target_context?(target_key, target, target_ip) do
    is_nil(target_key) or (is_nil(target) and is_nil(target_ip))
  end

  defp normalized_target_ctx(
         target,
         target_ip,
         target_device_uid,
         partition_id,
         gateway_id,
         target_key
       ) do
    %{
      target: target || target_ip,
      target_ip: target_ip || target,
      target_device_uid: target_device_uid,
      partition_id: partition_id,
      gateway_id: gateway_id,
      target_key: target_key
    }
  end

  defp scope_constraint(target_ctx) do
    target_device_uid = blank_to_nil(Map.get(target_ctx, :target_device_uid))
    target_ip = blank_to_nil(Map.get(target_ctx, :target_ip))

    cond do
      is_binary(target_device_uid) and target_device_uid != "" -> ~s(uid:"#{target_device_uid}")
      is_binary(target_ip) and target_ip != "" -> ~s(ip:"#{target_ip}")
      true -> nil
    end
  end

  defp scope_query_matches?(srql_query, constraint) do
    query = normalize_srql_target_query("#{srql_query} #{constraint}", 1)
    match?({:ok, [_ | _]}, SRQLRunner.query(query, limit: 1))
  end

  defp row_value(row, keys) when is_map(row) and is_list(keys) do
    keys
    |> Enum.find_value(fn key -> Map.get(row, key) end)
    |> blank_to_nil()
  end

  defp valid_row_target?(target_key, target_ip) do
    is_binary(target_key) and byte_size(target_key) > 0 and is_binary(target_ip) and
      byte_size(target_ip) > 0
  end

  defp event_metadata(event) do
    Map.get(event, :metadata, %{}) || %{}
  end

  defp health_event_target_ip(metadata, entity_id) do
    metadata_value(metadata, "target_ip") ||
      metadata_value(metadata, "ip") ||
      if(ip_string?(entity_id), do: entity_id)
  end

  defp health_event_target_device_uid(metadata) do
    metadata_value(metadata, "target_device_uid") || metadata_value(metadata, "device_uid")
  end

  defp health_event_partition_id(metadata) do
    metadata_value(metadata, "partition_id") || metadata_value(metadata, "partition")
  end

  defp target_key(device_uid, target_ip, entity_type, entity_id) do
    cond do
      is_binary(device_uid) and device_uid != "" ->
        "device:#{device_uid}"

      is_binary(target_ip) and target_ip != "" ->
        "ip:#{target_ip}"

      not is_nil(entity_type) and is_binary(entity_id) and entity_id != "" ->
        "entity:#{entity_type}:#{entity_id}"

      true ->
        nil
    end
  end

  defp transition_class(:incident), do: "incident"
  defp transition_class(:recovery), do: "recovery"
  defp transition_class(_), do: "baseline"

  defp trigger_mode(:baseline), do: "baseline"
  defp trigger_mode(:incident), do: "incident"
  defp trigger_mode(:recovery), do: "recovery"

  defp cooldown_seconds(policy, :baseline) do
    int_value(Map.get(policy, :baseline_interval_sec), 300)
  end

  defp cooldown_seconds(policy, _mode) do
    int_value(Map.get(policy, :incident_cooldown_sec), 600)
  end

  # Incident and recovery captures feed the cohort consensus, which keeps one
  # outcome per agent; they trace only the set's first protocol so each agent
  # contributes one comparable result. Baseline traces the whole set.
  @doc false
  def protocol_payloads(target, policy, mode \\ :baseline) do
    policy
    |> MtrPolicy.protocol_names()
    |> protocols_for_mode(mode)
    |> Enum.map(fn
      "tcp" ->
        %{"target" => target, "protocol" => "tcp", "tcp_port" => MtrPolicy.tcp_port(policy)}

      protocol ->
        %{"target" => target, "protocol" => protocol}
    end)
  end

  defp protocols_for_mode([first | _], mode) when mode in [:incident, :recovery], do: [first]
  defp protocols_for_mode(protocols, _mode), do: protocols

  defp selector_int(selector, key, default) do
    selector
    |> selector_value(key)
    |> int_value(default)
  end

  defp selector_list(selector, key) do
    case selector_value(selector, key) do
      values when is_list(values) ->
        values
        |> Enum.map(&blank_to_nil/1)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp selector_string(selector, key) do
    selector
    |> selector_value(key)
    |> blank_to_nil()
  end

  defp selector_value(map, key) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} ->
        value

      :error ->
        find_atom_key_value(map, key)
    end
  end

  defp selector_value(_, _), do: nil

  defp find_atom_key_value(map, key) do
    Enum.find_value(map, fn
      {k, v} when is_atom(k) -> atom_key_value(k, key, v)
      _ -> nil
    end)
  end

  defp atom_key_value(atom_key, key, value) do
    if Atom.to_string(atom_key) == key, do: value
  end

  # `page_size` bounds one page, not the result set: collect_target_contexts/8
  # keeps following the cursor. SRQL applies the last `limit:`, so the appended
  # page size wins; an operator's own `limit:` is honored as the selection
  # ceiling by srql_target_selection/3, which never pages past it.
  defp normalize_srql_target_query(query, page_size) when is_binary(query) do
    query =
      query
      |> String.trim()
      |> normalize_srql_entity_prefix()

    # Paged by uid, a device selection is read with keyset cursors.
    SRQLQuery.page_by_uid("#{query} limit:#{page_size}")
  end

  defp maybe_put_cursor(opts, nil), do: opts
  defp maybe_put_cursor(opts, ""), do: opts
  defp maybe_put_cursor(opts, cursor), do: Keyword.put(opts, :cursor, cursor)

  defp normalize_srql_entity_prefix(""), do: "in:devices"

  defp normalize_srql_entity_prefix(query) when is_binary(query) do
    if String.starts_with?(query, "in:") do
      query
    else
      "in:devices " <> query
    end
  end

  defp metadata_value(map, key) when is_map(map) do
    Map.get(map, key) || map_get_existing_atom_key(map, key)
  end

  defp metadata_value(_, _), do: nil

  defp map_get_existing_atom_key(map, key) when is_map(map) and is_binary(key) do
    atom_key = String.to_existing_atom(key)
    Map.get(map, atom_key)
  rescue
    _ -> nil
  end

  defp map_get_existing_atom_key(_map, _key), do: nil

  defp int_value(value, _default) when is_integer(value), do: value
  defp int_value(value, _default) when is_float(value), do: trunc(value)

  defp int_value(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> default
    end
  end

  defp int_value(_, default), do: default

  defp ip_string?(value) when is_binary(value) do
    value != "" and match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(value)))
  rescue
    _ -> false
  end

  defp ip_string?(_), do: false

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp blank_to_nil(value), do: to_string(value)

  defp normalize_partition(value) do
    case blank_to_nil(value) do
      nil -> "default"
      partition -> partition
    end
  end
end
