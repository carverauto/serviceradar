defmodule ServiceRadar.NetworkConfig.CueEvalPool do
  @moduledoc """
  Bounded OTP `Port` worker pool supervising the static `serviceradar-cue-eval`
  binary (`cuelang.org/go`) with 4-byte length-prefixed JSON stdio framing,
  `GOMEMLIMIT`, per-call deadlines, and cluster-transparent `:pg` / `:erpc`
  forwarding for nodes without local binaries (such as `web-ng`).

  If the pool's deadline expires before a reply arrives, it closes the port
  and attempts to send SIGKILL through the NIF before replacing the worker.
  This also covers workers that cannot run their own timeout watchdog.
  """

  use GenServer

  alias ServiceRadar.NetworkConfig.CueEvalHosts

  require Logger

  @default_timeout_ms 5_000
  @default_checkout_timeout_ms 5_000
  @default_max_waiters 64
  @default_max_payload_bytes 8_388_608
  @default_max_evals 500
  @deadline_grace_ms 250

  @type eval_error ::
          :cue_eval_unavailable
          | :cue_eval_overloaded
          | :cue_eval_checkout_timeout
          | {:cue_eval_timeout | :cue_import_forbidden | :cue_payload_too_large | atom(),
             String.t(), map()}
          | term()

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  @doc "Returns true if a local pool or remote cluster `:pg` pool is available."
  @spec available?(keyword()) :: boolean()
  def available?(opts \\ []) do
    case Keyword.get(opts, :pool) do
      nil -> local_ready?() or not is_nil(CueEvalHosts.pick_node())
      pool -> CueEvalHosts.pool_ready?(pool, 1_000)
    end
  end

  @doc "Returns pool runtime metrics for diagnostics and testing."
  @spec stats(GenServer.server()) :: map()
  def stats(pool \\ __MODULE__), do: GenServer.call(pool, :stats, 2_000)

  @doc "Discovers the `serviceradar-cue-eval` executable using explicit config, PATH, or Bazel runfiles."
  @spec resolve_binary(keyword()) :: {:ok, String.t()} | {:error, :binary_not_found}
  defdelegate resolve_binary(opts \\ []), to: CueEvalHosts

  @doc "Executes a `serviceradar-cue-eval` RPC method locally or via cluster `:pg` routing."
  @spec call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def call(method, params \\ %{}, opts \\ []) when is_binary(method) and is_map(params) do
    case Keyword.get(opts, :pool) do
      nil ->
        if(local_ready?(),
          do: local_call(method, params, opts),
          else: route_cluster_call(method, params, opts)
        )

      pool ->
        CueEvalHosts.call_pool(pool, method, params, opts)
    end
  end

  @doc "Executes a call on this node's `CueEvalPool`."
  @spec local_call(String.t(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def local_call(method, params \\ %{}, opts \\ []) do
    if Process.whereis(__MODULE__),
      do: CueEvalHosts.call_pool(__MODULE__, method, params, opts),
      else: {:error, :cue_eval_unavailable}
  end

  @spec health(keyword()) :: {:ok, map()} | {:error, eval_error()}
  def health(opts \\ []), do: call("health", %{}, opts)

  @spec validate_pack(map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def validate_pack(pack_files, opts \\ []) when is_map(pack_files) do
    call(
      "validate_pack",
      %{
        "pack_files" => pack_files,
        "pack_id" => Keyword.get(opts, :pack_id, ""),
        "version" => Keyword.get(opts, :version, ""),
        "syntax_family" => Keyword.get(opts, :syntax_family, ""),
        "vendor_syntax" => Keyword.get(opts, :vendor_syntax, ""),
        "egress_format" => Keyword.get(opts, :egress_format, "")
      },
      opts
    )
  end

  @spec project_ast(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def project_ast(pack_files, ast, context, opts \\ [])
      when is_map(pack_files) and is_map(ast) and is_map(context) do
    call(
      "project_ast",
      %{
        "pack_files" => pack_files,
        "ast" => ast,
        "context" => context
      },
      opts
    )
  end

  @spec evaluate_policy(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def evaluate_policy(pack_files, ir, context \\ %{}, opts \\ [])
      when is_map(pack_files) and is_map(ir) and is_map(context) do
    call(
      "evaluate_policy",
      %{
        "pack_files" => pack_files,
        "ir" => ir,
        "context" => context
      },
      opts
    )
  end

  @spec unify_diff(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def unify_diff(pack_files, observed_ir, desired_ir, opts \\ [])
      when is_map(pack_files) and is_map(observed_ir) and is_map(desired_ir) do
    call(
      "unify_diff",
      %{
        "pack_files" => pack_files,
        "observed_ir" => observed_ir,
        "desired_ir" => desired_ir
      },
      opts
    )
  end

  @spec render_egress(map(), map(), map(), keyword()) :: {:ok, map()} | {:error, eval_error()}
  def render_egress(pack_files, desired_ir, observed_ir \\ %{}, opts \\ [])
      when is_map(pack_files) and is_map(desired_ir) and is_map(observed_ir) do
    call(
      "render_egress",
      %{
        "pack_files" => pack_files,
        "desired_ir" => desired_ir,
        "observed_ir" => observed_ir,
        "target_format" => Keyword.get(opts, :target_format, "")
      },
      opts
    )
  end

  defp local_ready?,
    do:
      if(Process.whereis(__MODULE__), do: CueEvalHosts.pool_ready?(__MODULE__, 500), else: false)

  defp route_cluster_call(method, params, opts) do
    timeout_ms =
      CueEvalHosts.clamp_timeout_ms(Keyword.get(opts, :timeout_ms, @default_timeout_ms))

    checkout_ms = Keyword.get(opts, :checkout_timeout_ms, @default_checkout_timeout_ms)

    CueEvalHosts.route_cluster_call(
      __MODULE__,
      method,
      params,
      opts,
      timeout_ms + checkout_ms + 3_000
    )
  end

  ## GenServer Callbacks

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    enabled_cfg =
      Keyword.get(
        opts,
        :enabled,
        Application.get_env(:serviceradar_core, :cue_eval_enabled, true)
      )

    pool_size =
      opts
      |> Keyword.get(
        :pool_size,
        Application.get_env(
          :serviceradar_core,
          :cue_eval_pool_size,
          min(System.schedulers_online(), 4)
        )
      )
      |> max(1)

    state = %{
      enabled?: false,
      bin: nil,
      pool_size: pool_size,
      max_waiters: Keyword.get(opts, :max_waiters, @default_max_waiters),
      max_payload_bytes: Keyword.get(opts, :max_payload_bytes, @default_max_payload_bytes),
      max_evals: Keyword.get(opts, :max_evals, @default_max_evals),
      advertise?: Keyword.get(opts, :advertise, true),
      idle: :queue.new(),
      busy: %{},
      workers: %{},
      waiters: :queue.new(),
      waiter_count: 0,
      seq: 0,
      worker_restarts: 0
    }

    with true <- enabled_cfg == true,
         {:ok, bin} <- resolve_binary(opts),
         started when map_size(started.workers) > 0 <-
           ensure_worker_pool_capacity(%{state | enabled?: true, bin: bin}) do
      if started.advertise?, do: CueEvalHosts.advertise(self())
      {:ok, started}
    else
      _ ->
        if enabled_cfg,
          do: Logger.debug("serviceradar-cue-eval unavailable; CueEvalPool running in proxy mode")

        {:ok, %{state | enabled?: false}}
    end
  end

  @impl true
  def handle_call(:ready?, _from, state),
    do: {:reply, state.enabled? and map_size(state.workers) > 0, state}

  def handle_call(:stats, _from, state) do
    {:reply,
     %{
       enabled: state.enabled?,
       pool_size: state.pool_size,
       idle: :queue.len(state.idle),
       busy: map_size(state.busy),
       waiters: state.waiter_count,
       worker_restarts: state.worker_restarts
     }, state}
  end

  def handle_call(
        {:eval, _method, _params, _timeout_ms, _checkout_ms},
        _from,
        %{enabled?: false} = state
      ),
      do: {:reply, {:error, :cue_eval_unavailable}, state}

  def handle_call({:eval, method, params, timeout_ms, checkout_ms}, from, state) do
    next_seq = state.seq + 1
    req_id = "cue-#{next_seq}"
    req = %{id: req_id, method: method, params: params, timeout_ms: timeout_ms, from: from}
    state = %{state | seq: next_seq}

    case checkout_idle_worker(state) do
      {:ok, port, next_state} ->
        {:noreply, dispatch_to_worker(port, req, next_state)}

      {:empty, next_state} when next_state.waiter_count >= next_state.max_waiters ->
        {:reply, {:error, :cue_eval_overloaded}, next_state}

      {:empty, next_state} ->
        tref = Process.send_after(self(), {:waiter_timeout, req_id}, checkout_ms)
        waiter = Map.put(req, :checkout_timer, tref)

        {:noreply,
         %{
           next_state
           | waiters: :queue.in(waiter, next_state.waiters),
             waiter_count: next_state.waiter_count + 1
         }}
    end
  end

  @impl true
  def handle_info({port, {:data, payload}}, state) when is_port(port) do
    case Map.pop(state.busy, port) do
      {nil, _} ->
        {:noreply, state}

      {inflight, next_busy} ->
        Process.cancel_timer(inflight.timer_ref)
        reply = CueEvalHosts.decode_worker_response(payload, inflight.id)
        GenServer.reply(inflight.from, reply)
        {:noreply, settle_worker_after_reply(port, reply, %{state | busy: next_busy})}
    end
  end

  def handle_info({port, {:exit_status, _status}}, state) when is_port(port) do
    state =
      case Map.pop(state.busy, port) do
        {nil, _} ->
          state

        {inflight, next_busy} ->
          Process.cancel_timer(inflight.timer_ref)

          GenServer.reply(
            inflight.from,
            {:error, {:cue_eval_worker_exited, "CUE worker exited", %{}}}
          )

          %{state | busy: next_busy}
      end

    state
    |> remove_worker(port)
    |> Map.update!(:worker_restarts, &(&1 + 1))
    |> ensure_worker_pool_capacity()
    |> service_next_waiter()
    |> then(&{:noreply, &1})
  end

  def handle_info({:eval_timeout, port, req_id}, state) do
    case Map.get(state.busy, port) do
      %{id: ^req_id} = inflight ->
        CueEvalHosts.kill_port(port)

        GenServer.reply(
          inflight.from,
          {:error, {:cue_eval_timeout, "CUE evaluation exceeded deadline", %{}}}
        )

        %{state | busy: Map.delete(state.busy, port), worker_restarts: state.worker_restarts + 1}
        |> remove_worker(port)
        |> ensure_worker_pool_capacity()
        |> service_next_waiter()
        |> then(&{:noreply, &1})

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({:waiter_timeout, req_id}, state) do
    case pop_waiter_by_id(state.waiters, req_id) do
      {nil, _} ->
        {:noreply, state}

      {waiter, remaining} ->
        GenServer.reply(waiter.from, {:error, :cue_eval_checkout_timeout})
        {:noreply, %{state | waiters: remaining, waiter_count: max(state.waiter_count - 1, 0)}}
    end
  end

  def handle_info({:EXIT, port, _reason}, state) when is_port(port), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.advertise?, do: CueEvalHosts.withdraw(self())
    Enum.each(Map.keys(state.workers), &CueEvalHosts.kill_port/1)
    :ok
  end

  defp settle_worker_after_reply(port, reply, state) do
    case Map.get(state.workers, port) do
      nil ->
        state

      worker_meta ->
        evals = worker_meta.evals + 1

        if evals >= state.max_evals or match?({:error, {:cue_eval_timeout, _, _}}, reply) do
          CueEvalHosts.close_worker_gracefully(port)

          %{state | worker_restarts: state.worker_restarts + 1}
          |> remove_worker(port)
          |> ensure_worker_pool_capacity()
          |> service_next_waiter()
        else
          workers = Map.put(state.workers, port, %{worker_meta | evals: evals})
          service_next_waiter(%{state | workers: workers, idle: :queue.in(port, state.idle)})
        end
    end
  end

  defp ensure_worker_pool_capacity(%{enabled?: true} = state) do
    deficit = max(state.pool_size - map_size(state.workers), 0)

    if deficit == 0 do
      state
    else
      Enum.reduce(1..deficit, state, fn _i, acc ->
        case CueEvalHosts.open_worker_port(acc.bin, acc.max_payload_bytes, acc.max_evals) do
          {:ok, port} ->
            %{
              acc
              | workers: Map.put(acc.workers, port, %{evals: 0}),
                idle: :queue.in(port, acc.idle)
            }

          {:error, reason} ->
            Logger.warning("Failed to start serviceradar-cue-eval worker",
              reason: inspect(reason)
            )

            acc
        end
      end)
    end
  end

  defp ensure_worker_pool_capacity(state), do: state

  defp checkout_idle_worker(state) do
    case :queue.out(state.idle) do
      {{:value, port}, rest} ->
        if Map.has_key?(state.workers, port) and not is_nil(Port.info(port, :connected)),
          do: {:ok, port, %{state | idle: rest}},
          else:
            checkout_idle_worker(%{state | idle: rest, workers: Map.delete(state.workers, port)})

      {:empty, _} ->
        {:empty, state}
    end
  end

  defp dispatch_to_worker(port, req, state) do
    payload =
      Jason.encode!(%{
        "id" => req.id,
        "method" => req.method,
        "timeout_ms" => req.timeout_ms,
        "params" => req.params
      })

    if byte_size(payload) > state.max_payload_bytes do
      GenServer.reply(
        req.from,
        {:error, {:cue_payload_too_large, "request exceeds max_payload_bytes", %{}}}
      )

      service_next_waiter(%{state | idle: :queue.in(port, state.idle)})
    else
      tref =
        Process.send_after(
          self(),
          {:eval_timeout, port, req.id},
          req.timeout_ms + @deadline_grace_ms
        )

      try do
        true = Port.command(port, payload)
        %{state | busy: Map.put(state.busy, port, %{id: req.id, from: req.from, timer_ref: tref})}
      rescue
        error ->
          Process.cancel_timer(tref)

          GenServer.reply(
            req.from,
            {:error, {:cue_eval_port_error, Exception.message(error), %{}}}
          )

          CueEvalHosts.kill_port(port)
          state |> remove_worker(port) |> ensure_worker_pool_capacity()
      end
    end
  end

  defp service_next_waiter(state) do
    if :queue.is_empty(state.waiters) do
      state
    else
      case checkout_idle_worker(state) do
        {:ok, port, checked_out_state} ->
          {{:value, waiter}, rest_waiters} = :queue.out(checked_out_state.waiters)
          Process.cancel_timer(waiter.checkout_timer)

          next_state = %{
            checked_out_state
            | waiters: rest_waiters,
              waiter_count: max(checked_out_state.waiter_count - 1, 0)
          }

          dispatch_to_worker(port, waiter, next_state)

        {:empty, cleaned_state} ->
          cleaned_state
      end
    end
  end

  defp remove_worker(state, port) do
    idle = state.idle |> :queue.to_list() |> Enum.reject(&(&1 == port)) |> :queue.from_list()
    %{state | workers: Map.delete(state.workers, port), idle: idle}
  end

  defp pop_waiter_by_id(queue, req_id) do
    case Enum.split_with(:queue.to_list(queue), &(&1.id == req_id)) do
      {[match | _], rest} -> {match, :queue.from_list(rest)}
      {[], _} -> {nil, queue}
    end
  end
end
