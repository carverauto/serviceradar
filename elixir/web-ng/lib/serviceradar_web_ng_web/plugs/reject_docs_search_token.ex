defmodule ServiceRadarWebNGWeb.Plugs.RejectDocsSearchToken do
  @moduledoc """
  Rejects valid `docs_search` bearer tokens with 403 on every route except
  `POST /api/v1/docs/search` and `POST /oauth/token`.

  Requests without such a token pass through unchanged, so routes that allow
  anonymous callers or authorize by other means keep working.
  """

  @behaviour Plug

  import Plug.Conn

  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNGWeb.Plugs.DocsSearchAuth

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    with {:ok, token} <- DocsSearchAuth.extract_bearer_token(conn),
         {:ok, _claims} <- Guardian.verify_docs_search_token(token) do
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
