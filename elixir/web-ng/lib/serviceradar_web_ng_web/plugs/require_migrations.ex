defmodule ServiceRadarWebNGWeb.Plugs.RequireMigrations do
  @moduledoc """
  Blocks application requests until database migrations are applied.

  This prevents the UI from querying missing tables/views during startup.
  The liveness probe bypasses this gate so Kubernetes can distinguish a running
  endpoint from an instance that is ready to receive traffic.
  """

  import Plug.Conn

  require Logger

  @cache_key {__MODULE__, :status}
  @default_cache_ttl_ms 5_000
  @liveness_path "/health/live"

  def init(opts), do: opts

  def call(conn, opts) do
    if conn.request_path == @liveness_path do
      conn
    else
      require_migrations(conn, opts)
    end
  end

  defp require_migrations(conn, opts) do
    if enabled?(opts) do
      case cached_status(opts) do
        :ok ->
          conn

        {:error, reason} ->
          Logger.debug("[MigrationsGate] Blocking request: #{inspect(reason)}")

          conn
          |> put_resp_content_type("text/plain")
          |> put_resp_header("retry-after", "5")
          |> send_resp(503, response_message(reason))
          |> halt()
      end
    else
      conn
    end
  end

  defp enabled?(opts) do
    Keyword.get(opts, :enabled, env_enabled?())
  end

  defp env_enabled? do
    case System.get_env("SERVICERADAR_MIGRATIONS_GATE", "true") do
      "false" -> false
      "0" -> false
      _ -> true
    end
  end

  defp cached_status(opts) do
    case :persistent_term.get(@cache_key, nil) do
      :ok ->
        :ok

      cached ->
        ttl = Keyword.get(opts, :cache_ttl_ms, @default_cache_ttl_ms)
        now = System.monotonic_time(:millisecond)

        case cached do
          {timestamp, status} when now - timestamp < ttl ->
            status

          _ ->
            status = migrations_ready?(opts)

            # Latch :ok once per pod boot: migrations never un-apply, and rewriting
            # :persistent_term every 5s both re-scans all migration files on disk and
            # triggers a global BEAM GC across every process in the node.
            if status == :ok do
              :persistent_term.put(@cache_key, :ok)
            else
              :persistent_term.put(@cache_key, {now, status})
            end

            status
        end
    end
  end

  defp response_message(:pending_migrations) do
    "ServiceRadar is starting up. Database migrations are still running."
  end

  defp response_message({:repo_unavailable, _reason}) do
    "ServiceRadar is temporarily unavailable. Database connectivity is degraded."
  end

  defp response_message(_reason) do
    "ServiceRadar is temporarily unavailable. Database connectivity is degraded."
  end

  defp migrations_ready?(opts) do
    case migration_marker_status() do
      :ok ->
        :ok

      {:error, :pending_migrations} ->
        {:error, :pending_migrations}

      :unknown ->
        repo_migrations_ready?(opts)
    end
  end

  defp migration_marker_status do
    case System.get_env("SERVICERADAR_MIGRATIONS_MARKER_PATH") do
      nil ->
        :unknown

      "" ->
        :unknown

      path ->
        if File.regular?(path), do: :ok, else: {:error, :pending_migrations}
    end
  end

  defp repo_migrations_ready?(opts) do
    # ServiceRadarWebNG.Repo is a defdelegate shim and never a registered
    # process; the running repo process is ServiceRadar.Repo (same trap as
    # ServiceRadarWebNGWeb.Stats.repo_started?/0). Checking the shim name
    # made Process.whereis/1 permanently nil, so this fallback always
    # reported the repo as down when no migration marker was configured.
    repo = Keyword.get(opts, :repo, ServiceRadar.Repo)

    case Process.whereis(repo) do
      nil ->
        {:error, {:repo_unavailable, :repo_down}}

      _pid ->
        migrations_path = Application.app_dir(:serviceradar_core, "priv/repo/migrations")
        opts = [prefix: "platform"]

        try do
          migrations = Ecto.Migrator.migrations(repo, migrations_path, opts)

          pending =
            Enum.any?(migrations, fn
              %{status: :down} -> true
              {:down, _, _} -> true
              {:down, _, _, _} -> true
              _ -> false
            end)

          if pending, do: {:error, :pending_migrations}, else: :ok
        rescue
          error in [DBConnection.ConnectionError, Postgrex.Error] ->
            {:error, {:repo_unavailable, error}}
        end
    end
  end
end
