defmodule ServiceRadarCoreElx.CameraRecording.ArchiveUsage do
  @moduledoc """
  Lets this node's uploads share one search for footage that cannot be overwritten.

  The search reads every recording on hold, so it can take seconds. It is
  remembered for 60 seconds. Uploads check the space limit against the current
  total themselves, so an old figure can never take them past it.
  """

  use GenServer

  alias ServiceRadar.Camera.ArchiveCapacity

  @remember_ms 60_000

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc "How much of what the binding's storage holds cannot be overwritten, at most 60 seconds old."
  @spec pinned_bytes(String.t(), GenServer.server()) :: {:ok, non_neg_integer()} | {:error, term()}
  def pinned_bytes(binding_id, server \\ __MODULE__) do
    GenServer.call(server, {:pinned_bytes, binding_id}, :infinity)
  catch
    :exit, {:noproc, _call} -> ArchiveCapacity.pinned_bytes(binding_id)
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       read_fn: Keyword.get(opts, :read_fn, &ArchiveCapacity.pinned_bytes/1),
       clock: Keyword.get(opts, :clock, &DateTime.utc_now/0),
       remembered: nil
     }}
  end

  @impl true
  def handle_call({:pinned_bytes, binding_id}, _from, state) do
    now = state.clock.()

    if recent?(state.remembered, binding_id, now) do
      {:reply, {:ok, state.remembered.bytes}, state}
    else
      case state.read_fn.(binding_id) do
        {:ok, bytes} ->
          {:reply, {:ok, bytes}, %{state | remembered: %{binding_id: binding_id, bytes: bytes, read_at: now}}}

        {:error, _reason} = error ->
          {:reply, error, state}
      end
    end
  end

  defp recent?(%{binding_id: binding_id, read_at: read_at}, binding_id, now),
    do: DateTime.diff(now, read_at, :millisecond) in 0..(@remember_ms - 1)

  defp recent?(_remembered, _binding_id, _now), do: false
end
