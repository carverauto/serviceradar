defmodule ServiceRadar.TestSupport.ReconcilerBrokers do
  @moduledoc false

  defmodule PlacementFailingConnection do
    @moduledoc false
    # A JetStream server with room for every stream except `mtr_results`, whose
    # creation is refused with err 10005 until `failures` attempts have failed.
    # Retired durables: `already-gone` is absent, `server-refuses` cannot be
    # deleted, any other is deleted.

    use GenServer

    def child_spec({test_pid, failures}) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [{test_pid, failures}]},
        restart: :temporary
      }
    end

    def start_link(args), do: GenServer.start_link(__MODULE__, args)

    @impl true
    def init({test_pid, failures}),
      do: {:ok, %{test_pid: test_pid, failures: failures, request_count: 0}}

    @impl true
    def handle_call({:request, request}, _from, state) do
      {body, state} = respond(request.topic, state)
      inbox = "_INBOX.reconciler-test.#{state.request_count}"
      send(request.recipient, {:msg, %{topic: inbox, body: Jason.encode!(body)}})
      send(state.test_pid, {:jetstream_request, request.topic, request.body})
      {:reply, {:ok, inbox}, %{state | request_count: state.request_count + 1}}
    end

    def handle_call({:unsub, _sid, _opts}, _from, state), do: {:reply, :ok, state}

    defp respond("$JS.API.STREAM.NAMES", state), do: {%{"streams" => []}, state}

    defp respond("$JS.API.STREAM.CREATE.mtr_results", %{failures: failures} = state)
         when failures > 0 do
      error = %{
        "code" => 400,
        "err_code" => 10_005,
        "description" => "no suitable peers for placement, insufficient storage"
      }

      {%{"error" => error}, %{state | failures: failures - 1}}
    end

    defp respond("$JS.API.STREAM.CREATE." <> _stream, state),
      do: {%{"type" => "io.nats.jetstream.api.v1.stream_create_response"}, state}

    defp respond("$JS.API.CONSUMER.DELETE.events.already-gone", state),
      do: {%{"error" => %{"code" => 404, "err_code" => 10_014}}, state}

    defp respond("$JS.API.CONSUMER.DELETE.events.server-refuses", state),
      do: {%{"error" => %{"code" => 500, "description" => "jetstream unavailable"}}, state}

    defp respond(topic, state) do
      cond do
        String.contains?(topic, ".CONSUMER.INFO.") ->
          {%{"error" => %{"code" => 404, "description" => "consumer not found"}}, state}

        String.contains?(topic, ".CONSUMER.DURABLE.CREATE.") ->
          {%{"type" => "io.nats.jetstream.api.v1.consumer_create_response"}, state}

        String.contains?(topic, ".CONSUMER.DELETE.") ->
          {%{"success" => true}, state}

        true ->
          raise "unexpected JetStream request: #{topic}"
      end
    end
  end

  defmodule EdgeCutoverServer do
    @moduledoc false
    # A JetStream server holding edge-record source streams in `limits`
    # retention with scripted consumer backlogs. DELETE removes the stream; a
    # later CREATE restores it with the created retention. CONSUMER.INFO
    # reports the scripted backlog while the stream and its durable exist.

    use GenServer

    def child_spec({test_pid, streams}) do
      %{
        id: __MODULE__,
        start: {__MODULE__, :start_link, [{test_pid, streams}]},
        restart: :temporary
      }
    end

    def start_link(args), do: GenServer.start_link(__MODULE__, args)

    @impl true
    def init({test_pid, streams}), do: {:ok, %{test_pid: test_pid, streams: streams}}

    @impl true
    def handle_call({:request, request}, _from, state) do
      {body, state} = respond(request.topic, request.body, state)
      inbox = "_INBOX.cutover-test.#{System.unique_integer([:positive])}"
      send(request.recipient, {:msg, %{topic: inbox, body: Jason.encode!(body)}})
      send(state.test_pid, {:jetstream_request, request.topic, request.body})
      {:reply, {:ok, inbox}, state}
    end

    def handle_call({:unsub, _sid, _opts}, _from, state), do: {:reply, :ok, state}

    defp respond("$JS.API.STREAM.NAMES", body, state) do
      %{"subject" => subject} = Jason.decode!(body)

      names =
        for {name, stream} <- state.streams,
            not stream.deleted and stream.subject == subject,
            do: name

      {%{"streams" => if(names == [], do: nil, else: names)}, state}
    end

    defp respond("$JS.API.STREAM.INFO." <> name, _body, state) do
      case Map.fetch!(state.streams, name) do
        %{deleted: true} ->
          {%{"error" => %{"code" => 404, "description" => "stream not found"}}, state}

        stream ->
          {%{
             "config" => %{
               "name" => name,
               "retention" => stream.retention,
               "sealed" => stream.sealed
             },
             "state" => %{"bytes" => stream.stored}
           }, state}
      end
    end

    defp respond("$JS.API.STREAM.UPDATE." <> name, body, state) do
      decoded = Jason.decode!(body)

      # Like JetStream, the fake refuses to reshape a sealed stream: only the
      # cutover unseals it. Updates on an unsealed stream apply normally.
      case Map.fetch!(state.streams, name) do
        %{sealed: true} ->
          {%{"error" => %{"code" => 400, "description" => "stream is sealed"}}, state}

        _stream ->
          streams = Map.update!(state.streams, name, &%{&1 | sealed: decoded["sealed"]})
          {%{"config" => decoded}, %{state | streams: streams}}
      end
    end

    defp respond("$JS.API.STREAM.DELETE." <> name, _body, state) do
      streams =
        Map.update!(state.streams, name, &%{&1 | deleted: true, consumer_exists: false})

      {%{"success" => true}, %{state | streams: streams}}
    end

    defp respond("$JS.API.STREAM.CREATE." <> name, body, state) do
      case Map.fetch!(state.streams, name) do
        %{create_error: message} when is_binary(message) ->
          {%{"error" => %{"description" => message}}, state}

        _stream ->
          %{"retention" => retention} = Jason.decode!(body)

          streams =
            Map.update!(state.streams, name, fn stream ->
              %{
                stream
                | deleted: false,
                  retention: retention,
                  sealed: false,
                  stored: 0,
                  consumer_exists: false
              }
            end)

          {%{"type" => "io.nats.jetstream.api.v1.stream_create_response"},
           %{state | streams: streams}}
      end
    end

    defp respond("$JS.API.CONSUMER.DURABLE.CREATE." <> rest, _body, state) do
      {name, _durable} = split_consumer(rest)
      streams = Map.update!(state.streams, name, &%{&1 | consumer_exists: true})

      {%{"type" => "io.nats.jetstream.api.v1.consumer_create_response"},
       %{state | streams: streams}}
    end

    defp respond("$JS.API.CONSUMER.INFO." <> rest, _body, state) do
      {name, _durable} = split_consumer(rest)

      case Map.fetch!(state.streams, name) do
        %{deleted: true} ->
          {%{"error" => %{"code" => 404, "description" => "consumer not found"}}, state}

        %{consumer_exists: false} ->
          {%{"error" => %{"code" => 404, "description" => "consumer not found"}}, state}

        stream ->
          {%{"num_pending" => stream.pending, "num_ack_pending" => 0}, state}
      end
    end

    defp respond(topic, _body, _state) do
      raise "unexpected JetStream request: #{topic}"
    end

    defp split_consumer(rest) do
      [stream_name, durable] = String.split(rest, ".", parts: 2)
      {stream_name, durable}
    end
  end
end
