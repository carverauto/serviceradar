defmodule ServiceRadar.Camera.InventoryIngestTally do
  @moduledoc """
  Tallies per-descriptor results of one camera inventory payload for
  `ServiceRadar.Camera.InventoryIngestor` and turns them into its
  `PluginResultHandlerOutcome`.

  A failing descriptor does not stop the payload: every other descriptor is still
  ingested, and the outcome is then an error naming each camera that failed
  (`{:error, {:camera_inventory_sync_failed, failures}}`, retryable). Without
  failures, a refusal (an agent-managed device, an invalid update target) wins,
  then a payload whose every descriptor lacked an identity is refused, and
  anything else is applied.
  """

  require Logger

  defstruct applied: 0, skipped: 0, refused: nil, failures: []

  @type failure :: %{
          vendor: String.t() | nil,
          vendor_camera_id: String.t() | nil,
          stage: :ingest | :reconcile,
          reason: term()
        }

  @type t :: %__MODULE__{
          applied: non_neg_integer(),
          skipped: non_neg_integer(),
          refused: nil | {:refused, atom(), map()},
          failures: [failure()]
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Adds one descriptor's result. `identity` is its `{vendor, vendor_camera_id}`;
  `metadata` is what a refusal carries.
  """
  @spec add(t(), term(), {String.t() | nil, String.t() | nil}, map()) :: t()
  def add(tally, {:applied, :ok}, _identity, _metadata), do: %{tally | applied: tally.applied + 1}

  def add(tally, {:skipped_missing_identity, _reason}, _identity, _metadata),
    do: %{tally | skipped: tally.skipped + 1}

  def add(tally, {:error, :agent_managed_source_device}, _identity, metadata),
    do: refuse(tally, :agent_managed_source_device, metadata)

  def add(tally, {:error, {:invalid_camera_update_target, _device, _attrs}}, _identity, metadata),
    do: refuse(tally, :invalid_camera_update_target, metadata)

  def add(tally, {:error, reason}, {vendor, vendor_camera_id}, _metadata) do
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
  def outcome(%__MODULE__{failures: [_ | _] = failures}, _count, _metadata) do
    failures = Enum.reverse(failures)

    Logger.warning("Camera inventory ingest failed for some cameras",
      failed_cameras: Enum.map(failures, &"#{&1.vendor}/#{&1.vendor_camera_id}"),
      reasons: inspect(Enum.map(failures, & &1.reason), limit: 20)
    )

    {:error, {:camera_inventory_sync_failed, failures}}
  end

  def outcome(%__MODULE__{refused: {:refused, _, _} = refused}, _count, _metadata), do: refused

  def outcome(%__MODULE__{applied: 0, skipped: skipped}, count, metadata)
      when skipped > 0 and skipped == count,
      do: {:refused, :missing_camera_identity, Map.put(metadata, :skipped_count, skipped)}

  def outcome(%__MODULE__{}, _count, _metadata), do: :ok

  defp refuse(%{refused: nil} = tally, reason, metadata),
    do: %{tally | refused: {:refused, reason, metadata}}

  defp refuse(tally, _reason, _metadata), do: tally
end
