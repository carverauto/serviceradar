alias ServiceRadar.Analytics.StarRocks
alias ServiceRadar.TelemetryWriter.Settings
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

# Offline fixture rendering has no running Repo; use the default (disabled) read-time redaction policy.
Application.put_env(
  :serviceradar_web_ng,
  :srql_redaction_policy,
  Settings.redaction_policy(Settings.defaults())
)

# An installation with live view on.
Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_enabled, true)
Application.put_env(:serviceradar_web_ng, :camera_relay_webrtc_ice_servers, [%{urls: ["stun:stun.example.com:3478"]}])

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

{documents, files} = Enum.split_with(System.argv(), &(Path.extname(&1) == ".json"))

for path <- files, do: File.write!(path, path |> Path.basename() |> MobileContract.file())

for path <- documents do
  document = path |> Path.basename() |> MobileContract.document() |> Jason.encode!() |> Jason.decode!()
  File.write!(path, [document |> SortedJSON.sort() |> Jason.encode!(pretty: true), "\n"])
end

Supervisor.stop(endpoint)
