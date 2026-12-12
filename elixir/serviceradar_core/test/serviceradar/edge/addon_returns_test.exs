defmodule ServiceRadar.Edge.AddonReturnsTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Edge.AddonReturn
  alias ServiceRadar.Edge.AddonReturns

  defp message(n, instance \\ "one") do
    time = System.system_time(:nanosecond)

    %{
      topic: "addons.returns.sample.v1",
      body: <<0, 255>>,
      reply_to: "$JS.ACK.ADDON_RETURNS.addon-returns-v1.1.#{n}.#{n}.#{time}.0",
      headers: [
        {"Sr-Agent-Id", "agent"},
        {"sr-addon-instance", instance},
        {"Nats-Msg-Id", "r#{n}"}
      ]
    }
  end

  test "requires one unambiguous address and opaque bounded bytes" do
    m = message(1)

    assert {:ok, {"agent", "sample", "one"}, %{payload: "AP8=", return_id: "r1"}} =
             AddonReturn.decode(m)

    assert :invalid = AddonReturn.decode(%{m | body: :binary.copy("x", 65_537)})
    assert :invalid = AddonReturn.decode(%{m | headers: tl(m.headers)})
    assert :invalid = AddonReturn.decode(%{m | headers: [{"sr-agent-id", "other"} | m.headers]})
    assert :invalid = AddonReturn.decode(%{m | topic: "addons.returns.*.v1"})
    assignments = [%{id: "one", addon_package: %{addon_id: "sample", status: :approved}}]
    assert AddonReturn.assigned?(assignments, "sample", "one")
    refute AddonReturn.assigned?(assignments, "sample", "two")
    refute AddonReturn.assigned?(assignments, "other", "one")
  end

  test "offline instance holds its head while other instances can finish" do
    parent = self()
    publish = fn _, topic, signal -> send(parent, {topic, signal}) end

    deliver = fn _, frame ->
      send(parent, {:delivering, frame.return_id, self()})

      receive do
        {:finish, outcome} -> outcome
      after
        2000 -> :retry
      end
    end

    {:ok, state} = AddonReturns.init(deliver: deliver, publish: publish)
    assert_receive :connect
    a = message(1)
    b = message(2)
    c = message(3, "two")
    {:noreply, state} = AddonReturns.handle_info({:msg, a}, state)
    {:noreply, state} = AddonReturns.handle_info({:msg, b}, state)
    {:noreply, state} = AddonReturns.handle_info({:msg, c}, state)
    assert_receive {:delivering, "r1", first}, 1000
    assert_receive {:delivering, "r3", other}, 1000
    refute_received {:delivering, "r2", _}
    state = finish(state, first, :retry)
    refute_received {_, "+ACK"}
    state = finish(state, other, :ack)
    assert_received {topic, "+ACK"}
    assert topic == c.reply_to
    {:noreply, state} = AddonReturns.handle_info({:retry, {"agent", "sample", "one"}}, state)
    assert_receive {:delivering, "r1", retry}, 1000
    state = finish(state, retry, :ack)
    assert_received {topic2, "+ACK"}
    assert topic2 == a.reply_to
    assert_receive {:delivering, "r2", second}, 1000
    state = finish(state, second, :ack)
    assert state.pending == %{}
  end

  defp finish(state, pid, outcome) do
    send(pid, {:finish, outcome})
    assert_receive {ref, ^outcome} when is_reference(ref), 1000
    {:noreply, state} = AddonReturns.handle_info({ref, outcome}, state)
    state
  end
end
