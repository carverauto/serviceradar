defmodule ServiceRadar.Inventory.PassiveVisibility.Cache do
  @moduledoc """
  Owns the shared ETS table used for short-lived passive visibility rollups.

  Reads and writes go straight to the public named ETS table without
  serializing through this process.
  """

  use GenServer

  alias ServiceRadar.Inventory.PassiveVisibility

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    table = PassiveVisibility.cache_table()

    if :ets.whereis(table) == :undefined do
      :ets.new(table, [
        :named_table,
        :set,
        :public,
        read_concurrency: true,
        write_concurrency: true
      ])
    end

    {:ok, %{table: table}}
  end
end
