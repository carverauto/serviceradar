defmodule ServiceRadarWebNGWeb.Api.FallbackController do
  @moduledoc """
  Fallback controller for API error handling.

  Translates error tuples into appropriate HTTP responses.

  ## Ash Error Handling

  This controller handles Ash framework errors with appropriate HTTP status codes:

  - `Ash.Error.Forbidden` -> 403 Forbidden (policy authorization failure)
  - `Ash.Error.Invalid` -> 422 Unprocessable Entity (validation errors)
  - `Ash.Error.Query.NotFound` -> 404 Not Found

  Error messages are sanitized to prevent information leakage about
  authorization policies or internal state.
  """

  use ServiceRadarWebNGWeb, :controller

  alias Ash.Error.Forbidden
  alias Ash.Error.Invalid
  alias ServiceRadarWebNGWeb.AuthorizationAudit

  require Logger

  def call(conn, {:error, :not_found}) do
    conn
    |> put_status(:not_found)
    |> put_view(json: ServiceRadarWebNGWeb.ErrorJSON)
    |> render(:"404")
  end

  def call(conn, {:error, :unauthorized}) do
    conn
    |> put_status(:unauthorized)
    |> put_view(json: ServiceRadarWebNGWeb.ErrorJSON)
    |> render(:"401")
  end

  def call(conn, {:error, :forbidden}) do
    conn
    |> put_status(:forbidden)
    |> put_view(json: ServiceRadarWebNGWeb.ErrorJSON)
    |> render(:"403")
  end

  def call(conn, {:error, :precondition_required}) do
    conn
    |> put_status(428)
    |> json(%{error: "precondition_required", message: "Send the resource ETag in If-Match"})
  end

  def call(conn, {:error, :invalid_precondition}) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: "invalid_precondition", message: "If-Match must contain one resource ETag"})
  end

  def call(conn, {:error, :conflict}) do
    conn
    |> put_status(:conflict)
    |> json(%{error: "conflict", message: "The resource changed; refresh and review the current configuration"})
  end

  def call(conn, {:error, :credential_in_use}) do
    conn
    |> put_status(:conflict)
    |> json(%{error: "credential_in_use", message: "Remove credential usage before deleting it"})
  end

  def call(conn, {:error, reason}) when reason in [:idempotency_conflict, :idempotency_in_progress] do
    conn |> put_status(:conflict) |> json(%{error: Atom.to_string(reason)})
  end

  def call(conn, {:error, :idempotency_resource_deleted}) do
    conn |> put_status(:gone) |> json(%{error: "idempotency_resource_deleted"})
  end

  def call(conn, {:error, :idempotency_unavailable}) do
    conn |> put_status(:service_unavailable) |> json(%{error: "idempotency_unavailable"})
  end

  def call(conn, {:error, :agent_tracker_unavailable}) do
    conn |> put_status(:service_unavailable) |> json(%{error: "agent_tracker_unavailable"})
  end

  # The object store refused a write, or answered with something that is not an
  # acknowledgement, or the connection exited. The caller may retry.
  def call(conn, {:error, {kind, _detail}}) when kind in [:jetstream, :invalid_jetstream_ack, :exit] do
    conn |> put_status(:service_unavailable) |> json(%{error: "storage_unavailable"})
  end

  def call(conn, {:error, :object_damaged}) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: "stored_package_damaged",
      message: "the stored package is damaged; import or upload it again"
    })
  end

  def call(conn, {:error, :object_incomplete}) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{
      error: "stored_package_incomplete",
      message:
        "the stored package could not be read completely; try again, and import or upload it again if this keeps failing"
    })
  end

  def call(conn, {:error, :signing_secret_not_configured}) do
    conn |> put_status(:service_unavailable) |> json(%{error: "signing_secret_not_configured"})
  end

  # core-elx refused a camera or remote desktop viewer. The page shows the message.
  def call(conn, {:error, :webrtc_capacity}) do
    render_webrtc_refusal(conn, :webrtc_capacity, "the media server has no free WebRTC port for another viewer")
  end

  def call(conn, {:error, :no_webrtc_media_address}) do
    render_webrtc_refusal(
      conn,
      :no_webrtc_media_address,
      "the media server has no address on the WebRTC media network"
    )
  end

  # Handle Ash authorization errors (policy failures)
  def call(conn, {:error, %Forbidden{} = error}) do
    AuthorizationAudit.log_failure(conn, error)

    conn
    |> put_status(:forbidden)
    |> json(%{
      error: "forbidden",
      message: "You do not have permission to perform this action"
    })
  end

  # Handle Ash validation errors
  def call(conn, {:error, %Invalid{} = error}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: "validation_error",
      details: format_ash_errors(error)
    })
  end

  # Handle Ash not found errors
  def call(conn, {:error, %Ash.Error.Query.NotFound{}}) do
    conn
    |> put_status(:not_found)
    |> put_view(json: ServiceRadarWebNGWeb.ErrorJSON)
    |> render(:"404")
  end

  # Handle generic Ash errors (catch-all for other Ash error types)
  def call(conn, {:error, %{__struct__: struct} = error}) when struct in [Forbidden, Invalid, Ash.Error.Unknown] do
    Logger.warning("Unhandled Ash error: #{inspect(error)}")

    conn
    |> put_status(:internal_server_error)
    |> json(%{error: "internal_error", message: "An unexpected error occurred"})
  end

  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: "validation_error",
      details: format_changeset_errors(changeset)
    })
  end

  def call(conn, {:error, reason}) when is_atom(reason) do
    conn
    |> put_status(:bad_request)
    |> json(%{error: to_string(reason)})
  end

  defp render_webrtc_refusal(conn, reason, message) do
    conn
    |> put_status(:service_unavailable)
    |> json(%{error: to_string(reason), message: message})
  end

  defp format_changeset_errors(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end

  defp format_ash_errors(%Invalid{errors: errors}) do
    Enum.map(errors, fn error ->
      case error do
        %{field: field, message: message} when not is_nil(field) ->
          %{field: field, message: message}

        %{message: message} ->
          %{message: message}

        _ ->
          %{message: "Validation error"}
      end
    end)
  end
end
