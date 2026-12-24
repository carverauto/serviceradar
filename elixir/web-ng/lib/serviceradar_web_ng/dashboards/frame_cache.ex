defmodule ServiceRadarWebNG.Dashboards.FrameCache do
  @moduledoc """
  Keeps the rows of a package frame for a few seconds.

  A phone asks for each panel and map layer by itself, and several of them often
  read the same frame. Requests for a frame that is still being read wait for that
  read instead of starting another one, and get its error when it fails.

  The rows stay in ETS; the process only says who reads and when to forget.
  """

  use GenServer

  @keep_ms 5_000
  # Above this size new results are not kept.
  @max_bytes 268_435_456

  @doc "For how long a result is kept."
  @spec keep_ms() :: pos_integer()
  def keep_ms, do: @keep_ms

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    opts = Keyword.validate!(opts, name: __MODULE__, keep_ms: @keep_ms)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc """
  The result of `load`, or of an equal call that is running or finished moments
  ago. `key` must hold everything the result depends on, the user included.
  """
  @spec fetch(term(), (-> result), atom()) :: result when result: term()
  def fetch(key, load, cache \\ __MODULE__) do
    with :error <- lookup(cache, key),
         :load <- GenServer.call(cache, {:claim, key}, :infinity) do
      try do
        result = load.()
        if :ets.info(cache, :memory) * :erlang.system_info(:wordsize) < @max_bytes, do: :ets.insert(cache, {key, result})
        result
      after
        GenServer.cast(cache, {:release, key})
      end
    else
      {:ok, result} ->
        result

      :released ->
        # Nothing is there when the reader died or the cache is full.
        case lookup(cache, key) do
          {:ok, result} -> result
          :error -> load.()
        end
    end
  end

  defp lookup(cache, key) do
    case :ets.lookup(cache, key) do
      [{_key, result}] -> {:ok, result}
      [] -> :error
    end
  end

  @impl true
  def init(opts) do
    table = :ets.new(opts[:name], [:named_table, :public, read_concurrency: true])
    {:ok, %{table: table, keep_ms: opts[:keep_ms], readers: %{}}}
  end

  @impl true
  def handle_call({:claim, key}, {pid, _tag} = from, %{readers: readers} = state) do
    case readers do
      %{^key => reader} ->
        reader = %{reader | waiting: [from | reader.waiting]}
        {:noreply, %{state | readers: %{readers | key => reader}}}

      _ ->
        if :ets.member(state.table, key) do
          {:reply, :released, state}
        else
          reader = %{monitor: Process.monitor(pid), waiting: []}
          {:reply, :load, %{state | readers: Map.put(readers, key, reader)}}
        end
    end
  end

  @impl true
  def handle_cast({:release, key}, state), do: {:noreply, release(state, key)}

  @impl true
  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.readers, fn {_key, reader} -> reader.monitor == monitor end) do
      {key, _reader} -> {:noreply, release(state, key)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:forget, key}, state) do
    :ets.delete(state.table, key)
    {:noreply, state}
  end

  defp release(state, key) do
    {reader, readers} = Map.pop!(state.readers, key)
    Process.demonitor(reader.monitor, [:flush])
    Enum.each(reader.waiting, &GenServer.reply(&1, :released))
    Process.send_after(self(), {:forget, key}, state.keep_ms)
    %{state | readers: readers}
  end
end
