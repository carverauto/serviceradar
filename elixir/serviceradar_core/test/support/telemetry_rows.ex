defmodule ServiceRadar.TestSupport.TelemetryRows do
  @moduledoc """
  Runs a synthetic publish through the Rust writer's row transforms. The port
  has no broker or database connection. The test process submits the returned
  rows on its sandbox connection or to the test's loopback Stream Load server.
  """

  alias Ecto.Adapters.SQL
  alias ServiceRadar.Analytics.StarRocks.Destination
  alias ServiceRadar.Analytics.StarRocks.StreamLoad
  alias ServiceRadar.Repo

  @datasets %{"EVENTS" => :events, "METRICS" => :metrics}
  @executable "telemetry_row_fixture"

  def publish(stream, subject, payload, opts) do
    {:ok, []} = publish_with_rules(stream, subject, payload, opts, "")
    :ok
  end

  @doc "Returns the writer's matching candidates separately from the stored batch."
  def publish_with_rules(stream, subject, payload, opts, rules) do
    dataset = Map.fetch!(@datasets, stream)
    mode = if Destination.warehouse?(dataset), do: 1, else: 0
    id = opts[:msg_id] || ""

    request = [
      <<mode, System.system_time(:microsecond)::signed-64>>,
      field(stream),
      field(subject),
      field(id),
      field(rules),
      payload
    ]

    <<^mode, count::32, bytes::32, matches::binary-size(bytes), table_size::32,
      table::binary-size(table_size), size::32, columns::binary-size(size), body::binary>> =
      run(request)

    :ok =
      case mode do
        0 -> copy(table, columns, body, count)
        1 -> load(table, columns, body, count)
      end

    {:ok, candidates(matches)}
  end

  defp candidates(""), do: []

  defp candidates(
         <<size::32, id::binary-size(size), ns::signed-64, increment::signed-64, tail::binary>>
       ) do
    [{id, DateTime.from_unix!(ns, :nanosecond), increment} | candidates(tail)]
  end

  defp field(s), do: [<<byte_size(s)::32>>, s]

  defp executable do
    path =
      case System.get_env("TEST_TMPDIR") do
        nil ->
          target =
            System.get_env("CARGO_TARGET_DIR") || Path.expand("../../../../target", __DIR__)

          Path.join([target, "debug", "examples", @executable])

        dir ->
          Path.join([dir, "rust", "telemetry-writer", @executable])
      end

    if !File.regular?(path) do
      raise "missing Rust test fixture #{path}. For Mix, run " <>
              "sfw cargo build --locked -p serviceradar-telemetry-writer --example #{@executable}"
    end

    path
  end

  defp run(request) do
    # Test database and service credentials belong to the test process only.
    unset = Enum.map(System.get_env(), fn {key, _} -> {String.to_charlist(key), false} end)

    port =
      Port.open({:spawn_executable, executable()}, [:binary, :exit_status, packet: 4, env: unset])

    try do
      true = Port.command(port, request)
      receive_result(port, nil)
    after
      if Port.info(port), do: Port.close(port)
    end
  end

  defp receive_result(port, result) do
    receive do
      {^port, {:data, data}} when is_nil(result) -> receive_result(port, data)
      {^port, {:exit_status, 0}} when is_binary(result) -> result
      {^port, {:exit_status, status}} -> raise "Rust telemetry fixture failed (exit #{status})"
    after
      15_000 -> raise "Rust telemetry fixture did not finish"
    end
  end

  # Keep the COPY and ON CONFLICT behavior of the production sink. The test
  # may publish several batches in a single transaction, hence a fresh stage.
  defp copy(table, columns, body, count) when table in ["ocsf_events", "timeseries_metrics"] do
    true = Regex.match?(~r/\A"[a-z0-9_]+"(?:, "[a-z0-9_]+")*\z/, columns)
    stage = "fixture_#{table}_#{System.unique_integer([:positive])}"

    {:ok, :ok} =
      Repo.transaction(fn ->
        Repo.query!(
          "CREATE TEMP TABLE #{stage} (LIKE platform.#{table} INCLUDING DEFAULTS) ON COMMIT DROP"
        )

        sink = SQL.stream(Repo, "COPY #{stage} (#{columns}) FROM STDIN WITH (FORMAT binary)")
        _ = Enum.into([body], sink)
        %{rows: [[^count]]} = Repo.query!("SELECT count(*) FROM pg_temp.#{stage}")

        Repo.query!(
          "INSERT INTO platform.#{table} (#{columns}) SELECT #{columns} FROM pg_temp.#{stage} ON CONFLICT DO NOTHING"
        )

        Repo.query!("DROP TABLE pg_temp.#{stage}")
        :ok
      end)

    :ok
  end

  # Adapt the writer's CSV batches for the existing StreamLoadFE test server.
  defp load(table, columns, body, count) do
    %{fe_http: "http://127.0.0.1:" <> _} = config = Destination.client_config()
    keys = String.split(columns, ",")

    rows =
      for row <- :binary.split(body, <<0x1E>>, [:global, :trim]) do
        values = :binary.split(row, <<0x1F>>, [:global])
        true = length(values) == length(keys)

        Map.new(Enum.zip(keys, values), fn
          {key, "\\N"} -> {key, nil}
          pair -> pair
        end)
      end

    ^count = length(rows)
    {:ok, _} = StreamLoad.persist(table, rows, config: config)
    :ok
  end
end
