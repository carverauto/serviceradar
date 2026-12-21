defmodule ServiceRadar.Camera.InventoryIngestTally do
  @moduledoc """
  Tallies per-descriptor results of one camera inventory payload for
  `ServiceRadar.Camera.InventoryIngestor` and turns them into its
  `PluginResultHandlerOutcome`.

  A failing descriptor does not stop the payload: every other descriptor is still
  ingested, and the outcome is then an error naming each camera that failed
  (`{:error, {:camera_inventory_sync_failed, failures}}`, retryable). Without
  failures, a refusal (an agent-managed device, an invalid update target) wins,
  carrying every refused camera in its metadata (`:refused_cameras`), then a
  payload whose every descriptor lacked an identity is refused, and anything
  else is applied. Refused cameras are logged by camera either way.
  """

  require Logger

  defstruct applied: 0, skipped: 0, refusals: [], failures: []

  @type failure :: %{
          vendor: String.t() | nil,
          vendor_camera_id: String.t() | nil,
          stage: :ingest | :reconcile,
          reason: term()
        }

  @type refusal :: %{
          vendor: String.t() | nil,
          vendor_camera_id: String.t() | nil,
          reason: atom()
        }

  @type t :: %__MODULE__{
          applied: non_neg_integer(),
          skipped: non_neg_integer(),
          refusals: [refusal()],
          failures: [failure()]
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds one descriptor's result. `identity` is its `{vendor, vendor_camera_id}`.
  """
  @spec add(t(), term(), {String.t() | nil, String.t() | nil}) :: t()
  def add(tally, {:applied, :ok}, _identity), do: %{tally | applied: tally.applied + 1}

  def add(tally, {:skipped_missing_identity, _reason}, _identity),
    do: %{tally | skipped: tally.skipped + 1}

  def add(tally, {:error, :agent_managed_source_device}, identity),
    do: refuse(tally, :agent_managed_source_device, identity)

  def add(tally, {:error, {:invalid_camera_update_target, _device, _attrs}}, identity),
    do: refuse(tally, :invalid_camera_update_target, identity)

  def add(tally, {:error, reason}, {vendor, vendor_camera_id}) do
    failure = %{
      vendor: vendor,
      vendor_camera_id: vendor_camera_id,
      stage: :ingest,
      reason: reason
    }

    %{tally | failures: [failure | tally.failures]}
  end

  @doc "Adds failures reported after the descriptor loop (snapshot reconciliation)."
  @spec add_failures(t(), [failure()]) :: t()
  def add_failures(tally, failures),
    do: %{tally | failures: Enum.reverse(failures, tally.failures)}

  @doc "The handler outcome for a payload of `descriptor_count` descriptors."
  @spec outcome(t(), non_neg_integer(), map()) ::
          :ok | {:refused, atom(), map()} | {:error, {:camera_inventory_sync_failed, [failure()]}}
  def outcome(%__MODULE__{} = tally, count, metadata) do
    refusals = Enum.reverse(tally.refusals)
    log_refusals(refusals)
    outcome(tally, refusals, count, metadata)
  end

  defp outcome(%__MODULE__{failures: [_ | _] = failures}, _refusals, _count, _metadata) do
    failures = Enum.reverse(failures)

    Logger.warning("Camera inventory ingest failed for some cameras",
      failed_cameras: Enum.map(failures, &"#{&1.vendor}/#{&1.vendor_camera_id}"),
      reasons: inspect(Enum.map(failures, & &1.reason), limit: 20)
    )

    {:error, {:camera_inventory_sync_failed, failures}}
  end

  defp outcome(_tally, [%{reason: reason} | _] = refusals, _count, metadata),
    do: {:refused, reason, Map.put(metadata, :refused_cameras, refusals)}

  defp outcome(%__MODULE__{applied: 0, skipped: skipped}, [], count, metadata)
       when skipped > 0 and skipped == count,
       do: {:refused, :missing_camera_identity, Map.put(metadata, :skipped_count, skipped)}

  defp outcome(%__MODULE__{}, [], _count, _metadata), do: :ok

  defp refuse(tally, reason, {vendor, vendor_camera_id}) do
    refusal = %{vendor: vendor, vendor_camera_id: vendor_camera_id, reason: reason}
    %{tally | refusals: [refusal | tally.refusals]}
  end

  defp log_refusals([]), do: :ok

  defp log_refusals(refusals) do
    Logger.warning("Camera inventory ingest refused some cameras",
      refused_cameras: Enum.map(refusals, &"#{&1.vendor}/#{&1.vendor_camera_id}: #{&1.reason}")
    )
  end
end
