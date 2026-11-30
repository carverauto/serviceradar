defmodule ServiceRadarWebNG.StarRocksWorkloadTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Analytics.StarRocks.MySQL

  @moduletag :db_free

  # web-ng serves the interactive reads. Its config is what keeps them out of
  # the background group core's pool pins to.
  test "web-ng's warehouse sessions are pinned to the interactive group" do
    parent = self()
    {module, function, args} = MySQL.connection_opts([])[:after_connect]

    record = fn :conn, sql ->
      send(parent, {:session, sql})
      {:ok, %{}}
    end

    assert apply(module, function, [:conn | args] ++ [record]) == :ok
    assert_received {:session, "SET resource_group = 'sr_interactive'"}
    refute_received {:session, "SET resource_group = 'sr_background'"}
  end
end
