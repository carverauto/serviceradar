defmodule ServiceRadar.Observability.AnomalyEpisode do
  @moduledoc """
  Bounded lifecycle state for anomaly findings.

  `platform.ocsf_events` remains an append-only transition log; this resource is
  the current episode surface keyed by the producer's deterministic episode UID.
  """

  use Ash.Resource,
    domain: ServiceRadar.Observability,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias ServiceRadar.Observability.SeasonalDisposition.ChronologicalState
  alias ServiceRadar.Repo

  require Ash.Query

  @episode_fields [
    :episode_uid,
    :finding_uid,
    :device_uid,
    :series_key,
    :metric_name,
    :if_index,
    :metric_class,
    :detector,
    :status,
    :severity_id,
    :peak_severity_id,
    :effect_size,
    :peak_score,
    :opened_at,
    :last_seen_at,
    :cleared_at,
    :clear_reason,
    :occurrence_count,
    :reopen_count,
    :producer_version,
    :last_transition,
    :last_payload
  ]

  # finding_uid IS updated on conflict (both here and in the registry's raw
  # SQL): core recomputes it from the canonical device, so a device merge can
  # change it. Keeping the pre-merge hash stranded the row outside both fold
  # arms of the registry's `existing` CTE (they match on finding_uid) and the
  # next edge restart minted a duplicate episode.
  @episode_upsert_fields @episode_fields -- [:episode_uid, :opened_at]

  postgres do
    table "anomaly_episodes"
    repo Repo
    schema "platform"
  end

  code_interface do
    define :get_by_episode_uid, action: :by_episode_uid, args: [:episode_uid]
    define :list_open, action: :open
    define :upsert_episode, action: :upsert
  end

  actions do
    defaults [:read]

    read :by_episode_uid do
      get? true
      argument :episode_uid, :string, allow_nil?: false
      filter expr(episode_uid == ^arg(:episode_uid))
    end

    read :open do
      filter expr(status == "open")
      prepare build(sort: [last_seen_at: :desc])
    end

    create :upsert do
      accept @episode_fields

      upsert? true
      upsert_identity :unique_episode

      upsert_fields @episode_upsert_fields ++ [:updated_at]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()
    read_viewer_plus()
    operator_action(:upsert)
  end

  attributes do
    attribute :episode_uid, :string do
      primary_key? true
      allow_nil? false
      public? true
      description "Deterministic producer episode identity"
    end

    attribute :finding_uid, :string do
      allow_nil? false
      public? true
      description "Stable finding identity shared across episode reopens"
    end

    attribute :device_uid, :string do
      allow_nil? false
      public? true
    end

    attribute :series_key, :string do
      allow_nil? false
      public? true
    end

    attribute :metric_name, :string do
      public? true
    end

    attribute :if_index, :integer do
      public? true
    end

    attribute :metric_class, :string do
      public? true
    end

    attribute :detector, :string do
      allow_nil? false
      public? true
      description "Detector family, for example spike, drift, central_seasonal, or capacity"
    end

    attribute :status, :string do
      allow_nil? false
      default "open"
      public? true
      description "Episode lifecycle status: open, cleared, or stale_closed"
    end

    attribute :severity_id, :integer do
      allow_nil? false
      default 1
      public? true
    end

    attribute :peak_severity_id, :integer do
      allow_nil? false
      default 1
      public? true
    end

    attribute :effect_size, :float do
      public? true
    end

    attribute :peak_score, :float do
      public? true
    end

    attribute :opened_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :last_seen_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :cleared_at, :utc_datetime_usec do
      public? true
    end

    attribute :clear_reason, :string do
      public? true
    end

    attribute :occurrence_count, :integer do
      allow_nil? false
      default 1
      public? true
    end

    attribute :reopen_count, :integer do
      allow_nil? false
      default 0
      public? true
    end

    attribute :producer_version, :string do
      public? true
    end

    attribute :last_transition, :string do
      public? true
    end

    attribute :last_payload, :map do
      allow_nil? false
      default %{}
      public? true
    end

    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_episode, [:episode_uid]
  end

  @doc "Recent host coverage, counted once per series at the latest evaluation for each source."
  def seasonal_coverage(scope) do
    cutoff = DateTime.shift(DateTime.utc_now(), hour: -3)

    query =
      ChronologicalState
      |> Ash.Query.filter(last_evaluated_at >= ^cutoff)
      |> Ash.Query.select([:source, :series_key, :last_evaluated_at, :last_status])

    case Ash.read(query, scope: scope) do
      {:ok, rows} ->
        rows
        |> Enum.group_by(& &1.source)
        |> Enum.map(fn {source, history} ->
          latest = history |> Enum.map(& &1.last_evaluated_at) |> Enum.max(DateTime)

          series =
            history
            |> Enum.filter(&(&1.last_evaluated_at == latest))
            |> Enum.uniq_by(& &1.series_key)

          %{
            source: source,
            last_evaluated_at: DateTime.to_naive(latest),
            total: length(series),
            insufficient: Enum.count(series, &(&1.last_status == "insufficient"))
          }
        end)
        |> Enum.sort_by(& &1.source)

      {:error, _} ->
        []
    end
  end

  @doc "Opening evidence and the most recent transitions for an authorized episode."
  def transitions(uid, scope) when is_binary(uid) do
    with {:ok, %__MODULE__{}} <- get_by_episode_uid(uid, scope: scope),
         {:ok, result} <-
           Repo.query(
             """
             SELECT observed_at, transition, reason, evidence FROM (
               (SELECT * FROM platform.anomaly_transitions WHERE episode_uid = $1 ORDER BY observed_at, id LIMIT 1)
               UNION
               (SELECT * FROM platform.anomaly_transitions WHERE episode_uid = $1 ORDER BY observed_at DESC, id DESC LIMIT 99)
             ) history ORDER BY observed_at, id
             """,
             [uid]
           ) do
      Enum.map(result.rows, fn [at, transition, reason, evidence] ->
        %{observed_at: at, transition: transition, reason: reason, evidence: evidence}
      end)
    else
      _ -> []
    end
  end
end
