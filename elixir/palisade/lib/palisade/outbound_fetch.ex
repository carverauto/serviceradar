defmodule Palisade.OutboundFetch do
  @moduledoc """
  HTTP fetch helper that binds requests to the resolved IP that
  `Palisade.OutboundURLPolicy.resolve_https_public_url/1`
  approved. TLS hostname verification + the `Host:` header stay
  tied to the original hostname, so cert validation still works.

  This is the second half of the SSRF defense — the policy
  module validates "is this URL acceptable to fetch?", and
  `OutboundFetch` makes sure the actual HTTP request lands at
  that pre-validated IP (defeats DNS rebinding where a
  public-looking host returns a private IP between validation
  and fetch).

  ## Usage

      Palisade.OutboundFetch.get("https://accounts.example.com/.well-known/openid-configuration")
      # => {:ok, %Req.Response{}} | {:error, _}

  Pass `resolved_address: address` if you've already resolved
  the host once and want to skip a second lookup:

      Palisade.OutboundFetch.get(url, resolved_address: address)
  """

  alias Palisade.NetworkAddressPolicy
  alias Palisade.OutboundURLPolicy
  alias Req.Request
  alias Req.Response

  @default_max_body_bytes 1_048_576

  @type request_target :: %{uri: URI.t(), address: tuple(), host: String.t()}

  @spec get(String.t(), keyword()) :: {:ok, Req.Response.t()} | {:error, Exception.t() | atom()}
  def get(url, opts \\ []) when is_binary(url) do
    request(:get, url, opts)
  end

  @spec post(String.t(), keyword()) :: {:ok, Req.Response.t()} | {:error, Exception.t() | atom()}
  def post(url, opts \\ []) when is_binary(url) do
    request(:post, url, opts)
  end

  @spec request(atom(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t() | atom()}
  def request(method, url, opts \\ []) when is_atom(method) and is_binary(url) do
    with {:ok, request} <- build_request(method, url, opts) do
      run_checked_request(request)
    end
  end

  @doc false
  @spec local_request(atom(), String.t(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, Exception.t() | atom()}
  def local_request(method, url, opts \\ []) when is_atom(method) and is_binary(url) do
    with {:ok, _uri} <- OutboundURLPolicy.validate_loopback_http_url(url),
         {:ok, max_body_bytes} <- validate_max_body_bytes(opts) do
      request_opts =
        opts
        |> Keyword.drop([:max_body_bytes, :allowed_ports, :resolved_address])
        |> then(&Keyword.merge(local_req_opts(), &1))
        |> Keyword.put(:redirect, false)
        |> Keyword.put(:retry, false)
        |> maybe_put_body_cap(max_body_bytes)

      request =
        [method: method, url: url]
        |> Req.new()
        |> Req.merge(request_opts)
        |> maybe_attach_body_cap_step(max_body_bytes, opts)

      run_checked_request(request)
    end
  end

  defp run_checked_request(request) do
    case Request.run_request(request) do
      {_request, %Response{} = response} ->
        if Response.get_private(response, :palisade_body_too_large, false) do
          {:error, :response_too_large}
        else
          {:ok, response}
        end

      {_request, exception} ->
        {:error, exception}
    end
  end

  @doc """
  Conservative defaults for OIDC discovery / JWKS / metadata
  fetches. Short connect + receive timeouts; redirects disabled
  so an attacker can't steer the request away from the validated
  host.

  Retries are limited to a stale pooled connection. Req's default
  policy (`:safe_transient`, up to three retries with backoff) turns
  one 10 s receive timeout into about 47 s of waiting and logs a
  transport error per attempt. A timeout means the upstream is slow,
  so retrying only makes the caller wait longer. A `:closed` socket on
  a GET or HEAD means the pooled connection died before the request
  was written, so one retry on a fresh connection recovers it. POST is
  never retried: a caller that can safely repeat a POST (an OAuth
  token exchange, for example) owns that retry itself.

  Pass `retry:` to `get/2`, `post/2` or `request/3` to use a different
  policy for one call.
  """
  @spec req_opts() :: keyword()
  def req_opts do
    [
      connect_options: [timeout: 5_000],
      receive_timeout: 10_000,
      compressed: false,
      redirect: false,
      retry: &retry_stale_connection?/2,
      retry_log_level: false
    ]
  end

  defp local_req_opts do
    [
      connect_options: [timeout: 5_000],
      receive_timeout: 10_000,
      compressed: false,
      redirect: false,
      retry: false
    ]
  end

  defp retry_stale_connection?(%{method: method}, %Req.TransportError{reason: :closed}),
    do: method in [:get, :head]

  defp retry_stale_connection?(_request, _response_or_exception), do: false

  @doc false
  @spec build_request(atom(), String.t(), keyword()) ::
          {:ok, Request.t()} | {:error, atom()}
  def build_request(method, url, opts \\ []) when is_atom(method) and is_binary(url) do
    with {:ok, max_body_bytes} <- validate_max_body_bytes(opts),
         {:ok, target} <- resolve_target(url, opts) do
      request =
        [method: method, url: request_url(target)]
        |> Req.new()
        |> Req.merge(request_opts(target, opts, max_body_bytes))
        |> Request.put_header("host", host_header(target.uri))
        |> maybe_attach_body_cap_step(max_body_bytes, opts)

      {:ok, request}
    end
  end

  defp resolve_target(url, opts) do
    case Keyword.get(opts, :resolved_address) do
      nil ->
        OutboundURLPolicy.resolve_https_public_url(url, url_policy_opts(opts))

      resolved_address ->
        with {:ok, uri} <- OutboundURLPolicy.validate_https_public_url(url, url_policy_opts(opts)),
             false <- NetworkAddressPolicy.private_or_loopback_ip?(resolved_address) do
          {:ok, %{uri: uri, address: resolved_address, host: uri.host}}
        else
          true -> {:error, :disallowed_host}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp request_url(%{uri: uri, address: address}) do
    %{uri | host: address_to_string(address)}
  end

  defp request_opts(target, opts, max_body_bytes) do
    opts =
      opts
      |> Keyword.delete(:resolved_address)
      |> Keyword.delete(:allowed_ports)
      |> Keyword.delete(:max_body_bytes)
      |> Keyword.update(:connect_options, connect_options(target), fn current ->
        Keyword.merge(current, connect_options(target))
      end)

    opts =
      if tuple_size(target.address) == 8 do
        Keyword.put_new(opts, :inet6, true)
      else
        opts
      end

    req_opts()
    |> Keyword.merge(opts)
    |> Keyword.put(:redirect, false)
    |> maybe_put_body_cap(max_body_bytes)
  end

  defp validate_max_body_bytes(opts) do
    case Keyword.get(opts, :max_body_bytes, @default_max_body_bytes) do
      :infinity -> {:ok, :infinity}
      bytes when is_integer(bytes) and bytes > 0 -> {:ok, bytes}
      _invalid -> {:error, :invalid_max_body_bytes}
    end
  end

  defp maybe_put_body_cap(opts, :infinity), do: opts

  defp maybe_put_body_cap(opts, max_body_bytes) do
    if Keyword.has_key?(opts, :into) do
      opts
    else
      Keyword.put(opts, :into, bounded_body_collector(max_body_bytes))
    end
  end

  defp maybe_attach_body_cap_step(request, :infinity, _opts), do: request

  defp maybe_attach_body_cap_step(request, _max_body_bytes, opts) do
    if Keyword.has_key?(opts, :into) do
      request
    else
      Request.prepend_response_steps(request,
        palisade_finalize_body_cap: &finalize_bounded_body/1
      )
    end
  end

  defp bounded_body_collector(max_body_bytes) do
    fn {:data, chunk}, {req, resp} ->
      size = Response.get_private(resp, :palisade_body_bytes, 0) + byte_size(chunk)

      if size > max_body_bytes do
        halted =
          resp
          |> Response.put_private(:palisade_body_too_large, true)
          |> Response.put_private(:palisade_body_chunks, [])
          |> Map.put(:body, "")

        {:halt, {req, halted}}
      else
        chunks = [chunk | Response.get_private(resp, :palisade_body_chunks, [])]

        updated =
          resp
          |> Response.put_private(:palisade_body_bytes, size)
          |> Response.put_private(:palisade_body_chunks, chunks)

        {:cont, {req, updated}}
      end
    end
  end

  defp finalize_bounded_body({request, %Response{} = response}) do
    if Response.get_private(response, :palisade_body_too_large, false) do
      Request.halt(request, response)
    else
      case Response.get_private(response, :palisade_body_chunks) do
        chunks when is_list(chunks) ->
          body = chunks |> Enum.reverse() |> IO.iodata_to_binary()
          {request, %{response | body: body}}

        nil ->
          {request, response}
      end
    end
  end

  defp url_policy_opts(opts) do
    opts
    |> Keyword.take([:allowed_ports])
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  defp connect_options(%{host: host}) do
    [hostname: host, timeout: 5_000]
  end

  defp host_header(%URI{host: host, port: port, scheme: scheme}) do
    if default_port?(scheme, port), do: host, else: "#{host}:#{port}"
  end

  defp default_port?("https", nil), do: true
  defp default_port?("https", 443), do: true
  defp default_port?("http", nil), do: true
  defp default_port?("http", 80), do: true
  defp default_port?(_, _), do: false

  defp address_to_string(address) do
    address
    |> :inet.ntoa()
    |> to_string()
  end
end
