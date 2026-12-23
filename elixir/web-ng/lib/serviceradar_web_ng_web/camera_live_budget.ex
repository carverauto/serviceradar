defmodule ServiceRadarWebNGWeb.CameraLiveBudget do
  @moduledoc """
  The viewer's live camera budget (`ServiceRadar.Camera.LiveBudget`) as the web
  pages, the relay API and the dashboard host use it.
  """

  alias ServiceRadar.Camera.LiveBudget

  @refused "You are already watching as many live cameras as you are allowed. Close one to open another."

  @doc "The message shown when opening another live camera is refused."
  @spec refused_message() :: String.t()
  def refused_message, do: @refused

  @spec status(term()) :: {:ok, LiveBudget.status()} | {:error, term()}
  def status(scope), do: budget().status(scope)

  @spec hold(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def hold(scope, relay_session_id, viewer_id), do: budget().hold(scope, relay_session_id, viewer_id)

  @spec release(term(), String.t(), String.t()) :: :ok | {:error, term()}
  def release(scope, relay_session_id, viewer_id), do: budget().release(scope, relay_session_id, viewer_id)

  defp budget, do: Application.get_env(:serviceradar_web_ng, :camera_live_budget, LiveBudget)
end
