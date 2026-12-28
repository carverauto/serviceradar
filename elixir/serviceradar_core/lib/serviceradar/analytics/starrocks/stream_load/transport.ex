defmodule ServiceRadar.Analytics.StarRocks.StreamLoad.Transport do
  @moduledoc false

  # Stream Load is a synchronous commit, so the default budget is generous.
  # Callers replaying a backlog pass a shorter `:http_timeout` to bound how
  # long one pass can hold its caller.
  @default_http_timeout_ms 60_000

  # How long a load waits for `100 Continue` (or an early final response)
  # before sending its body anyway, as RFC 9110 15.2.1 allows a client to.
  @continue_wait_ms 3_000
  @connect_timeout_ms 5_000

  # A stopping node surfaces as these reasons. Re-raising them as exits lets
  # LoadAdmission.run/2 map them to :load_admission_unavailable, so the batch
  # counts as not attempted instead of as a failed load.
  def stopping_reason?(reason) when reason in [:terminating, :shutdown, :noproc], do: true
  def stopping_reason?({reason, _}) when reason in [:terminating, :shutdown, :noproc], do: true
  def stopping_reason?(_reason), do: false

  def remaining(deadline), do: deadline - System.monotonic_time(:millisecond)

  # Both Stream Load PUTs and `get_load_state` polls open a fresh one-shot Mint
  # connection and close it after the response:
  #
  # 1. A load body is sent only after the server asks for it (`100 Continue` or
  #    the continue wait). The FE answers with a 307 from the headers alone and
  #    closes the connection, and a coordinator can reject a load from its
  #    headers ("Label already used"). Writing the body regardless races that
  #    close: a large body is still being written when the peer resets the
  #    socket, so the load fails with `:closed` and its real answer is lost.
  # 2. `get_load_state` only runs during reconciliation (often tens of minutes
  #    apart); keeping its HTTP/1 socket in a dynamic Finch pool leaves an idle
  #    passive socket that the FE or service NAT closes between reconciliations,
  #    causing the next state check to fail with `{:connect_failed, :closed}`.
  # 3. Hostnames are resolved before starting the 5s TCP connect timer so a
  #    transient DNS nameserver failover does not consume `:gen_tcp.connect/4`'s
  #    shared timer and starve the TCP handshake into a false `:http_timeout`.
  def default_http(request) do
    timeout = Map.get(request, :timeout) || @default_http_timeout_ms
    uri = URI.parse(request.url)
    scheme = if uri.scheme == "https", do: :https, else: :http
    target = if uri.query, do: "#{uri.path}?#{uri.query}", else: uri.path || "/"
    deadline = System.monotonic_time(:millisecond) + timeout
    body = Map.get(request, :body)
    has_body? = is_binary(body) and body != ""

    headers =
      Enum.map(request.headers ++ request_auth(request), fn {name, value} ->
        {to_string(name), value}
      end) ++
        if(has_body?, do: [{"content-length", Integer.to_string(byte_size(body))}], else: [])

    case connect_mint(scheme, uri, deadline) do
      {:ok, conn} ->
        conn
        |> send_mint_request(request.method, target, headers, body, has_body?, deadline)
        |> close_load_conn(conn)
        |> load_result()

      {:error, reason} ->
        if stopping_reason?(reason) do
          exit(reason)
        else
          {:error, {:connect_failed, reason}}
        end
    end
  end

  defp connect_mint(scheme, %URI{host: host} = uri, deadline) when is_binary(host) do
    port = uri.port || if(scheme == :https, do: 443, else: 80)

    case resolve_host(host) do
      {:ok, ips} ->
        connect_ips(ips, scheme, host, port, deadline, :nxdomain)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp resolve_host(host) do
    char_host = String.to_charlist(host)

    case :inet.parse_address(char_host) do
      {:ok, ip} ->
        {:ok, [ip]}

      {:error, :einval} ->
        case :inet.getaddrs(char_host, :inet) do
          {:ok, [_ | _] = ips} ->
            {:ok, ips}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp connect_ips([ip | rest], scheme, host, port, deadline, _last_error) do
    connect_timeout = min(@connect_timeout_ms, max(remaining(deadline), 1))

    case Mint.HTTP.connect(scheme, ip, port,
           hostname: host,
           mode: :passive,
           protocols: [:http1],
           transport_opts: [timeout: connect_timeout]
         ) do
      {:ok, conn} ->
        {:ok, conn}

      {:error, error} ->
        connect_ips(rest, scheme, host, port, deadline, connect_error_reason(error))
    end
  end

  defp connect_ips([], _scheme, _host, _port, _deadline, last_error), do: {:error, last_error}

  defp connect_error_reason(%Mint.TransportError{reason: reason}), do: reason
  defp connect_error_reason(%Mint.HTTPError{reason: reason}), do: {:http_error, reason}
  defp connect_error_reason(reason), do: reason

  defp send_mint_request(conn, method, target, headers, body, true, deadline) do
    conn
    |> Mint.HTTP.request(method_name(method), target, headers, :stream)
    |> continue_load(body, deadline)
  end

  defp send_mint_request(conn, method, target, headers, _body, false, deadline) do
    case Mint.HTTP.request(conn, method_name(method), target, headers, nil) do
      {:ok, conn, ref} ->
        await_response(conn, ref, %{status: nil, headers: [], body: []}, deadline, :final)

      {:error, _conn, _error} = error ->
        error
    end
  end

  defp continue_load({:error, _conn, _error} = error, _body, _deadline), do: error

  defp continue_load({:ok, conn, ref}, body, deadline) do
    wait_until = min(deadline, System.monotonic_time(:millisecond) + @continue_wait_ms)

    case await_response(conn, ref, %{status: nil, headers: [], body: []}, wait_until, :continue) do
      # The server answered before asking for the body: return that answer
      # without ever writing the body.
      {:ok, conn, %{status: status} = response} when status >= 200 ->
        {:ok, conn, response}

      {:continue, conn} ->
        with {:ok, conn} <- Mint.HTTP.stream_request_body(conn, ref, body),
             {:ok, conn} <- Mint.HTTP.stream_request_body(conn, ref, :eof) do
          await_response(conn, ref, %{status: nil, headers: [], body: []}, deadline, :final)
        end

      other ->
        other
    end
  end

  # `:continue` returns as soon as a 1xx arrives or the wait elapses; `:final`
  # reads through to the end of the final response.
  defp await_response(conn, ref, acc, until, phase) do
    case Mint.HTTP.recv(conn, 0, max(until - System.monotonic_time(:millisecond), 1)) do
      {:ok, conn, responses} ->
        case Enum.reduce(responses, {:more, acc}, &collect_response(&1, &2, ref)) do
          {:continue, _acc} when phase == :continue ->
            {:continue, conn}

          {:continue, _acc} ->
            await_response(conn, ref, %{acc | status: nil, headers: []}, until, phase)

          {:done, acc} ->
            {:ok, conn, acc}

          {:more, acc} ->
            await_response(conn, ref, acc, until, phase)
        end

      {:error, conn, %Mint.TransportError{reason: :timeout}, _responses}
      when phase == :continue ->
        {:continue, conn}

      {:error, conn, error, _responses} ->
        {:error, conn, error}
    end
  end

  defp collect_response({:status, ref, status}, {_state, acc}, ref) when status in 100..199,
    do: {:continue, %{acc | status: status}}

  defp collect_response({:status, ref, status}, {state, acc}, ref),
    do: {state_after(state), %{acc | status: status}}

  defp collect_response({:headers, ref, headers}, {state, %{status: status} = acc}, ref)
       when status >= 200,
       do: {state_after(state), %{acc | headers: acc.headers ++ headers}}

  defp collect_response({:data, ref, data}, {state, acc}, ref),
    do: {state_after(state), %{acc | body: [acc.body, data]}}

  defp collect_response({:done, ref}, {_state, acc}, ref), do: {:done, acc}
  defp collect_response(_other, state, _ref), do: state

  # A final response already in progress stays in progress after a 1xx was
  # seen earlier in the same batch of responses.
  defp state_after(:continue), do: :more
  defp state_after(state), do: state

  defp close_load_conn({:ok, conn, response}, _conn) do
    _ = Mint.HTTP.close(conn)
    {:ok, response}
  end

  defp close_load_conn({:error, conn, error}, _conn) do
    _ = Mint.HTTP.close(conn)
    {:error, error}
  end

  defp close_load_conn({:error, error}, conn) do
    _ = Mint.HTTP.close(conn)
    {:error, error}
  end

  defp load_result({:ok, %{status: status, headers: headers, body: body}}),
    do: {:ok, %{status: status, headers: headers, body: IO.iodata_to_binary(body)}}

  defp load_result({:error, %Mint.TransportError{reason: :timeout}}), do: {:error, :timeout}

  defp load_result({:error, %Mint.TransportError{reason: reason}}),
    do: {:error, {:connect_failed, reason}}

  defp load_result({:error, %Mint.HTTPError{reason: reason}}), do: {:error, {:http_error, reason}}
  defp load_result({:error, reason}), do: {:error, reason}

  defp method_name(method), do: method |> to_string() |> String.upcase()

  defp request_auth(%{config: %{user: user, password: password}}) do
    [{"authorization", "Basic " <> Base.encode64("#{user}:#{password}")}]
  end

  defp request_auth(_request), do: []
end
