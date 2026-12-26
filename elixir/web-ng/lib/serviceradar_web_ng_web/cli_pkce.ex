defmodule ServiceRadarWebNGWeb.CliPkce do
  @moduledoc """
  Request checks for `serviceradar-cli auth login --web`.

  The CLI sends `GET /api/v1/cli/auth/authorize` and then exchanges the
  returned code at `POST /api/v1/cli/auth/token`. The redirect is only
  allowed to be the CLI's own loopback callback, `http://127.0.0.1:<port>/cli/auth/callback`.
  """

  alias Palisade.PKCE
  alias Palisade.RedirectOrigin

  @callback_path "/cli/auth/callback"
  @registered_loopback_uris ["http://127.0.0.1:80#{@callback_path}"]
  @client_id "serviceradar-cli"
  @challenge ~r/\A[A-Za-z0-9_-]{43}\z/

  def client_id, do: @client_id

  @doc """
  Returns `{:ok, request}` for a valid authorization request,
  `{:error, :invalid_scope}` for disallowed or device-only scopes,
  and `{:error, :invalid_request}` for malformed requests.
  """
  def validate_authorize(params, allowed_scopes) when is_map(params) and is_list(allowed_scopes) do
    with :ok <- equals(params["response_type"], "code"),
         :ok <- equals(params["client_id"], @client_id),
         :ok <- equals(params["code_challenge_method"], "S256"),
         :ok <- challenge(params["code_challenge"]),
         :ok <- redirect_uri(params["redirect_uri"]),
         :ok <- state(params["state"]),
         :ok <- scope(params["scope"], allowed_scopes) do
      {:ok,
       %{
         client_id: @client_id,
         redirect_uri: params["redirect_uri"],
         code_challenge: params["code_challenge"],
         scope: params["scope"],
         state: params["state"]
       }}
    end
  end

  def validate_authorize(_, _), do: {:error, :invalid_request}

  def redirect_uri(uri) when is_binary(uri) do
    case RedirectOrigin.validate_redirect_uri(
           uri,
           @registered_loopback_uris,
           allow_loopback_ephemeral_port: true
         ) do
      {:ok, _uri} -> :ok
      {:error, _reason} -> {:error, :invalid_request}
    end
  end

  def redirect_uri(_), do: {:error, :invalid_request}

  @doc """
  Compares a stored S256 challenge with the verifier the CLI sends back.
  """
  def challenge_matches?(challenge, verifier) do
    PKCE.valid_s256?(verifier, challenge)
  end

  defp challenge(value) when is_binary(value) do
    if Regex.match?(@challenge, value), do: :ok, else: {:error, :invalid_request}
  end

  defp challenge(_), do: {:error, :invalid_request}

  defp state(value) when is_binary(value) and value != "" and byte_size(value) <= 256, do: :ok
  defp state(_), do: {:error, :invalid_request}

  def supports_scopes?(scopes), do: "ansible.operate" not in scopes

  defp scope(value, allowed) when is_binary(value) and value != "" do
    requested = String.split(value, ~r/[\s,]+/, trim: true)

    if requested != [] and supports_scopes?(requested) and Enum.all?(requested, &(&1 in allowed)) do
      :ok
    else
      {:error, :invalid_scope}
    end
  end

  defp scope(_, _), do: {:error, :invalid_request}

  defp equals(value, expected) when value == expected, do: :ok
  defp equals(_, _), do: {:error, :invalid_request}
end
