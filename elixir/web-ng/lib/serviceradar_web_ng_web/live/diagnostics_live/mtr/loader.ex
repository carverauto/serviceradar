defmodule ServiceRadarWebNGWeb.DiagnosticsLive.Mtr.Loader do
  @moduledoc false

  import Phoenix.Component, only: [assign: 2, assign: 3]
  import Phoenix.LiveView, only: [cancel_async: 2, start_async: 3]

  alias ServiceRadarWebNGWeb.DiagnosticsLive.Mtr.Config
  alias ServiceRadarWebNGWeb.DiagnosticsLive.MtrData

  @refresh_timeout_ms 30_000

  def refresh_diagnostics(socket) do
    request = diagnostics_request(socket)
    apply_diagnostics(socket, fetch_diagnostics(request))
  end

  def start_refresh_diagnostics(socket) do
    request = diagnostics_request(socket)
    request_ref = make_ref()
    prev_ref = socket.assigns[:diagnostics_request_ref]

    socket =
      if is_reference(prev_ref) do
        cancel_async(socket, {:refresh_diagnostics, prev_ref})
      else
        socket
      end

    socket
    |> assign(:diagnostics_request_ref, request_ref)
    |> assign(:loading_diagnostics?, true)
    |> start_async({:refresh_diagnostics, request_ref}, fn -> fetch_diagnostics(request) end)
  end

  def handle_async_result({:refresh_diagnostics, ref}, {:ok, result}, socket) do
    if socket.assigns[:diagnostics_request_ref] == ref do
      socket
      |> assign(:diagnostics_request_ref, nil)
      |> assign(:loading_diagnostics?, false)
      |> apply_diagnostics(result)
    else
      socket
    end
  end

  def handle_async_result({:refresh_diagnostics, ref}, {:exit, _reason}, socket) do
    if socket.assigns[:diagnostics_request_ref] == ref do
      socket
      |> assign(:diagnostics_request_ref, nil)
      |> assign(:loading_diagnostics?, false)
    else
      socket
    end
  end

  def handle_async_result(_name, _result, socket), do: socket

  def diagnostics_request(socket) do
    %{
      srql_query: Map.get(socket.assigns.srql || %{}, :query, ""),
      filter_target: socket.assigns.filter_target,
      filter_agent: socket.assigns.filter_agent,
      limit: socket.assigns.limit,
      current_page: socket.assigns.current_page,
      scope: socket.assigns.current_scope
    }
  end

  def fetch_diagnostics(request) do
    tasks = [
      {:traces, fn -> fetch_traces(request) end},
      {:trace_coverage, fn -> fetch_trace_coverage(request) end},
      {:retention_status, fn -> fetch_retention_status(request) end},
      {:pending_jobs, fn -> fetch_pending_jobs(request) end},
      {:bulk_jobs, fn -> fetch_bulk_jobs(request) end}
    ]

    results =
      tasks
      |> Task.async_stream(
        fn {key, fun} -> {key, fun.()} end,
        max_concurrency: length(tasks),
        ordered: false,
        timeout: @refresh_timeout_ms,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{}, fn
        {:ok, {key, value}}, acc -> Map.put(acc, key, value)
        {:exit, _reason}, acc -> acc
      end)

    traces_result =
      Map.get(results, :traces, %{
        traces: [],
        total_count: 0,
        current_page: request.current_page,
        limit: request.limit
      })

    pending_jobs =
      results
      |> Map.get(:pending_jobs, [])
      |> MtrData.suppress_completed_pending_jobs(traces_result.traces)

    %{
      traces: traces_result.traces,
      total_count: traces_result.total_count,
      current_page: traces_result.current_page,
      limit: traces_result.limit,
      trace_coverage: Map.get(results, :trace_coverage, Config.empty_trace_coverage()),
      mtr_retention_status: Map.get(results, :mtr_retention_status, Config.degraded_retention_status()),
      pending_jobs: pending_jobs,
      bulk_jobs: Map.get(results, :bulk_jobs, [])
    }
  end

  def schedule_refresh(socket) do
    case socket.assigns[:refresh_timer] do
      nil ->
        ref = Process.send_after(self(), :refresh_diagnostics, 250)
        assign(socket, :refresh_timer, ref)

      _ref ->
        socket
    end
  end

  defp apply_diagnostics(socket, result), do: assign(socket, result)

  defp fetch_traces(request) do
    case MtrData.list_traces_paginated(
           target_filter: request.filter_target,
           agent_filter: request.filter_agent,
           srql_query: request.srql_query,
           limit: request.limit,
           page: request.current_page
         ) do
      {:ok, %{rows: traces, total_count: total_count, page: page, per_page: limit}} ->
        %{traces: traces, total_count: total_count, current_page: page, limit: limit}

      {:error, _} ->
        %{traces: [], total_count: 0, current_page: request.current_page, limit: request.limit}
    end
  end

  defp fetch_trace_coverage(request) do
    case MtrData.trace_coverage(
           target_filter: request.filter_target,
           agent_filter: request.filter_agent,
           srql_query: request.srql_query
         ) do
      {:ok, coverage} -> coverage
      {:error, _} -> Config.empty_trace_coverage()
    end
  end

  defp fetch_retention_status(request) do
    MtrData.retention_status(request.scope)
  end

  defp fetch_pending_jobs(request) do
    case MtrData.list_pending_jobs(
           request.scope,
           target_filter: request.filter_target,
           agent_filter: request.filter_agent
         ) do
      {:ok, jobs} -> jobs
      {:error, _} -> []
    end
  end

  defp fetch_bulk_jobs(request) do
    case MtrData.list_bulk_jobs(
           request.scope,
           target_filter: request.filter_target,
           agent_filter: request.filter_agent
         ) do
      {:ok, jobs} -> jobs
      {:error, _} -> []
    end
  end
end
