defmodule ServiceRadarCoreElx.CameraRecording.ArchiveUsage do
  @moduledoc """
  Lets this node's waiting upload jobs share one archive usage query.

  Remembers what one bucket holds for up to 60 seconds, only to hold uploads. An
  upload the remembered figure would not hold reads the bucket again.
  """

  use GenServer

  alias ServiceRadar.Camera.ArchiveCapacity

  @remember_ms 60_000

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "What the binding's bucket holds, recent enough to decide on an upload of `next_bytes`."
  @spec read(String.t(), ArchiveCapacity.budget(), non_neg_integer(), GenServer.server()) ::
          {:ok, %{stored_bytes: non_neg_integer(), pinned_bytes: non_neg_integer()}} | {:error, term()}
  def read(binding_id, budget, next_bytes, server \\ __MODULE__) do
    GenServer.call(server, {:read, binding_id, budget, next_bytes}, :infinity)
  catch
    :exit, {:noproc, _call} -> ArchiveCapacity.usage(binding_id, DateTime.utc_now())
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       usage_fn: Keyword.get(opts, :usage_fn, &ArchiveCapacity.usage/2),
       clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
       remembered: nil
     }}
  end

  @impl true
  def handle_call({:read, binding_id, budget, next_bytes}, _from, state) do
    now = state.clock.()

    if holds?(state.remembered, binding_id, budget, next_bytes, now) do
      {:reply, {:ok, state.remembered.usage}, state}
    else
      case state.usage_fn.(binding_id, now) do
        {:ok, usage} ->
          usage = Map.take(usage, [:stored_bytes, :pinned_bytes])
          {:reply, {:ok, usage}, %{state | remembered: %{binding_id: binding_id, usage: usage, read_at: now}}}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end
  end

  defp holds?(%{binding_id: binding_id, usage: usage, read_at: read_at}, binding_id, budget, next_bytes, now) do
    DateTime.diff(now, read_at, :millisecond) in 0..(@remember_ms - 1) and
      ArchiveCapacity.paused?(budget, usage, next_bytes)
  end

  defp holds?(_remembered, _binding_id, _budget, _next_bytes, _now), do: false
end
