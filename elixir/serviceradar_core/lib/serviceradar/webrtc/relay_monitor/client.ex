defmodule ServiceRadar.WebRTC.RelayMonitor.Client do
  @moduledoc """
  Finds the relays behind the configured name and reads one status document from each.

  Both the time and the size of an answer are bounded: a relay that answers slowly or
  without end counts as one that did not answer. Every request has its own connection,
  because relay addresses change with every rollout.
  """

  alias ServiceRadar.WebRTC.RelayMonitor.Document

  @timeout_ms 5_000
  @max_body_bytes 64 * 1024

  @doc """
  The addresses of `host`. A relay with addresses of both families is reached by its
  IPv4 one, so it is not collected twice.
  """
  @spec resolve(String.t()) :: {:ok, [String.t()]} | {:error, atom()}
  def resolve(host) do
    name = String.to_charlist(host)

    with {:error, _reason} <- :inet.getaddrs(name, :inet),
         {:error, reason} <- :inet.getaddrs(name, :inet6) do
      {:error, reason}
    else
      {:ok, addresses} -> {:ok, addresses |> Enum.map(&to_string(:inet.ntoa(&1))) |> Enum.uniq()}
    end
  end

  @doc """
  Reads the status document of the relay at `address`. The reason of an error is one short
  word for the operator. `:timeout_ms` bounds the whole request.
  """
  @spec fetch(String.t(), :inet.port_number(), keyword()) ::
          {:ok, Document.t()} | {:error, String.t()}
  def fetch(address, port, opts \\ []) do
    timeout = Keyword.get(opts, :timeout_ms, @timeout_ms)
    deadline = System.monotonic_time(:millisecond) + timeout
    {:ok, ip} = address |> String.to_charlist() |> :inet.parse_address()

    with {:ok, conn} <- connect(ip, address, port, timeout),
         {:ok, body} <- request(conn, deadline) do
      Document.parse(body)
    end
  end

  defp connect(ip, address, port, timeout) do
    case Mint.HTTP.connect(:http, ip, port,
           hostname: address,
           mode: :passive,
           protocols: [:http1],
           transport_opts: [timeout: timeout]
         ) do
      {:ok, conn} -> {:ok, conn}
      {:error, error} -> {:error, reason(error)}
    end
  end

  defp request(conn, deadline) do
    case Mint.HTTP.request(conn, "GET", "/status", [{"connection", "close"}], nil) do
      {:ok, conn, ref} ->
        receive_body(conn, ref, [], deadline)

      {:error, conn, error} ->
        finish(conn, {:error, reason(error)})
    end
  end

  defp receive_body(conn, ref, body, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case Mint.HTTP.recv(conn, 0, remaining) do
      {:ok, conn, responses} ->
        case Enum.reduce_while(responses, {:more, body}, &collect(&1, &2, ref)) do
          {:more, body} -> receive_body(conn, ref, body, deadline)
          result -> finish(conn, result)
        end

      {:error, conn, error, _responses} ->
        finish(conn, {:error, reason(error)})
    end
  end

  defp collect({:status, ref, 200}, acc, ref), do: {:cont, acc}

  defp collect({:status, ref, status}, _acc, ref), do: {:halt, {:error, "HTTP status #{status}"}}

  defp collect({:data, ref, data}, {:more, body}, ref) do
    body = [body, data]

    if IO.iodata_length(body) > @max_body_bytes,
      do: {:halt, {:error, "document too large"}},
      else: {:cont, {:more, body}}
  end

  defp collect({:done, ref}, {:more, body}, ref), do: {:halt, {:ok, IO.iodata_to_binary(body)}}

  defp collect(_headers, acc, _ref), do: {:cont, acc}

  defp finish(conn, result) do
    {:ok, _conn} = Mint.HTTP.close(conn)
    result
  end

  defp reason(%Mint.TransportError{reason: :timeout}), do: "timeout"
  defp reason(%Mint.TransportError{}), do: "connection failed"
  defp reason(%Mint.HTTPError{}), do: "invalid HTTP answer"
end
