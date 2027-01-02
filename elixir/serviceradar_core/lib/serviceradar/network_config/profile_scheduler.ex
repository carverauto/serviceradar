defmodule ServiceRadar.NetworkConfig.ProfileScheduler do
  @moduledoc """
  Coordinator-owned scheduler for `ServiceRadar.NetworkConfig.Profile`.

  Periodically evaluates enabled profiles whose `schedule_cron` is due since
  `last_run_at`, resolves each profile's SRQL `target_query` via
  `TargetResolver`, and launches durable backup executions for every configured
  `config_kind` carrying the profile's SSH port, timeout, add-on assignment,
  and credential rule settings.
  """

  use GenServer

  alias Oban.Cron.Expression
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.ChasmCompiler
  alias ServiceRadar.NetworkConfig.Orchestrator
  alias ServiceRadar.NetworkConfig.Profile
  alias ServiceRadar.NetworkConfig.TargetResolver
  alias ServiceRadar.Repo

  require Logger

  @default_interval_ms 60_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Evaluate all enabled NCM profiles against `now` and launch due backups."
  @spec run_tick(DateTime.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def run_tick(%DateTime{} = now \\ DateTime.utc_now(), opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ncm_profile_scheduler))

    with {:ok, profiles} <- Profile.list_enabled(actor: actor) do
      launched =
        Enum.reduce(profiles, 0, fn profile, count ->
          if due?(profile, now) do
            case run_profile(profile, now, actor, opts) do
              {:ok, n} ->
                count + n

              {:error, reason} ->
                Logger.warning("NCM profile scheduled run failed",
                  profile_name: profile.name,
                  reason: inspect(reason)
                )

                count
            end
          else
            count
          end
        end)

      {:ok, launched}
    end
  end

  @doc "True when `profile.schedule_cron` has fired since `profile.last_run_at`."
  @spec due?(Profile.t() | map(), DateTime.t()) :: boolean()
  def due?(%{enabled: false}, _now), do: false

  def due?(%{schedule_cron: cron, last_run_at: nil}, %DateTime{}) when is_binary(cron) do
    match?({:ok, _}, Expression.parse(cron))
  end

  def due?(%{schedule_cron: cron, last_run_at: %DateTime{} = last}, %DateTime{} = now)
      when is_binary(cron) do
    with {:ok, expr} <- Expression.parse(cron),
         %DateTime{} = next <- Expression.next_at(expr, DateTime.shift_zone!(last, "Etc/UTC")) do
      DateTime.compare(next, now) != :gt
    else
      _ -> false
    end
  end

  def due?(_, _), do: false

  @doc "Resolve targets for a single profile and launch backup executions."
  @spec run_profile(Profile.t(), DateTime.t(), map(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def run_profile(%Profile{} = profile, %DateTime{} = now, actor, opts \\ []) do
    launcher = Keyword.get(opts, :launcher, &Orchestrator.launch_execution/3)
    kinds = Enum.uniq(profile.config_kinds || ["running"])

    with {:ok, targets} <-
           TargetResolver.resolve_target_query(profile.target_query, profile.vendor_syntax, opts),
         :ok <- validate_targets_and_kinds(profile, targets, kinds) do
      case Repo.transaction(fn ->
             with {:ok, count} <-
                    if(targets == [],
                      do: {:ok, 0},
                      else: launch_profile_kinds(profile, kinds, targets, launcher, actor)
                    ),
                  {:ok, _updated} <- Profile.update(profile, %{last_run_at: now}, actor: actor) do
               count
             else
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, count} -> {:ok, count}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp validate_targets_and_kinds(_profile, [], _kinds), do: :ok

  defp validate_targets_and_kinds(%Profile{transport: "gnmi"}, _targets, kinds) do
    if "startup" in kinds, do: {:error, :gnmi_startup_config_unsupported}, else: :ok
  end

  defp validate_targets_and_kinds(%Profile{transport: "auto"}, _targets, _kinds), do: :ok

  defp validate_targets_and_kinds(_profile, targets, kinds) do
    Enum.reduce_while(kinds, :ok, fn kind, :ok ->
      case Enum.reduce_while(targets, :ok, fn target, :ok ->
             case ChasmCompiler.validate_config_kind(target.vendor_syntax, kind) do
               :ok -> {:cont, :ok}
               {:error, reason} -> {:halt, {:error, reason}}
             end
           end) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp launch_profile_kinds(profile, kinds, targets, launcher, actor) do
    Enum.reduce_while(kinds, {:ok, 0}, fn kind, {:ok, acc} ->
      metadata = %{
        "profile_id" => profile.id,
        "profile_name" => profile.name,
        "config_kind" => kind,
        "transport" => profile.transport,
        "capture_implicit_defaults" => profile.capture_implicit_defaults == true,
        "port" => profile.port,
        "gnmi_encoding" => profile.gnmi_encoding,
        "gnmi_origin" => profile.gnmi_origin,
        "gnmi_paths" => profile.gnmi_paths,
        "gnmi_tls_mode" => profile.gnmi_tls_mode,
        "gnmi_port" => profile.gnmi_port,
        "gnmi_server_name" => profile.gnmi_server_name,
        "gnmi_write_enabled" => profile.gnmi_write_enabled,
        "timeout_seconds" => profile.timeout_seconds,
        "agent_id" => profile.addon_agent_id,
        "addon_instance" => profile.addon_instance,
        "credential_rule_id" => profile.credential_rule_id
      }

      attrs = %{
        kind: :backup,
        target_query: profile.target_query,
        vendor_syntax: profile.vendor_syntax,
        canary_count: 0,
        max_concurrency: 4,
        metadata: metadata
      }

      case launcher.(attrs, targets, actor: actor) do
        {:ok, _exec, _targets} -> {:cont, {:ok, acc + 1}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  @impl true
  def init(opts) do
    interval_ms = Keyword.get(opts, :interval_ms, @default_interval_ms)

    if Keyword.get(opts, :tick_on_boot, true) do
      Process.send_after(self(), :tick, interval_ms)
    end

    {:ok, %{interval_ms: interval_ms}}
  end

  @impl true
  def handle_info(:tick, state) do
    _ = run_tick(DateTime.utc_now())
    Process.send_after(self(), :tick, state.interval_ms)
    {:noreply, state}
  end
end
