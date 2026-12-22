defmodule ServiceRadarWebNGWeb.CameraArchiveAccess do
  @moduledoc """
  Fresh recording permission and scoped camera access shared by HTTP and LiveView.

  Sources are read as the caller with `:recorded`, which is limited to the cameras
  whose recordings the caller may view and includes retired (removed) ones: their
  recordings stay reachable until retention removes them. A camera outside the
  caller's access is not found, exactly like one that does not exist.
  """

  alias ServiceRadar.Camera.Source
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.CameraAccess

  require Ash.Query

  def source(scope, source_id) do
    with {:ok, scope} <- authorize(scope),
         {:ok, source_id} <- cast_id(source_id),
         {:ok, source} <- read_source(scope, source_id) do
      {:ok, scope, source}
    end
  end

  def recording(scope, source_id, block_id) do
    with {:ok, scope} <- authorize(scope),
         {:ok, source_id} <- cast_id(source_id),
         {:ok, block_id} <- cast_id(block_id),
         {:ok, _source} <- read_source(scope, source_id) do
      {:ok, scope, source_id, block_id}
    end
  end

  defp authorize(%Scope{user: user} = scope) when not is_nil(user), do: CameraAccess.authorize_recordings(scope)

  defp authorize(_), do: {:error, :unauthorized}

  defp read_source(scope, source_id) do
    query = Source |> Ash.Query.for_read(:recorded, %{}, scope: scope) |> Ash.Query.filter(id == ^source_id)

    with {:ok, source} <- Ash.read_one(query, scope: scope) do
      if source, do: {:ok, source}, else: {:error, :recording_block_not_found}
    end
  end

  defp cast_id(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_id}
    end
  end
end
