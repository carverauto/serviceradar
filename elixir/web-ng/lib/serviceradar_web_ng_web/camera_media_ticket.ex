defmodule ServiceRadarWebNGWeb.CameraMediaTicket do
  @moduledoc """
  The ticket a phone's video player uses to fetch one window of a camera's recordings.

  A player cannot send the app's access token with every request it makes, so the app
  gets a ticket for one camera and window and the URLs carry it. The ticket is a
  Guardian token of its own type, which every other route refuses. It names the
  user and the sign-in (`McpOAuthGrant`) it was issued under: a revoked sign-in, a
  user who is no longer active and a user whose tokens were revoked are refused as
  they are for the access token, and an account or sign-in that cannot be read is
  unavailable rather than refused. A sign-in made with a password
  must also still be permitted, because the app's token may run out before the ticket.

  It proves who is asking and for which window. Whether that user may see the
  camera's recordings is checked when they are read.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Identity.McpOAuthGrant
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Auth.Guardian
  alias ServiceRadarWebNG.OAuth.SignInRule

  @actor SystemActor.system(:camera_media_ticket)
  @token_type "camera_media"
  @ttl {15, :minute}

  @type window :: %{
          camera_source_id: String.t(),
          stream_profile_id: String.t() | nil,
          from_us: non_neg_integer(),
          to_us: pos_integer()
        }

  @spec issue(User.t(), String.t(), window()) :: {:ok, String.t(), DateTime.t()} | {:error, term()}
  def issue(%User{} = user, grant_id, window) when is_binary(grant_id) do
    claims = %{
      "grant_id" => grant_id,
      "camera" => window.camera_source_id,
      "from_us" => window.from_us,
      "to_us" => window.to_us
    }

    # Omit a nil profile: JOSE decodes JSON null as :null, not nil.
    claims =
      case window.stream_profile_id do
        nil -> claims
        profile -> Map.put(claims, "profile", profile)
      end

    with {:ok, ticket, %{"exp" => expires_at}} <-
           Guardian.encode_and_sign(user, claims, token_type: @token_type, ttl: @ttl) do
      {:ok, ticket, DateTime.from_unix!(expires_at)}
    end
  end

  @doc """
  The user and window of a ticket for this camera. `:unavailable` means that the
  sign-in could not be read, so the ticket may still be good.
  """
  @spec verify(term(), String.t()) :: {:ok, User.t(), window()} | {:error, :refused | :unavailable}
  def verify(ticket, camera_source_id) when is_binary(ticket) do
    with {:ok, %{"sub" => "user:" <> user_id, "grant_id" => grant_id} = claims} when is_binary(grant_id) <-
           Guardian.decode_and_verify(ticket, %{"camera" => camera_source_id}, token_type: @token_type),
         {:ok, user} <- active_user(user_id),
         :ok <- check_sign_in(grant_id, user) do
      {:ok, user,
       %{
         camera_source_id: claims["camera"],
         stream_profile_id: claims["profile"],
         from_us: claims["from_us"],
         to_us: claims["to_us"]
       }}
    else
      # Guardian returns an exception raised by the lookup as the reason.
      {:error, reason}
      when reason in [:grant_unavailable, :revocation_unavailable, :user_unavailable] or is_exception(reason) ->
        {:error, :unavailable}

      _refused ->
        {:error, :refused}
    end
  end

  def verify(_missing, _camera_source_id), do: {:error, :refused}

  defp active_user(user_id) do
    case User.get_by_id(user_id, actor: @actor, not_found_error?: false) do
      {:ok, %User{status: :active} = user} -> {:ok, user}
      {:ok, _inactive_or_missing} -> {:error, :user_inactive}
      {:error, _reason} -> {:error, :user_unavailable}
    end
  end

  # Settings that cannot be read end nothing.
  defp check_sign_in(grant_id, user) do
    case McpOAuthGrant.get_by_id(grant_id, actor: @actor, not_found_error?: false) do
      {:ok, %McpOAuthGrant{revoked_at: nil} = grant} ->
        if SignInRule.grant(grant, user, SignInRule.settings(grant)) == :deny do
          {:error, :local_login_denied}
        else
          :ok
        end

      {:ok, _revoked_or_missing} ->
        {:error, :grant_revoked}

      {:error, _reason} ->
        {:error, :grant_unavailable}
    end
  end
end
