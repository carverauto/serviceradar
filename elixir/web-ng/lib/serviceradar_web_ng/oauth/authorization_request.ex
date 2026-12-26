defmodule ServiceRadarWebNG.OAuth.AuthorizationRequest do
  @moduledoc """
  Validates the parameters of `GET /oauth/authorize`.

  Problems with the client or its redirect URI are reported to the browser.
  Everything after the redirect URI is known to be good goes back to the client.
  """

  alias ServiceRadarWebNG.OAuth.Client
  alias ServiceRadarWebNG.OAuth.Pkce

  @max_device_name_length 120
  @max_login_hint_bytes 254

  @type error ::
          {:error, :client_disabled}
          | {:error, :invalid_request, String.t()}
          | {:error, :redirect, String.t(), String.t(), String.t()}

  @doc """
  Sanitizes an optional OAuth/OIDC `login_hint` parameter for form pre-fill and
  upstream IdP forwarding. Invalid or oversized values are discarded (`nil`).
  """
  @spec sanitize_login_hint(term()) :: String.t() | nil
  def sanitize_login_hint(value) when is_binary(value) do
    trimmed = String.trim(value)

    if byte_size(trimmed) in 1..@max_login_hint_bytes and
         String.printable?(trimmed) and
         not String.match?(trimmed, ~r/[\s\x00-\x1f\x7f]/u) do
      trimmed
    end
  end

  def sanitize_login_hint(_value), do: nil

  @spec validate(map()) :: {:ok, Client.t(), map()} | error()
  def validate(params) do
    with {:ok, client} <- fetch_client(params["client_id"]),
         :ok <- validate_target(client, params),
         {:ok, scope} <- validate_grant_params(client, params),
         {:ok, installation} <- validate_installation(client, params) do
      {:ok, client,
       Map.merge(installation, %{
         "client_id" => client.id,
         "redirect_uri" => params["redirect_uri"],
         "state" => if(is_binary(params["state"]), do: params["state"]),
         "code_challenge" => params["code_challenge"],
         "scope" => scope
       })}
    end
  end

  defp fetch_client(id) do
    with {:ok, client} <- Client.fetch(id),
         {:enabled, true} <- {:enabled, Client.enabled?(client)} do
      {:ok, client}
    else
      :error -> {:error, :invalid_request, "Unsupported client_id"}
      {:enabled, false} -> {:error, :client_disabled}
    end
  end

  defp validate_target(client, params) do
    cond do
      params["response_type"] != "code" ->
        {:error, :invalid_request, "Only response_type=code is supported"}

      not Client.redirect_allowed?(client, params["redirect_uri"]) ->
        {:error, :invalid_request, "redirect_uri is not registered for this client"}

      true ->
        :ok
    end
  end

  defp validate_grant_params(client, params) do
    challenge = params["code_challenge"]

    if params["code_challenge_method"] != "S256" or not is_binary(challenge) or challenge == "" do
      redirect_error(params, "invalid_request", "PKCE S256 code_challenge is required")
    else
      validate_scope(client, params)
    end
  end

  defp validate_scope(client, params) do
    case Client.normalize_scope(client, params["scope"]) do
      {:ok, scope} ->
        if client.required_scope in String.split(scope) do
          {:ok, scope}
        else
          redirect_error(params, "invalid_scope", "scope must include #{client.required_scope}")
        end

      {:error, :invalid_scope} ->
        redirect_error(params, "invalid_scope", "Requested scope is not allowed")
    end
  end

  defp validate_installation(%Client{per_installation?: false}, _params), do: {:ok, %{}}

  # A challenge the token exchange would reject must not get as far as replacing
  # the installation's working sign-in.
  defp validate_installation(%Client{per_installation?: true}, params) do
    with :ok <- challenge_format(params["code_challenge"]),
         {:ok, installation_id} <- cast_uuid(params["installation_id"]),
         {:ok, device_name} <- device_name(params["device_name"]) do
      {:ok, %{"installation_id" => installation_id, "device_name" => device_name}}
    else
      {:invalid, description} -> redirect_error(params, "invalid_request", description)
    end
  end

  defp challenge_format(challenge) do
    if Pkce.challenge_format?(challenge),
      do: :ok,
      else: {:invalid, "code_challenge must be 43 unpadded base64url characters"}
  end

  defp cast_uuid(value) when is_binary(value) and byte_size(value) == 36 do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:invalid, "installation_id must be a UUID"}
    end
  end

  defp cast_uuid(_value), do: {:invalid, "installation_id must be a UUID"}

  defp device_name(value) when is_binary(value) do
    name = String.trim(value)

    # Code points, not graphemes: one grapheme can hold any number of combining marks.
    if name != "" and String.printable?(name) and length(String.codepoints(name)) <= @max_device_name_length do
      {:ok, name}
    else
      {:invalid, "device_name must be 1 to #{@max_device_name_length} printable characters"}
    end
  end

  defp device_name(_value), do: {:invalid, "device_name is required"}

  defp redirect_error(params, error, description) do
    {:error, :redirect, params["redirect_uri"], error, description}
  end
end
