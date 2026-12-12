defmodule ServiceRadar.Edge.AddonReturnsNatsTest do
  @moduledoc """
  Core's add-on return coordinator on a real, disposable JetStream broker: what
  waits for an offline agent neither stalls other instances, nor is lost when
  the stream fills, nor is overtaken after the coordinator restarts.

  Runs as its own Bazel target (`addon_returns_nats_test`), which stages the
  hermetic nats-server binary under TEST_TMPDIR/external.
  """
  use ExUnit.Case, async: false

  alias ServiceRadar.Edge.AddonReturns

  @moduletag timeout: 120_000

  @subject "addons.returns.ref-addon.v1"

  setup do
    {:ok, _} = Application.ensure_all_started(:gnat)

    [executable] =
      Path.wildcard(Path.join(System.fetch_env!("TEST_TMPDIR"), "external/*/nats-server"))

    dir =
      Path.join(System.fetch_env!("TEST_TMPDIR"), "returns-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    {os_pid, port} = start_broker(executable, dir)

    start_supervised!(%{
      id: :nats,
      start: {Gnat, :start_link, [%{host: "127.0.0.1", port: port}, [name: :serviceradar_nats]]}
    })

    previous = Application.get_env(:serviceradar_core, AddonReturns)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:serviceradar_core, AddonReturns, previous),
        else: Application.delete_env(:serviceradar_core, AddonReturns)

      System.cmd(executable, ["--signal", "quit=#{os_pid}"], stderr_to_stdout: true)
    end)

    :ok
  end

  test "a backlog for an offline agent neither stalls others nor loses its order" do
    configure(16_777_216)
    coordinator = start_coordinator(offline: "agent-offline")

    waiting = for n <- 1..300, do: "waiting-#{n}"
    Enum.each(waiting, &assert(:stored = publish("agent-offline", &1, "payload")))
    assert :stored = publish("agent-online", "online-1", "payload")
    assert_receive {:delivered, "agent-online", "online-1"}, 15_000

    assert %{"config" => %{"max_ack_pending" => 20_000}} =
             js("$JS.API.CONSUMER.INFO.ADDON_RETURNS.addon-returns-v1")

    # The agent comes back after core restarts, with newer returns waiting too.
    stop_supervised!(coordinator)
    newer = for n <- 301..310, do: "waiting-#{n}"
    Enum.each(newer, &assert(:stored = publish("agent-offline", &1, "payload")))
    start_coordinator([])

    assert collect("agent-offline", 310) == waiting ++ newer
    refute_receive {:delivered, _, _}, 1_000
    assert stored() == 0
  end

  test "a full stream refuses the next return and keeps the waiting ones" do
    configure(65_536)
    coordinator = start_coordinator(offline: "agent-offline")

    accepted =
      1..100
      |> Stream.map(&"return-#{&1}")
      |> Enum.take_while(&(publish("agent-offline", &1, :binary.copy("x", 4_096)) == :stored))

    assert length(accepted) in 2..99
    stop_supervised!(coordinator)
    start_coordinator([])

    assert collect("agent-offline", length(accepted)) == accepted
    await_empty()
    assert :stored = publish("agent-offline", "after-drain", :binary.copy("x", 4_096))
  end

  defp configure(max_bytes) do
    Application.put_env(:serviceradar_core, AddonReturns, max_bytes: max_bytes, replicas: 1)
  end

  # Starts the coordinator and waits until its stream takes returns. The agent
  # named `offline` is unreachable; every other agent delivers at once.
  defp start_coordinator(opts) do
    owner = self()
    offline = opts[:offline]

    deliver = fn {agent, _addon, _instance}, frame ->
      if agent == offline do
        :retry
      else
        send(owner, {:delivered, agent, frame.return_id})
        :ack
      end
    end

    start_supervised!({AddonReturns, deliver: deliver}, id: :coordinator)
    await(fn -> match?(%{"config" => _}, js("$JS.API.STREAM.INFO.ADDON_RETURNS")) end)
    :coordinator
  end

  defp publish(agent, id, body) do
    headers = [{"Sr-Agent-Id", agent}, {"Sr-Addon-Instance", "i1"}, {"Nats-Msg-Id", id}]

    {:ok, %{body: reply}} =
      Gnat.request(:serviceradar_nats, @subject, body, headers: headers, receive_timeout: 5_000)

    case Jason.decode!(reply) do
      %{"error" => _} -> :refused
      %{"seq" => _} -> :stored
    end
  end

  defp collect(agent, count) do
    for _ <- 1..count do
      assert_receive {:delivered, ^agent, id}, 15_000
      id
    end
  end

  defp stored, do: js("$JS.API.STREAM.INFO.ADDON_RETURNS")["state"]["messages"]

  defp await_empty, do: await(fn -> stored() == 0 end)

  defp js(topic) do
    {:ok, %{body: body}} = Gnat.request(:serviceradar_nats, topic, "", receive_timeout: 5_000)
    Jason.decode!(body)
  end

  defp await(check, attempts \\ 200) do
    cond do
      check.() ->
        :ok

      attempts == 0 ->
        flunk("condition not reached")

      true ->
        Process.sleep(50)
        await(check, attempts - 1)
    end
  end

  defp start_broker(executable, dir) do
    args =
      ~w(-js -a 127.0.0.1 -p -1) ++
        ["-sd", Path.join(dir, "store"), "--ports_file_dir", dir, "-l", Path.join(dir, "log")]

    port = Port.open({:spawn_executable, executable}, [:binary, args: args])
    {:os_pid, pid} = Port.info(port, :os_pid)
    ports = Path.join(dir, "nats-server_#{pid}.ports")
    await(fn -> match?({:ok, %{"nats" => [_]}}, read_ports(ports)) end)
    {:ok, %{"nats" => [uri]}} = read_ports(ports)
    {pid, URI.parse(uri).port}
  end

  defp read_ports(path) do
    with {:ok, body} <- File.read(path), do: Jason.decode(body)
  end
end
