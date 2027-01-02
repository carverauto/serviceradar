defmodule ServiceRadar.NetworkConfig.CueEvalHosts do
  @moduledoc """
  Cluster-wide `:pg` discovery scope, executable resolution, and worker port/IPC
  helpers for `ServiceRadar.NetworkConfig.CueEvalPool`.

  `serviceradar-web-ng` shares `ServiceRadar.Application` without bundling the
  `serviceradar-cue-eval` binary; calling `CueEvalPool` on `web-ng` discovers
  an eligible `core-elx` host through this scope and forwards via `:erpc`.
  """

  @scope :serviceradar_cue_eval_hosts
  @group :cue_eval_pool
  @default_gomemlimit "256MiB"

  @error_codes %{
    "cue_eval_timeout" => :cue_eval_timeout,
    "cue_import_forbidden" => :cue_import_forbidden,
    "cue_payload_too_large" => :cue_payload_too_large,
    "cue_syntax_error" => :cue_syntax_error,
    "cue_eval_error" => :cue_eval_error,
    "cue_invalid_request" => :cue_invalid_request,
    "cue_method_unknown" => :cue_method_unknown
  }

  def child_spec(_opts) do
    %{id: __MODULE__, start: {:pg, :start_link, [@scope]}}
  end

  @doc "Advertises `pid` as a local `CueEvalPool` host."
  @spec advertise(pid()) :: :ok
  def advertise(pid \\ self()) when is_pid(pid) do
    if Process.whereis(@scope) do
      members = :pg.get_local_members(@scope, @group)
      if pid in members, do: :ok, else: :pg.join(@scope, @group, pid)
    else
      :ok
    end
  end

  @doc "Removes `pid` from the advertised `CueEvalPool` hosts."
  @spec withdraw(pid()) :: :ok
  def withdraw(pid \\ self()) when is_pid(pid) do
    if Process.whereis(@scope) do
      :pg.leave(@scope, @group, pid)
    else
      :ok
    end
  end

  @doc "Picks a healthy node hosting `CueEvalPool`, preferring the local node."
  @spec pick_node() :: node() | nil
  def pick_node do
    if Process.whereis(@scope) do
      case :pg.get_local_members(@scope, @group) do
        [local_pid | _] ->
          node(local_pid)

        [] ->
          case :pg.get_members(@scope, @group) do
            [] -> nil
            pids -> pids |> Enum.random() |> node()
          end
      end
    end
  end

  @doc "Discovers the `serviceradar-cue-eval` executable using explicit config, PATH, or Bazel runfiles."
  @spec resolve_binary(keyword()) :: {:ok, String.t()} | {:error, :binary_not_found}
  def resolve_binary(opts \\ []) do
    if Keyword.has_key?(opts, :binary_path) do
      case Keyword.get(opts, :binary_path) do
        path when is_binary(path) and path != "" ->
          if executable_file?(path), do: {:ok, path}, else: {:error, :binary_not_found}

        _ ->
          {:error, :binary_not_found}
      end
    else
      candidates = [
        Application.get_env(:serviceradar_core, :cue_eval_bin),
        System.get_env("SERVICERADAR_CUE_EVAL_BIN"),
        System.find_executable("serviceradar-cue-eval")
      ]

      found =
        Enum.find_value(candidates, fn
          path when is_binary(path) and path != "" -> if(executable_file?(path), do: path)
          _ -> nil
        end) || resolve_bazel_runfiles_binary()

      if found, do: {:ok, found}, else: {:error, :binary_not_found}
    end
  end

  defp resolve_bazel_runfiles_binary do
    case System.get_env("TEST_SRCDIR") do
      srcdir when is_binary(srcdir) and srcdir != "" ->
        direct =
          Path.join([
            srcdir,
            "_main",
            "go/cmd/serviceradar-cue-eval/serviceradar-cue-eval_/serviceradar-cue-eval"
          ])

        if executable_file?(direct) do
          direct
        else
          srcdir
          |> Path.join("**/serviceradar-cue-eval")
          |> Path.wildcard()
          |> Enum.find(&executable_file?/1)
        end

      _ ->
        nil
    end
  end

  defp executable_file?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  @doc false
  @spec open_worker_port(String.t(), pos_integer(), pos_integer()) ::
          {:ok, port()} | {:error, term()}
  def open_worker_port(bin, max_payload_bytes, max_evals) do
    args = [
      "--max-payload-bytes",
      Integer.to_string(max_payload_bytes),
      "--max-evals",
      Integer.to_string(max_evals)
    ]

    env =
      case System.get_env("GOMEMLIMIT") do
        val when is_binary(val) and val != "" -> []
        _ -> [{~c"GOMEMLIMIT", String.to_charlist(@default_gomemlimit)}]
      end

    port =
      Port.open({:spawn_executable, bin}, [
        :binary,
        {:packet, 4},
        :use_stdio,
        :exit_status,
        {:args, args},
        {:env, env}
      ])

    {:ok, port}
  rescue
    error -> {:error, error}
  end

  @doc false
  @spec close_worker_gracefully(port()) :: :ok
  def close_worker_gracefully(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    _ -> :ok
  end

  @doc false
  @spec kill_port(port()) :: :ok
  def kill_port(port) do
    os_pid =
      case Port.info(port, :os_pid) do
        {:os_pid, pid} when is_integer(pid) -> pid
        _ -> nil
      end

    close_worker_gracefully(port)

    if is_integer(os_pid) do
      kill_os_pid_via_nif(os_pid)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp kill_os_pid_via_nif(os_pid) do
    ServiceRadar.NetworkConfig.Native.kill_os_pid(os_pid)
    :ok
  rescue
    UndefinedFunctionError -> :ok
  end

  @doc false
  @spec decode_worker_response(binary(), String.t()) :: {:ok, map()} | {:error, term()}
  def decode_worker_response(payload, expected_id) do
    case Jason.decode(payload) do
      {:ok, %{"id" => ^expected_id, "ok" => true, "result" => result}} when is_map(result) ->
        {:ok, result}

      {:ok, %{"ok" => false, "error" => %{} = err}} ->
        code = Map.get(@error_codes, Map.get(err, "code", "cue_eval_error"), :cue_eval_error)

        {:error,
         {code, Map.get(err, "message", "CUE evaluation failed"), Map.get(err, "details") || %{}}}

      {:ok, other} ->
        {:error, {:cue_invalid_response, "unexpected worker response: #{inspect(other)}", %{}}}

      {:error, err} ->
        {:error, {:cue_invalid_response, Exception.message(err), %{}}}
    end
  end

  @doc false
  @spec emit_telemetry(String.t(), {:ok, map()} | {:error, term()}, non_neg_integer()) :: :ok
  def emit_telemetry(method, {:ok, _}, duration_us) do
    :telemetry.execute(
      [:serviceradar, :network_config, :cue_eval, :stop],
      %{duration_us: duration_us},
      %{method: method, status: :ok}
    )
  end

  def emit_telemetry(method, {:error, reason}, duration_us) do
    :telemetry.execute(
      [:serviceradar, :network_config, :cue_eval, :exception],
      %{duration_us: duration_us},
      %{method: method, status: :error, reason: error_code_tag(reason)}
    )
  end

  defp error_code_tag({code, _msg, _details}) when is_atom(code), do: code
  defp error_code_tag({code, _}) when is_atom(code), do: code
  defp error_code_tag(code) when is_atom(code), do: code
  defp error_code_tag(_), do: :error

  @doc false
  @spec pool_ready?(GenServer.server(), timeout()) :: boolean()
  def pool_ready?(pool, timeout) do
    GenServer.call(pool, :ready?, timeout) == true
  catch
    :exit, _ -> false
  end

  @doc false
  @spec route_cluster_call(module(), String.t(), map(), keyword(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def route_cluster_call(pool_mod, method, params, opts, rpc_timeout) do
    case pick_node() do
      nil ->
        {:error, :cue_eval_unavailable}

      remote_node ->
        try do
          :erpc.call(remote_node, pool_mod, :local_call, [method, params, opts], rpc_timeout)
        catch
          kind, reason when kind in [:exit, :error] -> {:error, {:cue_eval_rpc_failed, reason}}
        end
    end
  end

  @doc false
  @spec call_pool(GenServer.server(), String.t(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def call_pool(pool, method, params, opts) do
    timeout_ms = clamp_timeout_ms(Keyword.get(opts, :timeout_ms, 5_000))
    checkout_ms = Keyword.get(opts, :checkout_timeout_ms, 5_000)
    call_timeout_ms = timeout_ms + checkout_ms + 1_000
    started = System.monotonic_time(:microsecond)

    result =
      try do
        GenServer.call(
          pool,
          {:eval, method, params, timeout_ms, checkout_ms},
          call_timeout_ms
        )
      catch
        :exit, {:timeout, _} ->
          {:error, {:cue_eval_timeout, "CUE evaluation GenServer deadline exceeded", %{}}}

        :exit, reason ->
          {:error, {:cue_eval_pool_exit, reason}}
      end

    emit_telemetry(method, result, max(System.monotonic_time(:microsecond) - started, 0))
    result
  end

  @doc false
  @spec clamp_timeout_ms(term()) :: pos_integer()
  def clamp_timeout_ms(ms) when is_integer(ms), do: ms |> max(100) |> min(30_000)
  def clamp_timeout_ms(_), do: 5_000
end
