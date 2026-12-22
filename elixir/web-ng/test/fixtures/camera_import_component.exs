alias ServiceRadarWebNGWeb.DeviceLive.IndexView.ImportModal
alias ServiceRadarWebNGWeb.Endpoint

# Verified routes read Endpoint configuration; no HTTP server or ServiceRadar app is started.
Application.put_env(:serviceradar_web_ng, Endpoint,
  server: false,
  secret_key_base: String.duplicate("synthetic-component-key-", 4),
  url: [host: "example.test"],
  live_view: [signing_salt: "synthetic-component-salt"]
)

{:ok, _} = Application.ensure_all_started(:phoenix)
{:ok, endpoint} = Endpoint.start_link()

upload = %Phoenix.LiveView.UploadConfig{
  ref: "phx-csv_file",
  name: :csv_file,
  accept: ".csv",
  entries: [],
  errors: [],
  auto_upload?: false,
  max_entries: 1
}

assigns = %{__changed__: nil, uploads: %{csv_file: upload}, import_preset: :cameras}
html = assigns |> ImportModal.import_csv_modal() |> Phoenix.HTML.Safe.to_iodata()
File.write!(hd(System.argv()), ["<!doctype html><meta charset=utf-8>", html])

Supervisor.stop(endpoint)
