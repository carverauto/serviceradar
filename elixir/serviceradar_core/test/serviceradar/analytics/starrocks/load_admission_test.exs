defmodule ServiceRadar.Analytics.StarRocks.LoadAdmissionTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Analytics.StarRocks.LoadAdmission

  @moduletag :db_free

  test "only the Core replica count divides Core's deployment budget" do
    names = ["SERVICERADAR_CORE_REPLICAS", "EVENT_WRITER_WORKERS"]
    previous = Map.new(names, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(previous, fn
        {name, nil} -> System.delete_env(name)
        {name, value} -> System.put_env(name, value)
      end)
    end)

    System.put_env("EVENT_WRITER_WORKERS", "4")
    System.delete_env("SERVICERADAR_CORE_REPLICAS")
    assert {:ok, %{limit: 10}} = LoadAdmission.init(max_in_flight: 10)

    for {value, expected} <- [{"3", 3}, {"11", 1}, {"0", 10}, {"-2", 10}, {"2x", 10}] do
      System.put_env("SERVICERADAR_CORE_REPLICAS", value)
      assert {:ok, %{limit: ^expected}} = LoadAdmission.init(max_in_flight: 10)
    end
  end
end
