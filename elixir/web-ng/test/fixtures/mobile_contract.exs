alias ServiceRadar.Analytics.StarRocks
alias ServiceRadarWebNGWeb.Endpoint
alias ServiceRadarWebNGWeb.MobileContract

# Verified routes read Endpoint configuration; no HTTP server or ServiceRadar app is started.
Application.put_env(:serviceradar_web_ng, Endpoint,
  server: false,
  secret_key_base: String.duplicate("synthetic-contract-key-", 4),
  url: [host: "host01.example.com"]
)

# An installation without the warehouse, so the example has a feature that is missing here.
Application.put_env(:serviceradar_core, StarRocks, enabled: false)

{:ok, _} = Application.ensure_all_started(:phoenix)
{:ok, endpoint} = Endpoint.start_link()

defmodule SortedJSON do
  @moduledoc false
  # Map order differs between runs, and the committed copies must not.
  def sort(%{} = map) do
    map |> Enum.sort() |> Enum.map(fn {key, value} -> {key, sort(value)} end) |> Jason.OrderedObject.new()
  end

  def sort(list) when is_list(list), do: Enum.map(list, &sort/1)
  def sort(value), do: value
end

for path <- System.argv() do
  document = path |> Path.basename() |> MobileContract.document() |> Jason.encode!() |> Jason.decode!()
  File.write!(path, [document |> SortedJSON.sort() |> Jason.encode!(pretty: true), "\n"])
end

Supervisor.stop(endpoint)
