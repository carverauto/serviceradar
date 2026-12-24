defmodule ServiceRadar.Security.RateLimiter do
  @moduledoc """
  Cluster-aware sliding-window rate limiter backed by per-node ETS and
  broadcast convergence across the libcluster+Horde BEAM cluster.

  Each web-ng / core node owns a local `:set` ETS table keyed by
  `{bucket, subject_key}` whose value is a list of attempt timestamps
  (`System.system_time(:second)`). Reads hit the local table for low
  latency. Writes (records, clears) are also fanned out to peers
  discovered through `ServiceRadar.ProcessRegistry`
  (`{:rate_limiter, node()}` keys) so cluster nodes converge on the
  same counters within the broadcast window. On `:nodeup` a joining
  node requests a snapshot from a peer so it does not enforce against
  a cold counter while peers are already at-limit.

  Buckets are configured at the application level:

      config :serviceradar_core, #{__MODULE__},
        default_bucket: [limit: 60, window_seconds: 60],
        buckets: %{
          auth_password_account: [limit: 5, window_seconds: 60],
          cli_device_auth: [limit: 30, window_seconds: 60],
          dashboard_publish: [limit: 10, window_seconds: 60]
        }

  Consistency is eventual. A limit is exact on one node only: requests that
  reach several nodes before the broadcast does can each fill it there, so a
  burst over `N` nodes gets at most `N` times the limit.

  An entry is dropped once the window of its named bucket is over, so a caller
  must not pass a longer window for a named bucket.

  A limit on failures is taken with `take/1` before the slow check that decides,
  and returned with `give_back/1` when that check succeeds. Requests sent at the
  same moment then cannot pass the limit together.
  """

  @behaviour Palisade.RateLimit

  use GenServer

  require Logger

  @table :serviceradar_security_rate_limiter
  @registry_type :rate_limiter
  @cleanup_interval to_timeout(minute: 5)
  @registration_interval to_timeout(second: 30)
  @snapshot_timeout to_timeout(second: 2)
  @built_in_default_bucket [limit: 60, window_seconds: 60]
  @built_in_buckets %{
    # Failed passwords, per account and address. All password sign-ins share it.
    auth_password_account: [limit: 5, window_seconds: 60],
    # Failed passwords, per address over all accounts, without those of known browsers.
    auth_password_address: [limit: 30, window_seconds: 60],
    # Failed passwords of a browser that knows the account, per browser and account.
    auth_known_browser: [limit: 10, window_seconds: 3_600],
    # Failed sign-ins that lock an account, over all addresses. Read by `Lockouts`.
    auth_account_lockout: [limit: 20, window_seconds: 3_600],
    auth_password_reset: [limit: 5, window_seconds: 300],
    # Callbacks, per single sign-on login attempt.
    auth_oidc_attempt: [limit: 5, window_seconds: 60],
    # Callbacks that did not sign anybody in, per address.
    auth_oidc_failure: [limit: 100, window_seconds: 60],
    cli_device_auth: [limit: 30, window_seconds: 60],
    dashboard_publish: [limit: 10, window_seconds: 60],
    dashboard_publish_admin: [limit: 30, window_seconds: 60],
    edge_onboarding_package_create_actor: [limit: 10, window_seconds: 60],
    edge_onboarding_package_create_partition: [limit: 30, window_seconds: 60],
    cli_token_poll: [limit: 60, window_seconds: 60],
    plugin_upload: [limit: 10, window_seconds: 60],
    oauth_client_credentials: [limit: 20, window_seconds: 60],
    # Per user and address when signed in, per address when not.
    oauth_authorize: [limit: 60, window_seconds: 60],
    oauth_authorize_anonymous: [limit: 600, window_seconds: 60],
    # Per grant, which is one signed-in device. Refreshes and revocations count apart.
    oauth_grant: [limit: 30, window_seconds: 60],
    # Per authorization code.
    oauth_code: [limit: 10, window_seconds: 60],
    # Unknown tokens and codes and bad logout tokens, per address.
    oauth_bad_request: [limit: 600, window_seconds: 60],
    mcp: [limit: 60, window_seconds: 60],
    docs_search: [limit: 120, window_seconds: 60],
    rum_session_summary: [limit: 120, window_seconds: 60],
    remote_access_ssh_certificate_issue: [limit: 10, window_seconds: 60],
    automation_callback_grant: [limit: 30, window_seconds: 60],
    # A 64-tile camera wall loads one still per tile and refreshes each.
    camera_snapshot: [limit: 600, window_seconds: 60],
    # Routes without a signed-in user, per address.
    api_default: [limit: 120, window_seconds: 60],
    # Signed-in API requests, per user and address.
    api_user: [limit: 600, window_seconds: 60]
  }

  @type bucket :: atom() | binary()
  @type subject_key :: term()
  @type opts :: [limit: pos_integer(), window_seconds: pos_integer()]
  @type place :: {bucket(), subject_key(), integer()}

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Returns `:ok` if a request for `{bucket, key}` is under its limit,
  or `{:error, retry_after_seconds}` if denied.

  Reads the local ETS table only; does not block on peers.
  """
  @spec check(bucket(), subject_key(), opts()) :: :ok | {:error, pos_integer()}
  def check(bucket, key, opts \\ []) do
    {limit, window} = resolve_bucket(bucket, opts)
    do_check(bucket, key, limit, window)
  end

  @doc """
  Records an attempt for `{bucket, key}` and broadcasts it to peers.

  Returns `:ok` unconditionally; use `check/3` or `check_and_record/3`
  to gate on the limit.

  Writes are serialized through the GenServer so concurrent records
  from the same node accumulate correctly. The broadcast to peers is
  fire-and-forget.
  """
  @spec record(bucket(), subject_key(), opts()) :: :ok
  def record(bucket, key, opts \\ []) do
    {_limit, window} = resolve_bucket(bucket, opts)
    GenServer.call(__MODULE__, {:record, bucket, key, window})
  end

  @doc """
  Atomically checks the current window and records the attempt when
  allowed. Atomicity is per-node; broadcast to peers is still async.
  """
  @spec check_and_record(bucket(), subject_key(), opts()) ::
          :ok | {:error, pos_integer()}
  def check_and_record(bucket, key, opts \\ []) do
    {limit, window} = resolve_bucket(bucket, opts)
    GenServer.call(__MODULE__, {:check_and_record, bucket, key, limit, window})
  end

  @doc """
  Takes one place in every `{bucket, key}` of `limits`, or in none when one is
  full. The error names the full limit with the longest wait.

  A place counts like a recorded attempt until `give_back/1` returns it.
  """
  @spec take([{bucket(), subject_key()}]) ::
          {:ok, [place()]} | {:error, {bucket(), subject_key()}, pos_integer()}
  def take(limits) do
    resolved = Enum.map(limits, fn {bucket, key} -> {bucket, key, resolve_bucket(bucket)} end)
    GenServer.call(__MODULE__, {:take, resolved})
  end

  @doc """
  Returns places from `take/1`, locally and on peers. A place that `clear/2`
  has already removed stays removed.
  """
  @spec give_back([place()]) :: :ok
  def give_back([]), do: :ok
  def give_back(places), do: GenServer.call(__MODULE__, {:give_back, places})

  @doc "Returns how many more attempts `{bucket, key}` has in the current window."
  @spec remaining(bucket(), subject_key(), opts()) :: non_neg_integer()
  def remaining(bucket, key, opts \\ []) do
    {limit, window} = resolve_bucket(bucket, opts)
    attempts = get_attempts({bucket, key}, System.system_time(:second) - window)
    max(0, limit - length(attempts))
  end

  @doc """
  `Palisade.RateLimit` callback.

  `Palisade.Plug.RateLimit` passes `key` as `{bucket, subject}`. This
  limiter stores whole seconds, so `window_ms` is truncated to seconds
  (minimum 1). A key this module cannot track is denied.
  """
  @impl Palisade.RateLimit
  @spec check(Palisade.RateLimit.key(), pos_integer(), pos_integer(), keyword()) ::
          Palisade.RateLimit.result()
  def check({bucket, subject}, limit, window_ms, _opts)
      when is_integer(limit) and limit > 0 and is_integer(window_ms) and window_ms > 0 do
    window = max(1, div(window_ms, 1000))

    opts = [limit: limit, window_seconds: window]

    case check_and_record(bucket, subject, opts) do
      :ok ->
        # This request is counted, so the header never claims a full budget, not
        # even when the count was cleared in between.
        {:allow, min(limit - 1, remaining(bucket, subject, opts)), window_ms}

      {:error, retry_after} when is_integer(retry_after) and retry_after > 0 ->
        {:deny, retry_after * 1000}
    end
  end

  def check(_key, _limit, _window_ms, _opts), do: {:deny, 1_000}

  @doc """
  Clears a bucket/key combination locally and on peers.
  """
  @spec clear(bucket(), subject_key()) :: :ok
  def clear(bucket, key) do
    GenServer.call(__MODULE__, {:clear, bucket, key})
  end

  @doc """
  Returns `{limit, window_seconds}` for a configured bucket. Security-sensitive
  bucket defaults are compiled into this shared module because a parent Mix
  release does not inherit a path dependency's config files. Explicit runtime
  config and caller-supplied `opts` may override those defaults.
  """
  @spec resolve_bucket(bucket(), opts()) :: {pos_integer(), pos_integer()}
  def resolve_bucket(bucket, opts \\ []) do
    config = Application.get_env(:serviceradar_core, __MODULE__, [])
    default = Keyword.get(config, :default_bucket, @built_in_default_bucket)
    base = Map.get(named_buckets(config), bucket, default)
    limit = Keyword.get(opts, :limit, Keyword.get(base, :limit, 60))
    window = Keyword.get(opts, :window_seconds, Keyword.get(base, :window_seconds, 60))
    {limit, window}
  end

  @doc false
  def __table__, do: @table

  @doc false
  def __registry_type__, do: @registry_type

  ## Server callbacks

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    register_in_horde()
    :ok = :net_kernel.monitor_nodes(true)
    schedule_cleanup()
    registration_timer = schedule_registration()
    request_snapshot_from_peer()
    {:ok, %{registration_timer: registration_timer}}
  end

  defp register_in_horde do
    if process_registry_available?() do
      case register_with_process_registry() do
        :registered -> remove_stale_self_registrations()
        :error -> :ok
      end
    else
      Logger.debug("RateLimiter: ProcessRegistry unavailable; using local-only enforcement")
      :ok
    end
  rescue
    ArgumentError ->
      Logger.warning(
        "RateLimiter: ProcessRegistry not ready; falling back to local-only enforcement"
      )

      :ok
  catch
    :exit, reason ->
      Logger.warning(
        "RateLimiter: ProcessRegistry unavailable during registration: #{inspect(reason)}; using local-only enforcement"
      )

      :ok
  end

  defp register_with_process_registry do
    case ServiceRadar.ProcessRegistry.register({@registry_type, node()}, %{type: @registry_type}) do
      {:ok, _pid} ->
        :registered

      {:error, {:already_registered, pid}} when pid == self() ->
        :registered

      other ->
        Logger.warning(
          "RateLimiter: ProcessRegistry.register failed: #{inspect(other)}; falling back to local-only enforcement"
        )

        :error
    end
  end

  @impl true
  def handle_call({:check_and_record, bucket, key, limit, window}, _from, state) do
    now = System.system_time(:second)

    case do_check(bucket, key, limit, window, now) do
      :ok ->
        write_attempt(bucket, key, now, window)
        broadcast({:peer_record, bucket, key, now, window})
        {:reply, :ok, state}

      {:error, _} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:take, limits}, _from, state) do
    now = System.system_time(:second)

    full =
      for {bucket, key, {limit, window}} <- limits,
          {:error, retry_after} <- [do_check(bucket, key, limit, window, now)],
          do: {{bucket, key}, retry_after}

    if full == [] do
      places =
        for {bucket, key, {_limit, window}} <- limits do
          write_attempt(bucket, key, now, window)
          broadcast({:peer_record, bucket, key, now, window})
          {bucket, key, now}
        end

      {:reply, {:ok, places}, state}
    else
      {limit, retry_after} = Enum.max_by(full, &elem(&1, 1))
      {:reply, {:error, limit, retry_after}, state}
    end
  end

  def handle_call({:give_back, places}, _from, state) do
    Enum.each(places, &drop_attempt/1)
    # A plain message, not a cast: a peer on a release that does not know it
    # ignores the message, but an unknown cast would stop its limiter.
    Enum.each(peer_pids(), &send(&1, {:peer_give_back, places}))
    {:reply, :ok, state}
  end

  def handle_call({:record, bucket, key, window}, _from, state) do
    now = System.system_time(:second)
    write_attempt(bucket, key, now, window)
    broadcast({:peer_record, bucket, key, now, window})
    {:reply, :ok, state}
  end

  def handle_call({:clear, bucket, key}, _from, state) do
    :ets.delete(@table, {bucket, key})
    broadcast({:peer_clear, bucket, key})
    {:reply, :ok, state}
  end

  def handle_call({:snapshot_request, from_node}, _from, state) do
    snapshot =
      :ets.foldl(
        fn {{_bucket, _key} = full_key, ts_list}, acc ->
          [{full_key, ts_list} | acc]
        end,
        [],
        @table
      )

    Logger.debug("RateLimiter: serving snapshot of #{length(snapshot)} entries to #{from_node}")
    {:reply, {:ok, snapshot}, state}
  end

  ## Private

  @impl true
  def handle_cast({:peer_record, bucket, key, ts, window}, state) do
    write_attempt(bucket, key, ts, window)
    {:noreply, state}
  end

  def handle_cast({:peer_clear, bucket, key}, state) do
    :ets.delete(@table, {bucket, key})
    {:noreply, state}
  end

  def handle_cast({:snapshot_merge, entries}, state) do
    Enum.each(entries, fn {{bucket, key}, ts_list} ->
      merged = merge_timestamps(bucket, key, ts_list)
      :ets.insert(@table, {{bucket, key}, merged})
    end)

    {:noreply, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    cleanup_expired()
    schedule_cleanup()
    {:noreply, state}
  end

  def handle_info(:ensure_registry_registration, state) do
    register_in_horde()
    {:noreply, reschedule_registration(state)}
  end

  def handle_info({:nodeup, node}, state) do
    Logger.debug("RateLimiter: nodeup #{inspect(node)}; requesting snapshot")
    register_in_horde()
    request_snapshot_from_peer()
    {:noreply, state}
  end

  def handle_info({:nodedown, _node}, state), do: {:noreply, state}

  def handle_info({:peer_give_back, places}, state) do
    Enum.each(places, &drop_attempt/1)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp do_check(bucket, key, limit, window, now \\ nil) do
    now = now || System.system_time(:second)
    window_start = now - window
    attempts = get_attempts({bucket, key}, window_start)

    if length(attempts) >= limit do
      oldest = Enum.min(attempts, fn -> now end)
      {:error, max(1, oldest + window - now)}
    else
      :ok
    end
  end

  defp write_attempt(bucket, key, ts, window) do
    cache_key = {bucket, key}
    attempts = get_attempts(cache_key, ts - window)
    # Writes are serialized through the GenServer, so concurrent records
    # accumulate correctly. Peer broadcasts exclude self, so the same
    # logical event is only written once on each node.
    :ets.insert(@table, {cache_key, [ts | attempts]})
    :ok
  end

  defp drop_attempt({bucket, key, ts}) do
    cache_key = {bucket, key}

    case List.delete(get_attempts(cache_key, 0), ts) do
      [] -> :ets.delete(@table, cache_key)
      attempts -> :ets.insert(@table, {cache_key, attempts})
    end
  end

  defp get_attempts(cache_key, window_start) do
    case :ets.lookup(@table, cache_key) do
      [{^cache_key, attempts}] -> Enum.filter(attempts, &(&1 >= window_start))
      [] -> []
    end
  end

  # Attempts in the same second have equal timestamps and are still separate
  # attempts, so each timestamp stays as often as the side with more of them has it.
  defp merge_timestamps(bucket, key, incoming) do
    existing = get_attempts({bucket, key}, 0)
    Enum.sort(existing ++ (incoming -- existing), :desc)
  end

  defp peer_pids do
    if process_registry_available?() do
      self_pid = self()

      @registry_type
      |> ServiceRadar.ProcessRegistry.select_by_type()
      |> Enum.map(fn {_key, pid, _meta} -> pid end)
      |> Enum.reject(&(&1 == self_pid))
      |> Enum.uniq()
    else
      []
    end
  rescue
    ArgumentError -> []
  end

  defp process_registry_available? do
    Process.whereis(ServiceRadar.ProcessRegistry.registry_name()) != nil
  end

  defp remove_stale_self_registrations do
    self_pid = self()
    current_key = {@registry_type, node()}

    @registry_type
    |> ServiceRadar.ProcessRegistry.select_by_type()
    |> Enum.each(fn
      {^current_key, _pid, _metadata} ->
        :ok

      {key, ^self_pid, _metadata} ->
        ServiceRadar.ProcessRegistry.unregister(key)

      _other ->
        :ok
    end)
  end

  defp schedule_registration do
    Process.send_after(self(), :ensure_registry_registration, @registration_interval)
  end

  defp reschedule_registration(state) do
    if timer = state[:registration_timer] do
      Process.cancel_timer(timer)
    end

    Map.put(state, :registration_timer, schedule_registration())
  end

  defp broadcast(message) do
    Enum.each(peer_pids(), &GenServer.cast(&1, message))
  end

  defp request_snapshot_from_peer do
    self_pid = self()

    case peer_pids() do
      [] ->
        :ok

      [peer | _] ->
        Task.start(fn ->
          try do
            case GenServer.call(peer, {:snapshot_request, node(self_pid)}, @snapshot_timeout) do
              {:ok, entries} ->
                GenServer.cast(self_pid, {:snapshot_merge, entries})

              _ ->
                :ok
            end
          catch
            kind, reason ->
              Logger.debug(
                "RateLimiter: snapshot request to #{inspect(peer)} failed: #{inspect({kind, reason})}"
              )
          end
        end)
    end

    :ok
  end

  defp schedule_cleanup do
    Process.send_after(self(), :cleanup, @cleanup_interval)
  end

  defp cleanup_expired do
    now = System.system_time(:second)
    buckets = named_buckets(Application.get_env(:serviceradar_core, __MODULE__, []))

    :ets.foldl(
      fn {{bucket, _subject} = key, attempts}, _acc ->
        cutoff = now - retention_seconds(buckets[bucket])
        filtered = Enum.filter(attempts, &(&1 >= cutoff))

        if Enum.empty?(filtered) do
          :ets.delete(@table, key)
        else
          :ets.insert(@table, {key, filtered})
        end

        :ok
      end,
      :ok,
      @table
    )
  end

  # Only the caller knows the window of a bucket without a name, so it is kept a day.
  defp retention_seconds(nil), do: 86_400
  defp retention_seconds(bucket), do: Keyword.get(bucket, :window_seconds, 60)

  defp named_buckets(config) do
    Map.merge(@built_in_buckets, config |> Keyword.get(:buckets, %{}) |> normalize_buckets())
  end

  defp normalize_buckets(buckets) when is_map(buckets), do: buckets

  defp normalize_buckets(buckets) when is_list(buckets) do
    Map.new(buckets, fn {k, v} -> {k, v} end)
  end

  defp normalize_buckets(_), do: %{}
end
