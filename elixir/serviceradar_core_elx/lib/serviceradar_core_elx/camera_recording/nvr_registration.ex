defmodule ServiceRadarCoreElx.CameraRecording.NVRRegistration do
  @moduledoc """
  What live capture and later reconciliation must state identically about a
  reserved block: the header that names it to the NVR, and the policy attributes
  it is cataloged under.
  """

  alias ServiceRadar.Camera.RecordingBlock

  @doc "The NVR ingest and recovery header of one reserved block."
  @spec wire_header(String.t(), String.t(), struct()) :: map()
  def wire_header(storage_id, recovery_generation, block) do
    base = %{
      "version" => 1,
      "storage_id" => storage_id,
      "recovery_generation" => recovery_generation,
      "identity" => block |> RecordingBlock.identity() |> Map.delete("clock"),
      "clock_epoch" => block.clock["clock_epoch"]
    }

    case block.clock["utc_mapping"] do
      %{} = mapping -> Map.put(base, "utc_mapping", mapping)
      _ -> base
    end
  end

  @doc "Catalog attributes of a camera's recording policy; without one, the block stays local."
  @spec policy_attrs(map() | nil) :: map()
  def policy_attrs(%{id: id, storage: storage}), do: %{policy_id: id, policy_storage: storage}
  def policy_attrs(nil), do: %{policy_storage: :local_only}
end
