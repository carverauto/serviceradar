defmodule ServiceRadarWebNGWeb.Plugs.RejectScopedClientToken do
  @moduledoc """
  Rejects valid scoped client bearer tokens (`rum_session_summary` and
  `docs_search`) with 403 on every route that goes through it. Their own routes,
  `POST /api/v1/rum/session-summary` and `POST /api/v1/docs/search`, and
  `POST /oauth/token` use pipelines without this plug.

  Requests without such a token pass through unchanged, so routes that allow
  anonymous callers or authorize by other means keep working.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Plugs.RumSessionSummaryAuth

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- RumSessionSummaryAuth.extract_bearer_token(conn),
         {:ok, _claims} <- Guardian.verify_scoped_client_token(token) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(
        403,
        Jason.encode!(%{
          error: "insufficient_scope",
          message: "Token scope does not permit this API action"
        })
      )
      |> halt()
    else
      _ -> conn
    end
  end
end
