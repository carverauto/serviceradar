defmodule ServiceRadar.DeclarativeChecks.DeclarativeCheckEdgeObservation do
  @moduledoc """
  Latest Edge branch signal observation (`platform.declarative_check_edge_observations`)
  for Hybrid Edge + Core declarative checks (`1.3`, Decision 4).

  Keyed by `(check_id, node_id, target_key, agent_id)`. Read by `CoreEvaluationWorker`
  and `DecisionTableEvaluator` with per-input `max_age_seconds` staleness enforcement.
  """

  use Ash.Resource,
    domain: ServiceRadar.DeclarativeChecks,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Ash.Error.Forbidden
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.DeclarativeChecks.DeclarativeCheck
  alias ServiceRadar.Policies.Checks.ActorHasPermission
  alias ServiceRadar.Repo

  require Ash.Query

  @view_check {ActorHasPermission, permission: "declarative_checks.view"}
  @manage_check {ActorHasPermission, permission: "declarative_checks.manage"}
  @evaluate_check {ActorHasPermission, permission: "declarative_checks.evaluate"}

  @system_actor SystemActor.system(:declarative_check_edge_observations)

  @upsert_fields [
    :check_id,
    :node_id,
    :target_key,
    :device_uid,
    :agent_id,
    :status,
    :value,
    :payload,
    :duration_ms,
    :observed_at
  ]

  postgres do
    table "declarative_check_edge_observations"
    repo Repo
    schema "platform"

    identity_index_names unique_observation: "declarative_check_edge_observations_uidx"

    custom_indexes do
      index [:check_id, :target_key], name: "declarative_check_edge_observations_target_idx"

      index [:device_uid],
        name: "declarative_check_edge_observations_device_uid_idx",
        where: "device_uid IS NOT NULL"
    end

    references do
      reference :check,
        on_delete: :delete,
        name: "declarative_check_edge_observations_check_id_fkey"
    end

    check_constraints do
      check_constraint :payload, "declarative_check_edge_observations_valid",
        check: """
        btrim(node_id) <> '' AND
        btrim(target_key) <> '' AND
        btrim(agent_id) <> '' AND
        status IN ('healthy', 'degraded', 'down', 'unknown') AND
        octet_length(payload::text) <= 16384
        """
    end
  end

  code_interface do
    define :list_by_check, action: :by_check, args: [:check_id]
    define :list_by_device, action: :by_device, args: [:device_uid]
    define :upsert_observation, action: :upsert
  end

  actions do
    defaults [:read, :destroy]

    read :by_check do
      argument :check_id, :uuid, allow_nil?: false
      filter expr(check_id == ^arg(:check_id))
      prepare build(sort: [observed_at: :desc])
    end

    read :by_device do
      argument :device_uid, :string, allow_nil?: false
      filter expr(device_uid == ^arg(:device_uid))
    end

    create :upsert do
      primary? true
      accept @upsert_fields
      upsert? true
      upsert_identity :unique_observation

      upsert_fields [
        :device_uid,
        :status,
        :value,
        :payload,
        :duration_ms,
        :observed_at,
        :updated_at
      ]
    end

    update :reassign_device do
      accept [:device_uid, :target_key]
    end
  end

  policies do
    import ServiceRadar.Policies

    system_bypass()

    policy action_type(:read) do
      authorize_if @view_check
      authorize_if @manage_check
      authorize_if @evaluate_check
    end

    policy action_type([:create, :update, :destroy]) do
      authorize_if @manage_check
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :check_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :node_id, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 128
    end

    attribute :target_key, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
    end

    attribute :device_uid, :string do
      allow_nil? true
      public? true
    end

    attribute :agent_id, :string do
      allow_nil? false
      public? true
      constraints min_length: 1, max_length: 255
    end

    attribute :status, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:healthy, :degraded, :down, :unknown]
    end

    attribute :value, :string do
      allow_nil? true
      public? true
    end

    attribute :payload, :map do
      allow_nil? false
      default %{}
      public? true
    end

    attribute :duration_ms, :integer do
      allow_nil? true
      public? true
      constraints min: 0
    end

    attribute :observed_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    create_timestamp :inserted_at, public?: true
    update_timestamp :updated_at, public?: true
  end

  relationships do
    belongs_to :check, DeclarativeCheck do
      allow_nil? false
      public? true
      define_attribute? false
      source_attribute :check_id
    end
  end

  identities do
    identity :unique_observation, [:check_id, :node_id, :target_key, :agent_id]
  end

  @doc """
  Reassigns or deduplicates `DeclarativeCheckEdgeObservation` rows from `from_uid`
  onto `to_uid` during a DIRE device identity merge (`1.3`).
  """
  @spec reassign_device(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def reassign_device(from_uid, to_uid, opts \\ [])
      when is_binary(from_uid) and is_binary(to_uid) and is_list(opts) do
    case reassign_device_with_count(from_uid, to_uid, opts) do
      {:ok, _count} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc """
  Reassigns or deduplicates `DeclarativeCheckEdgeObservation` rows from
  `from_uid` onto `to_uid` and returns `{:ok, processed_count}` for the source
  rows updated or destroyed.
  """
  @spec reassign_device_with_count(String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def reassign_device_with_count(from_uid, to_uid, opts \\ [])
      when is_binary(from_uid) and is_binary(to_uid) and is_list(opts) do
    case reassign_device_with_ids(from_uid, to_uid, opts) do
      {:ok, ids} -> {:ok, length(ids)}
      {:error, _} = err -> err
    end
  end

  @doc """
  Reassigns or deduplicates `DeclarativeCheckEdgeObservation` rows matching
  either `device_uid == from_uid` or `target_key == "device:<from_uid>"` and
  returns `{:ok, affected_ids}` for the source rows updated or destroyed.
  """
  @spec reassign_device_with_ids(String.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, term()}
  def reassign_device_with_ids(from_uid, to_uid, opts \\ [])
      when is_binary(from_uid) and is_binary(to_uid) and is_list(opts) do
    actor = Keyword.get(opts, :actor, @system_actor)

    with :ok <- authorize_reassign(actor) do
      if from_uid == to_uid do
        {:ok, []}
      else
        Repo.transaction(fn ->
          with {:ok, rows} <- load_locked_device_rows(from_uid, Keyword.get(opts, :ids), actor),
               {:ok, ids} <- repoint_observations(rows, from_uid, to_uid, actor) do
            ids
          else
            {:error, err} -> Repo.rollback(err)
          end
        end)
      end
    end
  end

  defp authorize_reassign(actor) do
    if Ash.can?({__MODULE__, :reassign_device}, actor, maybe_is: false) and
         Ash.can?({__MODULE__, :destroy}, actor, maybe_is: false) do
      :ok
    else
      {:error, Forbidden.exception([])}
    end
  end

  defp load_locked_device_rows(_from_uid, [], _actor), do: {:ok, []}

  defp load_locked_device_rows(from_uid, ids, actor) do
    device_target_key = "device:#{from_uid}"

    lock_result =
      case ids do
        nil ->
          Repo.query(
            """
            SELECT id::text
            FROM platform.declarative_check_edge_observations
            WHERE (device_uid = $1 OR target_key = $2)
            ORDER BY id ASC
            FOR UPDATE
            """,
            [from_uid, device_target_key]
          )

        list when is_list(list) ->
          Repo.query(
            """
            SELECT id::text
            FROM platform.declarative_check_edge_observations
            WHERE (device_uid = $1 OR target_key = $2)
              AND id = ANY($3::text[]::uuid[])
            ORDER BY id ASC
            FOR UPDATE
            """,
            [from_uid, device_target_key, list]
          )
      end

    case lock_result do
      {:ok, %{rows: []}} ->
        {:ok, []}

      {:ok, %{rows: rows}} ->
        locked_ids = Enum.map(rows, fn [id] -> id end)

        __MODULE__
        |> Ash.Query.for_read(:read, %{}, actor: actor)
        |> Ash.Query.filter(
          (device_uid == ^from_uid or target_key == ^device_target_key) and id in ^locked_ids
        )
        |> Ash.Query.sort(id: :asc)
        |> Ash.read(actor: actor)

      {:error, _} = err ->
        err
    end
  end

  defp repoint_observations(rows, from_uid, to_uid, actor) do
    device_target_key = "device:#{from_uid}"

    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc_ids} ->
      next_device_uid = if row.device_uid == from_uid, do: to_uid, else: row.device_uid
      target_key = next_target_key(row.target_key, from_uid, to_uid)

      query =
        __MODULE__
        |> Ash.Query.for_read(:read, %{}, actor: actor)
        |> Ash.Query.filter(
          id != ^row.id and check_id == ^row.check_id and node_id == ^row.node_id and
            target_key == ^target_key and agent_id == ^row.agent_id
        )

      case Ash.read_one(query, actor: actor) do
        {:ok, %{__struct__: __MODULE__}} ->
          case Repo.query(
                 """
                 DELETE FROM platform.declarative_check_edge_observations
                 WHERE id = $1::text::uuid
                   AND (device_uid = $2 OR target_key = $3)
                 """,
                 [row.id, from_uid, device_target_key]
               ) do
            {:ok, %{num_rows: 0}} -> {:cont, {:ok, acc_ids}}
            {:ok, %{num_rows: _deleted}} -> {:cont, {:ok, [row.id | acc_ids]}}
            {:error, err} -> {:halt, {:error, err}}
          end

        _ ->
          case Repo.query(
                 """
                 UPDATE platform.declarative_check_edge_observations
                 SET device_uid = $2,
                     target_key = $3,
                     updated_at = (now() AT TIME ZONE 'utc')
                 WHERE id = $1::text::uuid
                   AND (device_uid = $4 OR target_key = $5)
                 """,
                 [row.id, next_device_uid, target_key, from_uid, device_target_key]
               ) do
            {:ok, %{num_rows: 0}} -> {:cont, {:ok, acc_ids}}
            {:ok, %{num_rows: _updated_count}} -> {:cont, {:ok, [row.id | acc_ids]}}
            {:error, err} -> {:halt, {:error, err}}
          end
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      {:error, _} = err -> err
    end
  end

  defp next_target_key(target_key, from_uid, to_uid) do
    if target_key == "device:#{from_uid}", do: "device:#{to_uid}", else: target_key
  end
end
