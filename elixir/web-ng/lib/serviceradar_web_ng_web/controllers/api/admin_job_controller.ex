defmodule ServiceRadarWebNGWeb.Api.AdminJobController do
  @moduledoc """
  HTTP/JSON API for inspecting and triggering Oban / AshOban / manual jobs.

  * `GET /api/admin/jobs` (`settings.jobs.manage`)
  * `POST /api/admin/jobs/:id/trigger` (`settings.jobs.manage`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Jobs.JobCatalog
  alias ServiceRadarWebNG.RBAC

  @permission "settings.jobs.manage"

  @doc "GET /api/admin/jobs"
  def index(conn, _params) do
    case authorize_current(conn) do
      {:ok, _scope} ->
        json(conn, %{"data" => Enum.map(job_catalog().list_all_jobs(), &job_to_json/1)})

      {:error, :unauthorized} ->
        send_error(conn, :unauthorized, "unauthorized", "Authentication required")

      {:error, :forbidden} ->
        send_error(conn, :forbidden, "forbidden", "Missing settings.jobs.manage permission")
    end
  end

  @doc "POST /api/admin/jobs/:id/trigger"
  def trigger(conn, %{"id" => raw_id}) do
    with {:ok, _scope} <- authorize_current(conn),
         {:ok, job} <- fetch_job(raw_id),
         {:ok, oban_job} <- job_catalog().trigger_job(job) do
      conn
      |> put_status(:accepted)
      |> json(%{
        "data" => %{
          "job_id" => job.id,
          "encoded_id" => encode_job_id(job.id),
          "name" => job.name,
          "oban_job_id" => Map.get(oban_job, :id),
          "queue" => oban_job |> Map.get(:queue, job.queue) |> to_string(),
          "state" => oban_job |> Map.get(:state, "available") |> to_string()
        }
      })
    else
      {:error, :unauthorized} -> send_error(conn, :unauthorized, "unauthorized", "Authentication required")
      {:error, :forbidden} -> send_error(conn, :forbidden, "forbidden", "Missing settings.jobs.manage permission")
      {:error, :not_found} -> send_error(conn, :not_found, "not_found", "Job not found")
      {:error, :no_worker} -> send_error(conn, :unprocessable_entity, "no_worker", "Job has no triggerable worker")
      {:error, reason} -> send_error(conn, :unprocessable_entity, "trigger_failed", format_reason(reason))
    end
  end

  defp authorize_current(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        case RBAC.authorize_current(scope, [@permission]) do
          {:ok, fresh_scope} -> {:ok, fresh_scope}
          {:error, _reason} -> {:error, :forbidden}
        end

      _ ->
        {:error, :unauthorized}
    end
  end

  defp fetch_job(raw_id) when is_binary(raw_id) do
    case job_catalog().get_job(raw_id) do
      {:ok, job} ->
        {:ok, job}

      {:error, :not_found} ->
        case Base.url_decode64(raw_id, padding: false) do
          {:ok, decoded} -> job_catalog().get_job(decoded)
          :error -> {:error, :not_found}
        end
    end
  end

  defp job_to_json(job) do
    %{
      "id" => job.id,
      "encoded_id" => encode_job_id(job.id),
      "name" => job.name,
      "description" => job.description,
      "source" => to_string(job.source),
      "cron" => job.cron,
      "queue" => job.queue && to_string(job.queue),
      "enabled" => job.enabled,
      "worker" => job.worker && inspect(job.worker),
      "resource" => job.resource && inspect(job.resource),
      "action" => job.action && to_string(job.action),
      "last_run_at" => format_datetime(job.last_run_at),
      "next_run_at" => format_datetime(job.next_run_at),
      "integration_source_id" => Map.get(job, :integration_source_id)
    }
  end

  defp encode_job_id(id), do: Base.url_encode64(id, padding: false)

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: dt
  defp format_datetime(%NaiveDateTime{} = dt), do: dt
  defp format_datetime(other) when is_binary(other), do: other

  defp format_reason(reason) when is_binary(reason), do: reason
  defp format_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_reason(reason), do: inspect(reason)

  defp job_catalog do
    Application.get_env(:serviceradar_web_ng, :job_catalog_module, JobCatalog)
  end

  defp send_error(conn, status, code, message) do
    conn
    |> put_status(status)
    |> json(%{"error" => code, "message" => message})
  end
end
