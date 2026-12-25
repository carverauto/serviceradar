defmodule ServiceRadar.EventWriter.PipelineFailureTest do
  @moduledoc """
  What becomes of a message whose batch failed: stored later, stored without the message that
  spoiled its batch, or given up. Each delivery runs the batch and acknowledges it as the
  pipeline does.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Ash.Error.Unknown.UnknownError
  alias Broadway.Message
  alias ServiceRadar.EventWriter.BatchRun
  alias ServiceRadar.EventWriter.FailureLog
  alias ServiceRadar.EventWriter.Pipeline
  alias ServiceRadar.EventWriter.RetryLimit
  alias ServiceRadar.EventWriter.TransientMessageError

  @moduletag :db_free

  @limit 5

  defmodule Store do
    @moduledoc false
    # Stores a batch whole or not at all, as one load or insert does. `:down` is what every
    # write answers while the store is unavailable; a "bad" message is one it can never hold.
    use Agent

    def start_link(_opts),
      do: Agent.start_link(fn -> %{down: nil, stored: [], writes: 0} end, name: __MODULE__)

    def down(answer), do: Agent.update(__MODULE__, &%{&1 | down: answer})
    def get(key), do: Agent.get(__MODULE__, &Map.fetch!(&1, key))

    def process_batch(messages) do
      data = Enum.map(messages, & &1.data)
      Agent.update(__MODULE__, &%{&1 | writes: &1.writes + 1})

      case get(:down) do
        {:raise, error} -> raise error
        {:error, _reason} = error -> error
        nil -> store(data)
      end
    end

    defp store(data) do
      if Enum.any?(data, &String.starts_with?(&1, "bad")) do
        raise ArgumentError, "row the store can never hold"
      else
        Agent.update(__MODULE__, &%{&1 | stored: &1.stored ++ data})
        {:ok, length(data)}
      end
    end
  end

  setup do
    start_supervised!(FailureLog)
    start_supervised!(Store)
    :ok
  end

  test "a batch that waits out an outage longer than the retry limit is stored" do
    outages = [
      {:raise, %DBConnection.ConnectionError{message: "connection refused"}},
      {:error, %DBConnection.ConnectionError{message: "connection not available"}},
      {:error, postgres_error("57P01")},
      {:error, postgres_error("53300")},
      {:error, postgres_error("25006")},
      {:error, {:rows, postgres_error("40P01")}},
      {:error,
       %Ash.Error.Unknown{
         errors: [
           %UnknownError{
             error: "** (DBConnection.ConnectionError) tcp recv: closed"
           }
         ]
       }},
      {:error,
       {:warehouse_load, :logs, {:load_status, "Fail", "too many versions, limit: 1000", "sr-1"}}},
      {:error, Ash.Error.to_error_class(postgres_error("57P01", "FATAL"))},
      {:error, rendered_in_ash(postgres_error("57P01", "FATAL"))},
      {:error, rendered_in_ash(postgres_error("40001"))},
      {:error, [Ash.Error.to_error_class(%DBConnection.ConnectionError{message: "closed"})]},
      {:error, [Ash.Error.to_error_class(rendered_in_ash(postgres_error("08006")))]},
      {:error, {:direct_session_unavailable, :connect_timeout}},
      {:error, :alert_evaluation_capability_unavailable},
      {:error, :alert_evaluation_draining},
      {:error, :legacy_alert_evaluator_present}
    ]

    for {outage, index} <- Enum.with_index(outages) do
      names = ["a#{index}", "b#{index}"]
      Store.down(outage)

      for delivery <- 1..(@limit * 2) do
        assert [{:nack, delay}, {:nack, delay}] = deliver(names, delivery), inspect(outage)
        assert delay >= 10_000
      end

      Store.down(nil)
      assert deliver(names, @limit * 2 + 1) == [:ack, :ack]
      assert Enum.take(Store.get(:stored), -2) == names
    end
  end

  test "a message that can never be stored is given up at the limit and its batch is stored" do
    names = ["a", "b", "bad", "c", "d"]

    log =
      capture_log(fn ->
        for delivery <- 1..(@limit - 1) do
          assert Enum.all?(deliver(names, delivery), &match?({:nack, _delay}, &1))
        end

        assert deliver(names, @limit) == [:ack, :ack, :term, :ack, :ack]
      end)

    assert Store.get(:stored) == ["a", "b", "c", "d"]
    assert log =~ "EventWriter gave up on a message it could not store"
  end

  # The batch is taken apart only when it would otherwise be lost: until then a failure no
  # message caused costs one write per delivery.
  test "a failing batch is written once per delivery before the limit" do
    capture_log(fn ->
      for delivery <- 1..(@limit - 1), do: deliver(["a", "b", "bad", "c"], delivery)
    end)

    assert Store.get(:writes) == @limit - 1
  end

  # The broker's count also holds deliveries that waited out an outage or that the producer
  # returned unread, so it must not decide that a message is given up.
  test "a high delivery count alone does not end a message" do
    capture_log(fn ->
      assert [{:nack, _delay}] = deliver(["bad"], @limit * 10)
    end)
  end

  test "a store that fails while a batch is taken apart loses nothing" do
    names = ["a", "bad"]

    capture_log(fn ->
      for delivery <- 1..(@limit - 1), do: deliver(names, delivery)

      Store.down({:raise, postgres_error("57P03")})
      assert Enum.all?(deliver(names, @limit), &match?({:nack, _delay}, &1))

      Store.down(nil)
      assert deliver(names, @limit + 1) == [:ack, :term]
    end)
  end

  test "a database error about the values is not taken for an outage" do
    messages = messages(["a"], 1)

    permanent = [
      postgres_error("22P02"),
      postgres_error("23502"),
      postgres_error("42P01"),
      %Postgrex.Error{postgres: %{code: :unknown, pg_code: "5"}},
      Ash.Error.to_error_class(postgres_error("23502")),
      rendered_in_ash(postgres_error("22P02")),
      rendered_in_ash(postgres_error("23502", "ERROR", "null in column 08006 (synthetic)")),
      [Ash.Error.to_error_class(rendered_in_ash(postgres_error("42P01")))],
      {:session_unavailable, :connect_timeout}
    ]

    for reason <- permanent do
      Store.down({:error, reason})
      assert {:error, ^reason} = BatchRun.run(Store, messages, fn _ -> false end)
    end

    Store.down({:error, postgres_error("08006")})

    assert {:error, %TransientMessageError{}} =
             BatchRun.run(Store, messages, fn _ -> false end)
  end

  defp postgres_error(sqlstate, severity \\ "ERROR", message \\ "synthetic") do
    Postgrex.Error.exception(postgres: %{code: sqlstate, severity: severity, message: message})
  end

  # What Ash holds for an exception raised inside an action: its rendered text.
  defp rendered_in_ash(exception),
    do: UnknownError.exception(error: Exception.format(:error, exception, []))

  # One delivery of a batch: what each message was answered, in order.
  defp deliver(names, delivery) do
    messages = messages(names, delivery)

    failed =
      case BatchRun.run(Store, messages, &RetryLimit.last_attempt?/1) do
        {:ok, _count} -> %{}
        {:incomplete, _count, failures} -> Map.new(failures)
        {:error, reason} -> Map.new(messages, &{&1, reason})
      end

    {bad, good} = Enum.split_with(messages, &Map.has_key?(failed, &1))
    Pipeline.ack(:ack_ref, good, Enum.map(bad, &Message.failed(&1, failed[&1])))

    for name <- names do
      assert_received {:answer, ^name, action}
      action
    end
  end

  defp messages(names, delivery) do
    parent = self()

    for name <- names do
      %Message{
        data: name,
        metadata: %{
          subject: "logs.synthetic",
          jetstream_ack: %{
            stream: "events",
            consumer: "synthetic",
            delivery_count: delivery,
            stream_sequence: :erlang.phash2(name)
          },
          max_deliver: @limit
        },
        acknowledger:
          {Pipeline, :ack_ref,
           %{
             ack_fun: fn action ->
               send(parent, {:answer, name, action})
               :ok
             end
           }}
      }
    end
  end
end
