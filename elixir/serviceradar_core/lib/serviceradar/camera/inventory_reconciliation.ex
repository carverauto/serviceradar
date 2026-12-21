defmodule ServiceRadar.Camera.InventoryReconciliation do
  @moduledoc """
  Retires cameras that complete vendor snapshots no longer report (OpenSpec
  `add-camera-walls-and-dashboard-catalog`, design D2 writer 3).

  A plugin declares a result complete for its assignment with
  `"inventory_complete": true` (on the result or in its `details`). Only such a
  result, and only for the assignment in its host-stamped provenance, can change
  the lifecycle of a source it omits:

    * an active source the assignment last reported is marked missing;
    * a source missing longer than the grace window
      (`DeviceCleanupSettings.camera_missing_grace_hours`, default 24) is retired
      as `vendor_removed`. The window is evaluated when a complete snapshot
      arrives, against that snapshot's observation time.

  A complete snapshot that names no camera changes nothing: an API or parse change
  is far likelier than every camera being gone, and trusting it would retire the
  whole assignment once the grace window passed.

  Retired sources are never touched here, so an omission cannot override a
  `device_deleted` or `operator_removed` retirement. A source reported again is
  reactivated by `ServiceRadar.Camera.RetiredSourceObservation.settle/4`, from any
  result, complete or not.
  """

  alias ServiceRadar.Camera.Lifecycle
  alias ServiceRadar.Camera.Source
  alias ServiceRadar.Inventory.DeviceCleanupSettings

  require Ash.Query
  require Logger

  @default_grace_hours 24

  @type identity :: {String.t() | nil, String.t() | nil}
  @type failure :: %{
          vendor: String.t(),
          vendor_camera_id: String.t(),
          stage: :reconcile,
          reason: term()
        }

  @doc """
  Reconciles the sources of `assignment_id` against the identities a complete
  snapshot reported. Returns the cameras whose transition failed; the rest are
  applied.

  `opts`: `:actor` (a system actor) and `:now` (the snapshot's observation time).
  """
  @spec reconcile(String.t(), [identity()], keyword()) :: {:ok, [failure()]} | {:error, term()}
  def reconcile(assignment_id, reported, opts) when is_binary(assignment_id) do
    case Enum.filter(reported, &named?/1) do
      [] ->
        Logger.warning("Ignoring complete camera inventory snapshot that names no camera",
          assignment_id: assignment_id
        )

        {:ok, []}

      named ->
        reconcile_named(assignment_id, MapSet.new(named), opts)
    end
  end

  defp reconcile_named(assignment_id, reported, opts) do
    actor = Keyword.fetch!(opts, :actor)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    with {:ok, sources} <- unretired_sources(assignment_id, actor) do
      grace_cutoff = DateTime.shift(now, hour: -grace_hours(actor))

      failures =
        sources
        |> Enum.reject(&MapSet.member?(reported, {&1.vendor, &1.vendor_camera_id}))
        |> Enum.flat_map(&omit(&1, now, grace_cutoff, actor))

      {:ok, failures}
    end
  end

  defp named?({vendor, camera_id}), do: is_binary(vendor) and is_binary(camera_id)
  defp named?(_identity), do: false

  @doc "The grace window, in hours, from the deployment's cleanup settings."
  @spec grace_hours(map()) :: pos_integer()
  def grace_hours(actor) do
    case DeviceCleanupSettings.get_settings(actor: actor) do
      {:ok, %DeviceCleanupSettings{camera_missing_grace_hours: hours}} when is_integer(hours) ->
        hours

      _no_settings ->
        @default_grace_hours
    end
  end

  defp omit(%Source{missing_since: nil} = source, now, _cutoff, actor),
    do: transition(source, :mark_missing, %{at: now}, actor)

  defp omit(%Source{missing_since: missing_since} = source, now, cutoff, actor) do
    if DateTime.after?(missing_since, cutoff),
      do: [],
      else: transition(source, :retire, %{reason: "vendor_removed", at: now}, actor)
  end

  defp transition(source, action, args, actor) do
    source
    |> Ash.Changeset.for_update(action, Map.put(args, :changed_by, Lifecycle.label(actor)),
      actor: actor
    )
    |> Ash.update()
    |> case do
      {:ok, _source} ->
        []

      {:error, reason} ->
        Logger.warning("Camera snapshot reconciliation failed",
          camera_source_id: source.id,
          action: action,
          reason: inspect(reason)
        )

        [
          %{
            vendor: source.vendor,
            vendor_camera_id: source.vendor_camera_id,
            stage: :reconcile,
            reason: reason
          }
        ]
    end
  end

  defp unretired_sources(assignment_id, actor) do
    Source
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(discovery_assignment_id == ^assignment_id and is_nil(retired_at))
    |> Ash.read()
  end
end
