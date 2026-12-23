defmodule ServiceRadarWebNGWeb.Api.CameraLiveBudgetController do
  @moduledoc """
  The signed-in user's live camera budget: how many live sessions they may hold
  across all their tabs, and how many they hold now.
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.CameraLiveBudget

  action_fallback ServiceRadarWebNGWeb.Api.FallbackController

  def show(conn, _params) do
    with {:ok, scope} <- viewer_scope(conn),
         {:ok, budget} <- CameraLiveBudget.status(scope) do
      json(conn, %{data: Map.take(budget, [:limit, :in_use, :available])})
    end
  end

  defp viewer_scope(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        if RBAC.can?(scope, "devices.cameras.view"), do: {:ok, scope}, else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
    end
  end
end
