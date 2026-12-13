defmodule ServiceRadarCoreElx.CameraRecording.ArchiveUsage do
  @moduledoc """
  Shares one archive usage query between this node's upload jobs.

  Remembers what one bucket holds for up to 60 seconds. A remembered figure can
  hold an upload, or admit one that stays below high water. From there to the
  limit every upload reads the bucket again.

  Uploads admitted below high water are added to the remembered figure, so a
  minute of uploads cannot carry it past high water unnoticed.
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

    with :miss <- recall(state.remembered, binding_id, budget, next_bytes, now),
         {:ok, usage} <- state.usage_fn.(binding_id, now) do
      usage = Map.take(usage, [:stored_bytes, :pinned_bytes])
      {:reply, {:ok, usage}, remember(state, binding_id, usage, budget, next_bytes, now)}
    else
      {:ok, usage, read_at} ->
        {:reply, {:ok, usage}, remember(state, binding_id, usage, budget, next_bytes, read_at)}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp recall(%{binding_id: binding_id, usage: usage, read_at: read_at}, binding_id, budget, next_bytes, now) do
    recent? = DateTime.diff(now, read_at, :millisecond) in 0..(@remember_ms - 1)

    if recent? and
         (ArchiveCapacity.paused?(budget, usage, next_bytes) or below_high_water?(budget, usage, next_bytes)),
       do: {:ok, usage, read_at},
       else: :miss
  end

  defp recall(_remembered, _binding_id, _budget, _next_bytes, _now), do: :miss

  defp remember(state, binding_id, usage, budget, next_bytes, read_at) do
    admitted? =
      below_high_water?(budget, usage, next_bytes) and not ArchiveCapacity.paused?(budget, usage, next_bytes)

    usage = if admitted?, do: Map.update!(usage, :stored_bytes, &(&1 + next_bytes)), else: usage
    %{state | remembered: %{binding_id: binding_id, usage: usage, read_at: read_at}}
  end

  defp below_high_water?(budget, usage, next_bytes), do: usage.stored_bytes + next_bytes < budget.high_water_bytes
end
