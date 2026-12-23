defmodule ServiceRadar.Camera.PtzTarget do
  @moduledoc """
  The camera a PTZ session controls: how its agent addresses it, whether it can
  be controlled now, and who may do so. Holds no address and no credential.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.Access
  alias ServiceRadar.Camera.PtzCapabilities
  alias ServiceRadar.Camera.Source

  @enforce_keys [:camera_source_id]
  defstruct [
    :camera_source_id,
    :agent_id,
    :plugin_assignment_id,
    :vendor_camera_id,
    :ptz_capabilities,
    :retired_at,
    :missing_since,
    device_group_ids: []
  ]

  @type t :: %__MODULE__{}

  @doc "Reads the camera as the system; `authorize/2` decides who may use it."
  @spec load(String.t()) :: {:ok, t()} | {:error, :not_found | :unavailable}
  def load(camera_source_id) do
    case Source.get_by_id(camera_source_id,
           actor: SystemActor.system(:camera_ptz_session),
           load: [:device_group_memberships],
           not_found_error?: false
         ) do
      {:ok, %Source{} = source} -> {:ok, from_source(source)}
      {:ok, nil} -> {:error, :not_found}
      {:error, _error} -> {:error, :unavailable}
    end
  end

  @doc """
  Whether `actor` may move the camera: `devices.cameras.ptz.control` and live
  view, each fleet-wide or through one of the camera's device groups. Reads the
  cached authorization context, so a revoked grant applies to the next call.
  """
  @spec authorize(term(), t()) :: :ok | {:error, :forbidden}
  def authorize(actor, %__MODULE__{} = target) do
    if viewable?(actor, target) and
         Access.covers?(actor, Access.ptz_permission(), target.device_group_ids),
       do: :ok,
       else: {:error, :forbidden}
  end

  @doc "Whether `actor` may view the camera live."
  @spec viewable?(term(), t()) :: boolean()
  def viewable?(actor, %__MODULE__{device_group_ids: ids}),
    do: Access.covers?(actor, Access.view_permission(), ids)

  @doc "Whether the camera itself can be controlled, or why not."
  @spec controllable(t()) ::
          :ok
          | {:error,
             :camera_retired
             | :camera_missing
             | :ptz_unsupported
             | :assignment_not_found
             | :agent_offline}
  def controllable(%__MODULE__{} = target) do
    cond do
      target.retired_at -> {:error, :camera_retired}
      target.missing_since -> {:error, :camera_missing}
      not PtzCapabilities.ptz?(target) -> {:error, :ptz_unsupported}
      is_nil(target.plugin_assignment_id) -> {:error, :assignment_not_found}
      is_nil(target.agent_id) -> {:error, :agent_offline}
      true -> :ok
    end
  end

  defp from_source(source) do
    %__MODULE__{
      camera_source_id: source.id,
      agent_id: source.assigned_agent_id,
      plugin_assignment_id: source.discovery_assignment_id,
      vendor_camera_id: source.vendor_camera_id,
      ptz_capabilities: source.ptz_capabilities,
      retired_at: source.retired_at,
      missing_since: source.missing_since,
      device_group_ids: Enum.map(source.device_group_memberships, & &1.device_group_id)
    }
  end
end
