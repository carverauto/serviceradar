defmodule ServiceRadarWebNGWeb.Api.AdminJobController do
  @moduledoc """
  HTTP/JSON API for inspecting and triggering Oban / AshOban / manual jobs.

  * `GET /api/admin/jobs` (`settings.jobs.manage`)
  * `GET /api/admin/jobs/:id` (`settings.jobs.manage`)
  * `POST /api/admin/jobs/:id/trigger` (`settings.jobs.manage`)
  """

  use ServiceRadarWebNGWeb, :controller

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.Jobs.JobCatalog
  alias ServiceRadarWebNG.RBAC

  @permission "settings.jobs.manage"
  @default_per_page 50
  @max_per_page 200
  @default_hours 24
  @max_hours 168

  @doc "GET /api/admin/jobs"
  def index(conn, params) do
    with {:ok, _scope} <- authorize_read(conn),
         {:ok, filters} <- parse_list_filters(params) do
      {jobs, filtered_count} = job_catalog().list_jobs(filters)

      json(conn, %{
        "data" => Enum.map(jobs, &job_to_json/1),
        "pagination" => %{
          "page" => filters[:page],
          "per_page" => filters[:per_page],
          "total_count" => filtered_count
        }
      })
    else
      {:error, :unauthorized} -> send_error(conn, :unauthorized, "unauthorized", "Authentication required")
      {:error, :forbidden} -> send_error(conn, :forbidden, "forbidden", "Missing settings.jobs.manage permission")
      {:error, :invalid_request, message} -> send_error(conn, :bad_request, "invalid_request", message)
    end
  end

  @doc "GET /api/admin/jobs/:id"
  def show(conn, %{"id" => raw_id} = params) do
    with {:ok, _scope} <- authorize_read(conn),
         {:ok, hours} <- parse_hours(params["hours"]),
         {:ok, job} <- fetch_job(raw_id) do
      recent_runs =
        if job.worker do
          job_catalog().get_recent_runs(job, limit: 20)
        else
          []
        end

      stats =
        if job.worker do
          job
          |> job_catalog().get_aggregated_stats(hours: hours)
          |> Map.put_new(:retried, 0)
        else
          %{total: 0, completed: 0, failed: 0, retried: 0, success_rate: 0, avg_duration_ms: nil}
        end

      json(conn, %{
        "data" =>
          job
          |> job_to_json()
          |> Map.put("recent_runs", Enum.map(recent_runs, &run_to_json/1))
          |> Map.put("stats", stats)
          |> Map.put("hours", hours)
      })
    else
      {:error, :unauthorized} -> send_error(conn, :unauthorized, "unauthorized", "Authentication required")
      {:error, :forbidden} -> send_error(conn, :forbidden, "forbidden", "Missing settings.jobs.manage permission")
      {:error, :not_found} -> send_error(conn, :not_found, "not_found", "Job not found")
      {:error, :invalid_request, message} -> send_error(conn, :bad_request, "invalid_request", message)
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

  defp authorize_read(conn) do
    case conn.assigns[:current_scope] do
      %Scope{user: user} = scope when not is_nil(user) ->
        if RBAC.can?(scope, @permission), do: {:ok, scope}, else: {:error, :forbidden}

      _ ->
        {:error, :unauthorized}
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

  defp parse_list_filters(params) do
    with {:ok, source} <- parse_source(params["source"]),
         {:ok, enabled} <- parse_enabled(params["enabled"]),
         {:ok, sort_by} <- parse_sort_by(params["sort_by"]),
         {:ok, sort_dir} <- parse_sort_dir(params["sort_dir"]),
         {:ok, page} <- parse_positive_int(params["page"], 1, 10_000, "page"),
         {:ok, per_page} <- parse_positive_int(params["per_page"], @default_per_page, @max_per_page, "per_page") do
      {:ok,
       [
         source: source,
         search: normalize_search(params["search"]),
         enabled: enabled,
         sort_by: sort_by,
         sort_dir: sort_dir,
         page: page,
         per_page: per_page
       ]}
    end
  end

  defp parse_source(nil), do: {:ok, nil}
  defp parse_source(""), do: {:ok, nil}
  defp parse_source("cron_plugin"), do: {:ok, :cron_plugin}
  defp parse_source("ash_oban"), do: {:ok, :ash_oban}
  defp parse_source("self_scheduling"), do: {:ok, :self_scheduling}
  defp parse_source("manual"), do: {:ok, :manual}

  defp parse_source(_), do: {:error, :invalid_request, "source must be cron_plugin, ash_oban, self_scheduling, or manual"}

  defp parse_enabled(nil), do: {:ok, nil}
  defp parse_enabled(""), do: {:ok, nil}
  defp parse_enabled("true"), do: {:ok, true}
  defp parse_enabled(true), do: {:ok, true}
  defp parse_enabled("false"), do: {:ok, false}
  defp parse_enabled(false), do: {:ok, false}
  defp parse_enabled(_), do: {:error, :invalid_request, "enabled must be true or false"}

  defp parse_sort_by(nil), do: {:ok, nil}
  defp parse_sort_by(""), do: {:ok, nil}
  defp parse_sort_by("name"), do: {:ok, :name}
  defp parse_sort_by("source"), do: {:ok, :source}
  defp parse_sort_by("cron"), do: {:ok, :cron}
  defp parse_sort_by("last_run_at"), do: {:ok, :last_run_at}
  defp parse_sort_by("next_run_at"), do: {:ok, :next_run_at}

  defp parse_sort_by(_), do: {:error, :invalid_request, "sort_by must be name, source, cron, last_run_at, or next_run_at"}

  defp parse_sort_dir(nil), do: {:ok, :asc}
  defp parse_sort_dir(""), do: {:ok, :asc}
  defp parse_sort_dir("asc"), do: {:ok, :asc}
  defp parse_sort_dir("desc"), do: {:ok, :desc}
  defp parse_sort_dir(_), do: {:error, :invalid_request, "sort_dir must be asc or desc"}

  defp parse_positive_int(nil, default, _max, _field), do: {:ok, default}
  defp parse_positive_int("", default, _max, _field), do: {:ok, default}

  defp parse_positive_int(value, _default, max, _field) when is_integer(value) and value > 0 do
    {:ok, min(value, max)}
  end

  defp parse_positive_int(value, default, max, field) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {n, ""} when n > 0 -> parse_positive_int(n, default, max, field)
      _ -> {:error, :invalid_request, "#{field} must be a positive integer"}
    end
  end

  defp parse_positive_int(_value, _default, _max, field),
    do: {:error, :invalid_request, "#{field} must be a positive integer"}

  defp parse_hours(nil), do: {:ok, @default_hours}
  defp parse_hours(""), do: {:ok, @default_hours}
  defp parse_hours(val), do: parse_positive_int(val, @default_hours, @max_hours, "hours")

  defp normalize_search(value) when is_binary(value), do: String.trim(value)
  defp normalize_search(_), do: ""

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

  defp run_to_json(run) do
    %{
      "id" => run.id,
      "state" => to_string(run.state),
      "attempt" => run.attempt,
      "max_attempts" => run.max_attempts,
      "inserted_at" => format_datetime(run.inserted_at),
      "attempted_at" => format_datetime(run.attempted_at),
      "completed_at" => format_datetime(run.completed_at),
      "errors" => run.errors || []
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
