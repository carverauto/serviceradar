defmodule ServiceRadar.TelemetryWriter.StateOwners.AnalyticsOwner do
  @moduledoc """
  Block-leased core state owner for `STATE_FAMILY_ANALYTICS_PREDICTION` and
  `STATE_FAMILY_ANALYTICS_INVENTORY`.

    * **`analytics_prediction`**: folds transitions into
      `platform.anomaly_episodes` / `platform.anomaly_transitions` with match
      priority `open (0) > exact episode_uid (1) > other (2)`, a 300-second flap
      window, and commit-after-tx rate-guard accounting (clears are never
      rate-limited).
    * **`analytics_inventory`**: acquires the finding advisory lock
      (`"serviceradar:inventory-vulnerability-lifecycle:<finding_id>"`) in sorted
      order, checks the monotonic `version_fence`, and commits finding state;
      only after that transaction commits is the lifecycle event published to
      JetStream `events.>` (waiting for PubAck). A failed publish returns an
      error so the redelivery, carrying the same fence, re-applies and
      republishes.
  """

  alias ServiceRadar.Observability.AdvisoryLocks

  @flap_window_seconds 300
  @default_rate_limit_per_hour 12
  @inventory_lock_prefix "serviceradar:inventory-vulnerability-lifecycle:"
  @inventory_lifecycle_subject "events.analytics.inventory.lifecycle"

  @rate_reservations_key {__MODULE__, :rate_reservations}

  @doc "Flap window in seconds used when resolving cleared anomaly episodes."
  @spec flap_window_seconds() :: pos_integer()
  def flap_window_seconds, do: @flap_window_seconds

  @doc "Advisory lock key prefix for inventory vulnerability lifecycle transitions."
  @spec inventory_lock_prefix() :: String.t()
  def inventory_lock_prefix, do: @inventory_lock_prefix

  @doc "Advisory lock key for a single inventory finding."
  @spec inventory_lock_key(String.t()) :: String.t()
  def inventory_lock_key(finding_id) when is_binary(finding_id) do
    @inventory_lock_prefix <> finding_id
  end

  @doc """
  Ranks an existing anomaly episode candidate according to the registry invariant:

    * `0` — currently `"open"` (never resurrect a cleared row while another
      producer holds an open episode on the finding)
    * `1` — exact `episode_uid` match
    * `2` — other match within the #{@flap_window_seconds}s flap window
  """
  @spec episode_match_priority(map(), String.t()) :: 0 | 1 | 2
  def episode_match_priority(episode, incoming_episode_uid) when is_map(episode) do
    status = get_field(episode, :status)
    uid = get_field(episode, :episode_uid)

    cond do
      status == "open" -> 0
      uid == incoming_episode_uid -> 1
      true -> 2
    end
  end

  @doc """
  Selects the winning existing episode from candidates using priority
  `open > exact episode_uid > other`, filtered to open rows, exact id matches,
  or rows within the 300-second flap window, breaking ties by newest
  `last_seen_at`.
  """
  @spec select_episode([map()], String.t(), integer()) :: map() | nil
  def select_episode(candidates, incoming_episode_uid, observed_at_s)
      when is_list(candidates) and is_binary(incoming_episode_uid) and is_integer(observed_at_s) do
    cutoff = observed_at_s - @flap_window_seconds

    candidates
    |> Enum.filter(fn ep ->
      get_field(ep, :status) == "open" or
        get_field(ep, :episode_uid) == incoming_episode_uid or
        (get_field(ep, :last_seen_at_s) || 0) >= cutoff
    end)
    |> Enum.sort_by(fn ep ->
      {episode_match_priority(ep, incoming_episode_uid), -(get_field(ep, :last_seen_at_s) || 0)}
    end)
    |> List.first()
  end

  @doc """
  Applies an `AnalyticsPredictionInput` payload.

  Rate-guard reservations are buffered in process state during the transaction
  and committed via `:commit_rate_guard_fn` **only after** the transaction
  returns `{:ok, ...}`. Clears (`"clear"`, `"anomaly_clear"`,
  `"anomaly_drift_clear"`, ...) are never rate-limited.

  ## Options

    * `:tx_fn` - `fn fun -> {:ok, value} | {:error, reason} end`
    * `:upsert_episode_fn` - `fn payload, ctx -> {:ok, decision} | {:error, reason} end`
    * `:rate_count_fn` - `fn series_key -> non_neg_integer() end`
    * `:commit_rate_guard_fn` - `fn reservations_map -> :ok end`
    * `:rate_limit_per_hour` - positive integer (default `#{@default_rate_limit_per_hour}`)
  """
  @spec apply_prediction(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_prediction(payload, opts \\ []) when is_map(payload) do
    with {:ok, series_key} <- fetch_required_string(payload, :series_key) do
      transition = normalize_transition(get_field(payload, :transition_kind))
      tx_fn = Keyword.get(opts, :tx_fn, &default_transaction/1)
      upsert_fn = Keyword.get(opts, :upsert_episode_fn, &default_upsert_episode/2)
      rate_count_fn = Keyword.get(opts, :rate_count_fn, fn _key -> 0 end)
      commit_rate_fn = Keyword.get(opts, :commit_rate_guard_fn, fn _res -> :ok end)
      limit = Keyword.get(opts, :rate_limit_per_hour, @default_rate_limit_per_hour)

      prior = Process.get(@rate_reservations_key)
      Process.put(@rate_reservations_key, %{})

      try do
        case tx_fn.(fn ->
               case upsert_fn.(payload, %{
                      series_key: series_key,
                      transition: transition,
                      flap_window_seconds: @flap_window_seconds
                    }) do
                 {:ok, decision} ->
                   emitted? =
                     if transition == "clear" do
                       Map.get(decision, :emit_transition?, true)
                     else
                       allow_rate_guard?(series_key, rate_count_fn, limit) and
                         Map.get(decision, :emit_transition?, true)
                     end

                   if emitted? and transition != "clear", do: reserve_rate_guard(series_key)

                   %{
                     series_key: series_key,
                     transition: transition,
                     episode_uid: Map.get(decision, :episode_uid),
                     match_priority: Map.get(decision, :match_priority),
                     emitted?: emitted?
                   }

                 {:error, reason} ->
                   {:error, {:prediction_upsert_failed, reason}}
               end
             end) do
          {:ok, {:error, reason}} ->
            {:error, {:analytics_prediction_failed, reason}}

          {:ok, result} ->
            reservations = Process.get(@rate_reservations_key, %{})
            committed? = map_size(reservations) > 0
            if committed?, do: commit_rate_fn.(reservations)
            {:ok, Map.put(result, :rate_guard_committed?, committed?)}

          {:error, reason} ->
            {:error, {:analytics_prediction_failed, reason}}
        end
      after
        if is_nil(prior),
          do: Process.delete(@rate_reservations_key),
          else: Process.put(@rate_reservations_key, prior)
      end
    end
  end

  @doc """
  Applies an `AnalyticsInventoryInput` payload under the finding advisory lock
  and, after the lock transaction commits, publishes its lifecycle event to
  JetStream `events.>` waiting for PubAck.

  ## Options

    * `:acquire_lock_fn` - `fn lock_key, fun -> {:ok, result} | {:error, reason} end`
    * `:current_fence_fn` - `fn finding_id -> non_neg_integer() | nil end`
    * `:upsert_finding_fn` - `fn payload -> {:ok, finding} | {:error, reason} end`
    * `:publish_event_fn` - `fn subject, event -> :ok | {:ok, :puback} | {:error, reason} end`
  """
  @spec apply_inventory(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_inventory(payload, opts \\ []) when is_map(payload) do
    with {:ok, entity_key} <- fetch_required_string(payload, :entity_key),
         {:ok, finding_id} <- fetch_required_string(payload, :finding_id) do
      incoming_fence = get_field(payload, :version_fence) || 0
      lock_key = inventory_lock_key(finding_id)
      acquire_lock_fn = Keyword.get(opts, :acquire_lock_fn, &default_acquire_lock/2)
      current_fence_fn = Keyword.get(opts, :current_fence_fn, fn _id -> nil end)
      upsert_fn = Keyword.get(opts, :upsert_finding_fn, fn p -> {:ok, p} end)
      publish_fn = Keyword.get(opts, :publish_event_fn, &default_publish_event/2)

      locked =
        acquire_lock_fn.(lock_key, fn ->
          current_fence = current_fence_fn.(finding_id)

          if is_integer(current_fence) and incoming_fence < current_fence do
            {:ok, {:stale_fence, current_fence}}
          else
            with {:ok, finding} <- upsert_fn.(payload), do: {:ok, {:applied, finding}}
          end
        end)

      base = %{entity_key: entity_key, finding_id: finding_id, lock_key: lock_key}

      case locked do
        {:ok, {:stale_fence, current_fence}} ->
          {:ok,
           Map.merge(base, %{
             status: :stale_fence,
             incoming_fence: incoming_fence,
             current_fence: current_fence,
             published?: false
           })}

        {:ok, {:applied, finding}} ->
          event = build_inventory_event(payload, entity_key, finding_id, incoming_fence)

          with :ok <- publish_with_ack(publish_fn, @inventory_lifecycle_subject, event) do
            {:ok,
             Map.merge(base, %{
               status: :applied,
               version_fence: incoming_fence,
               finding: finding,
               published?: true
             })}
          end

        {:error, _} = error ->
          error
      end
    end
  end

  defp allow_rate_guard?(_series_key, _rate_count_fn, limit) when limit <= 0, do: true

  defp allow_rate_guard?(series_key, rate_count_fn, limit) do
    reserved = @rate_reservations_key |> Process.get(%{}) |> Map.get(series_key, 0)
    rate_count_fn.(series_key) + reserved < limit
  end

  defp reserve_rate_guard(series_key) do
    reservations = Process.get(@rate_reservations_key, %{})
    Process.put(@rate_reservations_key, Map.update(reservations, series_key, 1, &(&1 + 1)))
  end

  defp publish_with_ack(publish_fn, subject, event) do
    case publish_fn.(subject, event) do
      :ok -> :ok
      {:ok, _ack} -> :ok
      {:error, reason} -> {:error, {:lifecycle_publish_failed, reason}}
    end
  end

  defp build_inventory_event(payload, entity_key, finding_id, version_fence) do
    %{
      entity_key: entity_key,
      finding_id: finding_id,
      version_fence: version_fence,
      observed_at_ns: get_field(payload, :observed_at_ns),
      payload_json: get_field(payload, :payload_json)
    }
  end

  defp normalize_transition(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> case do
      t
      when t in [
             "clear",
             "cleared",
             "resolved",
             "closed",
             "inactive",
             "anomaly_clear",
             "anomaly_drift_clear"
           ] ->
        "clear"

      t when t in ["open", "anomalous", "anomaly_open", "anomaly_drift_open"] ->
        "open"

      _ ->
        "update"
    end
  end

  defp normalize_transition(_), do: "update"

  defp default_upsert_episode(payload, ctx) do
    {:ok,
     %{
       episode_uid: get_field(payload, :episode_uid) || ctx.series_key,
       match_priority: nil,
       emit_transition?: true
     }}
  end

  defp default_transaction(fun) do
    ServiceRadar.Repo.transaction(fn ->
      case fun.() do
        {:error, reason} -> ServiceRadar.Repo.rollback(reason)
        value -> value
      end
    end)
  end

  defp default_acquire_lock(lock_key, fun) do
    ServiceRadar.Repo.transaction(fn ->
      AdvisoryLocks.acquire_ordered!([{:exclusive, lock_key}])

      case fun.() do
        {:ok, value} -> value
        {:error, reason} -> ServiceRadar.Repo.rollback(reason)
      end
    end)
  end

  defp default_publish_event(_subject, _event), do: {:error, :lifecycle_publisher_not_configured}

  defp fetch_required_string(map, key) do
    case get_field(map, key) do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> {:error, {:missing_required_field, key}}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, {:missing_required_field, key}}
    end
  end

  defp get_field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, Atom.to_string(key))
    end
  end
end
