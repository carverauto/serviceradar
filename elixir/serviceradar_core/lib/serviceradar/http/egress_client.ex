defmodule ServiceRadar.HTTP.EgressClient do
  @moduledoc """
  HTTPS GET and HEAD for hosts outside the deployment, over `SERVICERADAR_EGRESS_PROXY`.

  Every fetch of an external host belongs here -- `download_to_file/3` for
  artifacts and databases, `fetch_body/2` for raw datasets, `fetch_json/2`
  for JSON APIs, `head/2` for revalidating an artifact's validators, and
  `fetch_range/3` for one authorized byte interval of an immutable object.
  `fetch_body/2` always returns bytes; unlike `Req`, it never infers a decoder
  from Content-Type. The shared `ServiceRadar.Finch` pool connects directly
  and never uses the proxy, so a request on it to an external host bypasses
  the egress allowlist and is refused wherever a default-deny NetworkPolicy
  admits only the proxy. `ServiceRadar.HTTP.EgressProxy` owns that split.

  Full downloads use OTP's `:httpc`, preserving their streaming and redirect
  contracts. `fetch_range/3` uses a dedicated passive Mint connection because
  `:httpc` streaming omits the status, making 200 and 206 indistinguishable.
  Both paths explicitly use the configured proxy and the same TLS trust anchors;
  neither uses the direct-only shared Finch pool.

  Smokescreen embeds `elazarl/goproxy`, which answers `CONNECT` with the 19
  bytes `HTTP/1.0 200 OK\\r\\n\\r\\n` and no headers at all. Mint 1.10.0 framed
  that response and then applied the generic rule in `Mint.HTTP1.request_done/1`:
  an HTTP/1.0 response carrying no `connection: keep-alive` closed the
  connection. It therefore closed the tunnel socket before
  `Mint.TunnelProxy.upgrade_connection/3` could upgrade it.

  Operators saw that failure as `{:dtls_upgrade, :notsup}`. `ssl:connect/3` --
  the socket-upgrade arity -- wraps its body in `try ... catch error:{badmatch, _}
  -> {error, {dtls_upgrade, notsup}}`, and `tls_socket:upgrade/4` opens with
  `ok = setopts(...)`. On a closed socket `setopts` returns `{error, einval}`,
  the match fails, and OTP reports `{:dtls_upgrade, :notsup}` -- which mentions
  neither the proxy nor the closed socket, and is not about DTLS.

  RFC 9110 section 9.3.6 is explicit that a 2xx response to `CONNECT` establishes
  a tunnel, so HTTP/1.0 connection-close semantics must not be applied to it.
  Mint 1.9.3 left the socket open. Mint 1.10.0 closed it, and pinning back was
  unavailable: 1.10.0 carries the fixes for CVE-2026-82728 and CVE-2026-82729.
  See `third_party/hex/BUILD.bazel` for the workspace dependency resolution
  policy.

  `:httpc` performs its own CONNECT and accepts the HTTP/1.0 reply. Mint 1.11.0,
  pinned in the workspace, preserves successful CONNECT tunnels regardless of
  that response's HTTP version. Full downloads stay on `:httpc`. The range API
  uses Mint; its socket tests exercise this reply, actual response status, TLS
  trust, and bounded response delivery.
  """

  alias ServiceRadar.Edge.ReleaseFetchPolicy
  alias ServiceRadar.HTTP.EgressProxy

  @default_profile :serviceradar_egress
  @default_timeout 30_000
  @default_max_json_bytes 10 * 1024 * 1024
  @tls_versions [:"tlsv1.3", :"tlsv1.2"]
  @depth 4
  @default_max_redirects 5
  @redirect_statuses [301, 302, 303, 307, 308]
  @json_methods [:get, :post, :put, :patch, :delete]
  @cross_origin_headers ~w(accept accept-encoding user-agent)
  @stale_temp_seconds 86_400

  @type option ::
          {:headers, [{binary(), binary()}]}
          | {:receive_timeout, pos_integer()}
          | {:connect_timeout, pos_integer()}
          | {:into, (term(), term() -> {:cont, term()} | {:halt, term()})}
          | {:max_bytes, pos_integer()}
          | {:proxy, EgressProxy.t() | nil}
          | {:profile, atom()}
          | {:cacerts, [binary()]}
          | {:cacertfile, String.t()}
          | {:max_redirects, non_neg_integer()}
          | {:redirect, boolean()}
          | {:validate_redirect, (String.t() -> :ok | {:error, term()})}

  @type range_option ::
          option()
          | {:expected_size, pos_integer()}
          | {:expected_etag, String.t()}
          | {:expected_version, String.t()}

  @doc """
  Fetches one inclusive byte interval from an immutable HTTPS object.

  Requires `:expected_size`, a positive `:max_bytes` ceiling, and at least one
  identity validator: a strong quoted `:expected_etag` or `:expected_version`
  (a non-null S3 `x-amz-version-id`). When both are supplied, both must match. The
  caller selects the object/version in `url` and authorizes the requested
  interval before calling. An ETag is also sent as `If-Match`.

  Only a 206 with the exact interval, total size and identity is accepted.
  The body is returned only after its complete length is verified, never
  partially delivered through `:into`. Multipart ranges, encoded content,
  duplicate framing/identity headers, and whole-object 200 fallbacks fail.
  The interval must fit within `:max_bytes`; buffering is bounded by its length.

  Redirects are never followed, so authentication headers cannot escape to a
  new origin. This function owns Range, If-Match, If-Range and Accept-Encoding;
  supplying those headers is an error. Other headers, including signatures,
  are passed through. It sends `Accept-Encoding: identity`.

  Uses the same `:proxy`, `:cacerts` and `:cacertfile` options as `get/2`.
  `:connect_timeout` bounds connection establishment. `:receive_timeout`
  bounds the complete response after connection, including progressing reads;
  both default to #{@default_timeout} milliseconds. No retries are performed.
  """
  @spec fetch_range(String.t(), {non_neg_integer(), non_neg_integer()}, [range_option()]) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def fetch_range(url, interval, opts \\ []) do
    with {:ok, range} <- range_request(url, interval, opts),
         {:ok, conn} <-
           Mint.HTTP.connect(:https, range.uri.host, range.uri.port, range_connect_opts(opts)) do
      try do
        case Mint.HTTP.request(conn, "GET", range.path, range.headers, nil) do
          {:ok, conn, ref} ->
            deadline =
              System.monotonic_time(:millisecond) +
                Keyword.get(opts, :receive_timeout, @default_timeout)

            range_receive(conn, ref, range, deadline, %{headers: nil, chunks: [], size: 0})

          {:error, _conn, reason} ->
            {:error, reason}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  @doc """
  Fetches `url` with GET.

  Redirects are never followed: the caller decides, the same way
  `Req.get(redirect: false)` behaves. The required `:into` option takes a
  streaming function called as `fun.({:data, chunk}, acc)` that returns
  `{:cont, acc}`, `{:halt, acc}`, or `{:error, reason}`. Its initial accumulator is
  `{nil, Req.Response.new(status: 200)}`. Each next chunk is requested only after
  the callback consumes the previous one. Streamed responses return an empty
  body; the callback owns the downloaded bytes, and its accumulator is not
  returned. Halting cancels the request and returns an empty successful response.
  A callback error cancels the request and returns `{:error, reason}` to the caller.

  `:receive_timeout` bounds each wait for headers or the next chunk, not the
  total transfer or callback execution time. It defaults to 30,000 milliseconds;
  `:connect_timeout` defaults to the configured `:receive_timeout`. `:max_bytes`, when supplied,
  rejects a streamed chunk that would exceed the limit before calling `:into`.
  OTP streams only 200/206 bodies; other statuses arrive buffered and their size
  is checked afterward. Partial responses carrying Content-Range are rejected
  before their bytes reach the consumer. This interface is for full downloads.

  Options that exist only for `Req` call-site parity (`:decode_body`,
  `:redirect`, `:max_redirects`, `:finch`, `:retry`) are accepted and ignored
  here. `download_to_file/3` and `fetch_body/2` follow redirects and honor
  `:max_redirects` and `:redirect`. Redirect targets must pass the public HTTPS
  release fetch policy (or the supplied `:validate_redirect` policy) on every
  hop. Across origins, only Accept, Accept-Encoding, and User-Agent are retained;
  credentials and arbitrary custom headers stay on their original origin.
  """
  @spec get(String.t(), [option()]) :: {:ok, Req.Response.t()} | {:error, term()}
  def get(url, opts \\ []) when is_binary(url) do
    into = Keyword.fetch!(opts, :into)
    true = is_function(into, 2)
    profile = Keyword.get(opts, :profile, @default_profile)

    with {:ok, profile} <- ensure_profile(profile),
         :ok <- configure_proxy(profile, opts) do
      request(url, opts, profile)
    end
  end

  @doc """
  Sends a HEAD for `url` and returns its status and headers.

  For revalidating an artifact's validators (`ETag`, `Last-Modified`) after a
  download, over the same proxy and TLS settings as `get/2`. Redirects are not
  followed. `:receive_timeout` bounds the whole request and `:connect_timeout`
  defaults to it. The response body is always empty.
  """
  @spec head(String.t(), [option()]) :: {:ok, Req.Response.t()} | {:error, term()}
  def head(url, opts \\ []) when is_binary(url) do
    profile = Keyword.get(opts, :profile, @default_profile)

    with {:ok, profile} <- ensure_profile(profile),
         :ok <- configure_proxy(profile, opts) do
      timeout = Keyword.get(opts, :receive_timeout, @default_timeout)

      http_options = [
        ssl: tls_options(opts),
        timeout: timeout,
        connect_timeout: Keyword.get(opts, :connect_timeout, timeout),
        autoredirect: false
      ]

      case :httpc.request(
             :head,
             {String.to_charlist(url), request_headers(opts)},
             http_options,
             [body_format: :binary],
             profile
           ) do
        {:ok, {{_version, status, _reason}, headers, _body}} ->
          {:ok, response(status, headers, "")}

        {:error, reason} ->
          {:error, transport_error(reason)}
      end
    end
  end

  @doc """
  Streams `url` into `dest_path`, following redirects.

  The body lands in a temporary next to `dest_path` that belongs to this call
  alone, and is renamed into place only after a complete 200, so a failed or
  partial transfer never replaces a good file. A temporary orphaned by a killed
  transfer is removed by a later download of the same `dest_path` once it has
  been idle for a day. Concurrent downloads of the same `dest_path` each promote
  a complete file. A final status other than 200 is
  `{:error, {:http_status, status}}`.

  Takes the options of `get/2` except `:into`, plus `:max_redirects` (default
  #{@default_max_redirects}). Set `redirect: false` to inspect redirects manually.
  """
  @spec download_to_file(String.t(), Path.t(), [option()]) :: {:ok, Path.t()} | {:error, term()}
  def download_to_file(url, dest_path, opts \\ []) when is_binary(url) and is_binary(dest_path) do
    # A per-call temporary: callers fetching the same file at once (replicas on
    # one volume, or two startup tasks in one VM) shared a fixed name, so each
    # unlinked the other's in-flight file. One call failed its rename with
    # :enoent, and the other promoted a file that was still being written.
    tmp = "#{dest_path}.#{Base.url_encode64(:crypto.strong_rand_bytes(6), padding: false)}.tmp"
    remove_stale_temps(dest_path)

    result =
      case File.open(tmp, [:write, :binary], fn file ->
             get_following(url, Keyword.put(opts, :into, write_into(file)))
           end) do
        {:ok, result} -> result
        {:error, _} = error -> error
      end

    case result do
      {:ok, %Req.Response{status: 200}} ->
        promote(tmp, dest_path)

      {:ok, %Req.Response{status: status}} ->
        _ = File.rm(tmp)
        {:error, {:http_status, status}}

      {:error, _} = error ->
        _ = File.rm(tmp)
        error
    end
  end

  @doc """
  GETs `url` and returns the whole body in the response, following redirects.

  For raw datasets and other responses small enough to hold in memory; pass
  `:max_bytes` to bound them. JSON APIs use `fetch_json/2`. The response comes
  back whatever its status, as with `Req.get/2`: judging a non-2xx is the
  caller's business. The body is the raw binary; nothing is decoded.

  Takes the options of `get/2` except `:into`, plus `:max_redirects` (default
  #{@default_max_redirects}). Set `redirect: false` to inspect redirects manually.
  """
  @spec fetch_body(String.t(), [option()]) :: {:ok, Req.Response.t()} | {:error, term()}
  def fetch_body(url, opts \\ []) when is_binary(url) do
    ref = make_ref()
    parent = self()

    into = fn {:data, chunk}, acc ->
      send(parent, {ref, chunk})
      {:cont, acc}
    end

    result = get_following(url, Keyword.put(opts, :into, into))
    streamed = drain_chunks(ref, [])

    case result do
      # Only 200/206 bodies stream; any other status arrives with its body.
      {:ok, %Req.Response{body: ""} = response} -> {:ok, %{response | body: streamed}}
      other -> other
    end
  end

  @doc """
  Fetches a JSON API response through the same transport as `fetch_body/2`.

  Decodes successful JSON responses; HTTP error responses and 204
  responses are returned unchanged so status handling stays with the caller.
  Invalid JSON returns `{:error, %Jason.DecodeError{}}`. Callers still validate
  their endpoint's object/list schema. Raw downloads must use `fetch_body/2`.

  `:http_client` may supply a module implementing `fetch_body/2` or a two-argument
  function, for callers with an existing transport adapter. Already-decoded
  maps/lists from those adapters remain supported. The default is this module.
  """
  @spec fetch_json(String.t(), keyword()) :: {:ok, Req.Response.t()} | {:error, term()}
  def fetch_json(url, opts \\ []) do
    {client, opts} = Keyword.pop(opts, :http_client, __MODULE__)
    fetch = if is_function(client, 2), do: client, else: &client.fetch_body/2

    case fetch.(url, opts) do
      {:ok, %{status: status, body: body} = response}
      when status in 200..299 and status != 204 and is_binary(body) ->
        with {:ok, decoded} <- Jason.decode(body), do: {:ok, %{response | body: decoded}}

      other ->
        other
    end
  end

  @doc """
  Sends a bounded, non-redirecting HTTPS JSON request (`:get | :post | :put | :patch | :delete`)
  over `SERVICERADAR_EGRESS_PROXY` and workspace TLS trust anchors (`3.1`).

  ## Security & Framing Invariants
  - Strictly enforces `redirect: false`: passing `redirect: true` returns
    `{:error, :redirects_not_supported}`, and any `3xx` response fails closed with
    `{:error, {:redirect_refused, status}}` so bearer tokens and JSON payloads
    never cross origin boundaries.
  - Enforces `:max_request_bytes` (default #{@default_max_json_bytes} bytes) on
    encoded request JSON and `:max_bytes` (default #{@default_max_json_bytes} bytes)
    on streamed response bytes.
  - Uses passive `Mint.HTTP` with `range_connect_opts/1` so Smokescreen / `goproxy`
    `HTTP/1.0 200 OK` CONNECT replies and `CAStore` trust anchors work identically
    to `fetch_range/3`.
  - `compress: true` sends the request body with gzip and accepts a gzip response.
    Both limits apply to the unpacked JSON, so a small compressed response cannot
    expand past `:max_bytes`.
  """
  @spec request_json(atom(), String.t(), term(), keyword()) ::
          {:ok, Req.Response.t()} | {:error, term()}
  def request_json(method, url, body, opts \\ [])

  def request_json(method, url, body, opts)
      when method in @json_methods and is_binary(url) and is_list(opts) do
    case Keyword.pop(opts, :http_json_client) do
      {fun, rest_opts} when is_function(fun, 4) ->
        fun.(method, url, body, rest_opts)

      {nil, rest_opts} ->
        execute_mint_json_request(method, url, body, rest_opts)
    end
  end

  def request_json(_method, _url, _body, _opts), do: {:error, :invalid_json_request}

  defp execute_mint_json_request(method, url, body, opts) do
    with {:ok, req} <- build_json_request(method, url, body, opts),
         {:ok, conn} <-
           Mint.HTTP.connect(:https, req.uri.host, req.uri.port, range_connect_opts(opts)) do
      try do
        case Mint.HTTP.request(conn, req.method_str, req.path, req.headers, req.body) do
          {:ok, conn, ref} ->
            deadline =
              System.monotonic_time(:millisecond) +
                Keyword.get(opts, :receive_timeout, @default_timeout)

            json_receive(
              conn,
              ref,
              req.max_response_bytes,
              deadline,
              %{status: nil, headers: [], chunks: [], size: 0}
            )

          {:error, _conn, reason} ->
            {:error, reason}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  defp build_json_request(method, url, body, opts) do
    uri = URI.parse(url)
    max_req = Keyword.get(opts, :max_request_bytes, @default_max_json_bytes)
    max_resp = Keyword.get(opts, :max_bytes, @default_max_json_bytes)
    redirect_opt = Keyword.get(opts, :redirect, false)
    validate_origin = Keyword.get(opts, :validate_origin)

    cond do
      redirect_opt != false ->
        {:error, :redirects_not_supported}

      not valid_range_uri?(uri) ->
        {:error, :invalid_json_request}

      not (is_integer(max_req) and max_req > 0 and is_integer(max_resp) and max_resp > 0) ->
        {:error, :invalid_json_request}

      true ->
        with :ok <- maybe_validate_origin(validate_origin, url),
             {:ok, encoded_body} <- encode_json_request_body(method, body, max_req) do
          compress? = Keyword.get(opts, :compress, false)

          encoded_body =
            if compress? and encoded_body, do: :zlib.gzip(encoded_body), else: encoded_body

          caller_headers = normalize_headers(Keyword.get(opts, :headers, []))
          headers = finalize_json_headers(caller_headers, encoded_body, compress?)
          path = if uri.path in [nil, ""], do: "/", else: uri.path
          path = if uri.query, do: path <> "?" <> uri.query, else: path

          {:ok,
           %{
             method_str: method |> Atom.to_string() |> String.upcase(),
             uri: uri,
             path: path,
             headers: headers,
             body: encoded_body,
             max_response_bytes: max_resp
           }}
        end
    end
  end

  defp maybe_validate_origin(nil, _url), do: :ok
  defp maybe_validate_origin(fun, url) when is_function(fun, 1), do: fun.(url)

  defp encode_json_request_body(method, nil, _max_req) when method in [:get, :delete],
    do: {:ok, nil}

  defp encode_json_request_body(_method, raw_json, max_req) when is_binary(raw_json) do
    if byte_size(raw_json) > max_req do
      {:error, :request_too_large}
    else
      {:ok, raw_json}
    end
  end

  defp encode_json_request_body(_method, payload, max_req) do
    case Jason.encode(payload) do
      {:ok, encoded} ->
        if byte_size(encoded) > max_req do
          {:error, :request_too_large}
        else
          {:ok, encoded}
        end

      {:error, _} = err ->
        err
    end
  end

  defp finalize_json_headers(caller_headers, encoded_body, compress?) do
    filtered =
      Enum.reject(caller_headers, fn {name, _} ->
        name in ["accept-encoding", "content-encoding", "content-length", "transfer-encoding"]
      end)

    has_accept? = List.keymember?(filtered, "accept", 0)
    has_ct? = List.keymember?(filtered, "content-type", 0)

    accepted = if compress?, do: "gzip", else: "identity"
    headers = [{"accept-encoding", accepted} | filtered]
    headers = if has_accept?, do: headers, else: [{"accept", "application/json"} | headers]

    if is_binary(encoded_body) do
      headers =
        if has_ct?,
          do: headers,
          else: [{"content-type", "application/json"} | headers]

      headers = if compress?, do: [{"content-encoding", "gzip"} | headers], else: headers

      [{"content-length", Integer.to_string(byte_size(encoded_body))} | headers]
    else
      headers
    end
  end

  defp json_receive(conn, ref, max_bytes, deadline, state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, events} ->
          case json_events(events, ref, max_bytes, state) do
            {:cont, next_state} -> json_receive(conn, ref, max_bytes, deadline, next_state)
            result -> result
          end

        {:error, _conn, %Mint.TransportError{reason: :closed}, _events} ->
          {:error, :truncated_response}

        {:error, _conn, %Mint.TransportError{reason: :timeout}, _events} ->
          {:error, :timeout}

        {:error, _conn, reason, _events} ->
          {:error, reason}
      end
    end
  end

  defp json_events([], _ref, _max_bytes, state), do: {:cont, state}

  defp json_events([{:status, ref, status} | _events], ref, _max_bytes, _state)
       when status in 300..399 do
    {:error, {:redirect_refused, status}}
  end

  defp json_events([{:status, ref, status} | events], ref, max_bytes, state) do
    json_events(events, ref, max_bytes, %{state | status: status})
  end

  defp json_events([{:headers, ref, headers} | events], ref, max_bytes, state) do
    merged = state.headers ++ headers

    if declared_content_length_exceeded?(merged, max_bytes) do
      {:error, :response_too_large}
    else
      json_events(events, ref, max_bytes, %{state | headers: merged})
    end
  end

  defp json_events([{:data, ref, chunk} | events], ref, max_bytes, state) do
    next_size = state.size + byte_size(chunk)

    if next_size > max_bytes do
      {:error, :response_too_large}
    else
      json_events(events, ref, max_bytes, %{
        state
        | size: next_size,
          chunks: [chunk | state.chunks]
      })
    end
  end

  defp json_events([{:done, ref} | _events], ref, max_bytes, state) do
    raw_body = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()

    if content_length_mismatch?(state.headers, state.size) do
      {:error, :truncated_response}
    else
      with {:ok, body} <- unpack_json_body(state.headers, raw_body, max_bytes) do
        decode_json_response(state.status || 200, state.headers, body)
      end
    end
  end

  defp json_events([{:error, ref, reason} | _events], ref, _max_bytes, _state),
    do: {:error, reason}

  defp unpack_json_body(headers, raw_body, max_bytes) do
    encoding =
      Enum.find_value(headers, fn {name, value} ->
        if String.downcase(name) == "content-encoding",
          do: value |> String.trim() |> String.downcase()
      end)

    if encoding == "gzip" and raw_body != "",
      do: gunzip(raw_body, max_bytes),
      else: {:ok, raw_body}
  end

  defp gunzip(packed, max_bytes) do
    stream = :zlib.open()

    try do
      # 16 + 15: a gzip header with the largest window.
      :ok = :zlib.inflateInit(stream, 31)
      inflate(stream, :zlib.safeInflate(stream, packed), [], 0, max_bytes)
    rescue
      ErlangError -> {:error, :invalid_compressed_response}
    after
      :zlib.close(stream)
    end
  end

  defp inflate(stream, {state, output}, chunks, size, max_bytes) do
    size = size + IO.iodata_length(output)

    cond do
      size > max_bytes -> {:error, :response_too_large}
      state == :finished -> finish_inflate(stream, [output | chunks])
      true -> inflate(stream, :zlib.safeInflate(stream, []), [output | chunks], size, max_bytes)
    end
  end

  # Raises when the compressed data ended early.
  defp finish_inflate(stream, chunks) do
    :ok = :zlib.inflateEnd(stream)
    {:ok, chunks |> Enum.reverse() |> IO.iodata_to_binary()}
  end

  defp declared_content_length_exceeded?(headers, max_bytes) do
    Enum.any?(headers, fn {name, val} ->
      if String.downcase(name) == "content-length" do
        case Integer.parse(String.trim(val)) do
          {len, ""} -> len > max_bytes
          _ -> false
        end
      else
        false
      end
    end)
  end

  defp content_length_mismatch?(headers, actual_size) do
    case Enum.find(headers, fn {name, _} -> String.downcase(name) == "content-length" end) do
      {_, val} ->
        case Integer.parse(String.trim(val)) do
          {expected, ""} -> expected != actual_size
          _ -> true
        end

      nil ->
        false
    end
  end

  defp decode_json_response(status, headers, raw_body)
       when status in 200..299 and (status == 204 or raw_body == "") do
    {:ok, response(status, headers, raw_body)}
  end

  defp decode_json_response(status, headers, raw_body) when status in 200..299 do
    case Jason.decode(raw_body) do
      {:ok, decoded} -> {:ok, response(status, headers, decoded)}
      {:error, _} = err -> err
    end
  end

  defp decode_json_response(status, headers, raw_body) do
    body =
      case Jason.decode(raw_body) do
        {:ok, decoded} -> decoded
        {:error, _} -> raw_body
      end

    {:ok, response(status, headers, body)}
  end

  defp write_into(file) do
    fn {:data, chunk}, acc ->
      case :file.write(file, chunk) do
        :ok -> {:cont, acc}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  # A killed transfer cannot clean up after itself, and its uniquely named
  # temporary is never reused. A live transfer rewrites its temporary on every
  # chunk and a stalled one times out, so only a temporary idle for a day is
  # removed: deleting a younger one could unlink another caller's download.
  defp remove_stale_temps(dest_path) do
    dir = Path.dirname(dest_path)
    prefix = Path.basename(dest_path) <> "."
    cutoff = System.os_time(:second) - @stale_temp_seconds

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            String.starts_with?(name, prefix),
            String.ends_with?(name, ".tmp"),
            path = Path.join(dir, name),
            match?(
              {:ok, %File.Stat{mtime: mtime}} when mtime < cutoff,
              File.stat(path, time: :posix)
            ) do
          _ = File.rm(path)
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  defp promote(tmp, dest_path) do
    case File.rename(tmp, dest_path) do
      :ok ->
        {:ok, dest_path}

      {:error, _} = error ->
        _ = File.rm(tmp)
        error
    end
  end

  defp drain_chunks(ref, acc) do
    receive do
      {^ref, chunk} -> drain_chunks(ref, [acc | chunk])
    after
      0 -> IO.iodata_to_binary(acc)
    end
  end

  defp get_following(url, opts) do
    get_following(url, opts, Keyword.get(opts, :max_redirects, @default_max_redirects))
  end

  defp get_following(url, opts, redirects_left) do
    case get(url, opts) do
      {:ok, %Req.Response{status: status} = response}
      when status in @redirect_statuses ->
        follow_redirect(url, response, opts, redirects_left)

      other ->
        other
    end
  end

  defp follow_redirect(url, response, opts, redirects_left) do
    if Keyword.get(opts, :redirect, true) do
      with :ok <- ensure_redirects_left(redirects_left),
           {:ok, next_url} <- redirect_target(url, response),
           :ok <- Keyword.get(opts, :validate_redirect, &ReleaseFetchPolicy.validate/1).(next_url) do
        get_following(next_url, redirect_opts(url, next_url, opts), redirects_left - 1)
      end
    else
      {:ok, response}
    end
  end

  defp redirect_opts(url, next_url, opts) do
    current = URI.parse(url)
    next = URI.parse(next_url)

    if {current.scheme, String.downcase(current.host), current.port} ==
         {next.scheme, String.downcase(next.host), next.port} do
      opts
    else
      Keyword.update(opts, :headers, [], fn headers ->
        Enum.filter(headers, fn {name, _} ->
          String.downcase(to_string(name)) in @cross_origin_headers
        end)
      end)
    end
  end

  defp ensure_redirects_left(left) when left > 0, do: :ok
  defp ensure_redirects_left(_left), do: {:error, :too_many_redirects}

  defp redirect_target(current_url, response) do
    case Req.Response.get_header(response, "location") do
      [location | _] ->
        case URI.merge(current_url, location) do
          %URI{scheme: "https"} = uri -> {:ok, URI.to_string(uri)}
          uri -> {:error, {:insecure_redirect, URI.to_string(uri)}}
        end

      [] ->
        {:error, :redirect_without_location}
    end
  end

  defp ensure_profile(profile) do
    _ = Application.ensure_all_started(:inets)

    case :inets.start(:httpc, profile: profile) do
      {:ok, _pid} -> {:ok, profile}
      {:error, {:already_started, _pid}} -> {:ok, profile}
      {:error, reason} -> {:error, {:httpc_profile_unavailable, reason}}
    end
  end

  # Set per call rather than once at boot: the proxy is read from application
  # config, and a test that points a profile at its own fake proxy has to be
  # able to change it without restarting anything.
  #
  # With no proxy configured the options are left alone rather than cleared.
  # `:httpc` has no value meaning "no proxy": its own default is
  # `{undefined, []}`, but `httpc:validate_proxy/1` requires `{{Host, Port},
  # NoProxy}` and rejects anything else, so setting the default back is an
  # error. A fresh profile already has it.
  defp configure_proxy(profile, opts) do
    case Keyword.get_lazy(opts, :proxy, &configured_proxy/0) do
      %{host: host, port: port} -> set_proxy(profile, {{String.to_charlist(host), port}, []})
      _ -> :ok
    end
  end

  defp set_proxy(profile, setting) do
    case :httpc.set_options([{:proxy, setting}, {:https_proxy, setting}], profile) do
      :ok -> :ok
      {:error, reason} -> {:error, {:httpc_options_rejected, reason}}
    end
  end

  defp configured_proxy do
    Application.get_env(:serviceradar_core, :egress_proxy)
  end

  defp range_request(url, {first, last}, opts)
       when is_binary(url) and is_integer(first) and is_integer(last) and first >= 0 and
              last >= first do
    uri = URI.parse(url)
    total = Keyword.get(opts, :expected_size)
    max_bytes = Keyword.get(opts, :max_bytes)
    etag = Keyword.get(opts, :expected_etag)
    version = Keyword.get(opts, :expected_version)
    headers = normalize_headers(Keyword.get(opts, :headers, []))

    if valid_range_uri?(uri) and valid_range_bounds?(first, last, total, max_bytes) and
         valid_range_identity?(etag, version) and
         valid_range_options?(headers, opts) do
      headers = [{"range", "bytes=#{first}-#{last}"}, {"accept-encoding", "identity"} | headers]
      headers = if etag, do: [{"if-match", etag} | headers], else: headers
      path = if uri.path in [nil, ""], do: "/", else: uri.path
      path = if uri.query, do: path <> "?" <> uri.query, else: path

      {:ok,
       %{
         uri: uri,
         path: path,
         headers: headers,
         content_range: "bytes #{first}-#{last}/#{total}",
         size: last - first + 1,
         etag: etag,
         version: version
       }}
    else
      {:error, :invalid_range_request}
    end
  end

  defp range_request(_url, _interval, _opts), do: {:error, :invalid_range_request}

  defp valid_range_uri?(%URI{
         scheme: "https",
         host: host,
         port: port,
         userinfo: nil,
         fragment: nil
       })
       when is_binary(host) and host != "" and port in 1..65_535, do: true

  defp valid_range_uri?(_uri), do: false

  defp valid_range_bounds?(first, last, total, max_bytes)
       when is_integer(total) and is_integer(max_bytes),
       do: last < total and last - first + 1 <= max_bytes

  defp valid_range_bounds?(_first, _last, _total, _max_bytes), do: false

  defp valid_range_identity?(etag, version) do
    (etag != nil or version != nil) and
      (etag == nil or (is_binary(etag) and Regex.match?(~r/^"[\x21\x23-\x7e\x80-\xff]*"$/, etag))) and
      (version == nil or (is_binary(version) and version not in ["", "null"]))
  end

  defp valid_range_options?(headers, opts) do
    Enum.all?([:receive_timeout, :connect_timeout], fn name ->
      value = Keyword.get(opts, name, @default_timeout)
      is_integer(value) and value > 0
    end) and
      not Enum.any?(headers, fn {name, _value} ->
        name in ["range", "if-match", "if-range", "accept-encoding"]
      end)
  end

  defp range_connect_opts(opts) do
    timeout = Keyword.get(opts, :connect_timeout, @default_timeout)

    connect_opts = [
      mode: :passive,
      protocols: [:http1],
      max_header_list_size: 16_384,
      transport_opts: Keyword.put(tls_options(opts), :timeout, timeout)
    ]

    case Keyword.get_lazy(opts, :proxy, &configured_proxy/0) do
      nil ->
        connect_opts

      %{scheme: :http, host: host, port: port} ->
        Keyword.put(
          connect_opts,
          :proxy,
          {:http, host, port,
           [
             transport_opts: [timeout: timeout],
             tunnel_timeout: timeout,
             max_header_list_size: 16_384
           ]}
        )
    end
  end

  defp range_receive(conn, ref, range, deadline, state) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, events} ->
          case range_events(events, ref, range, state) do
            {:cont, state} -> range_receive(conn, ref, range, deadline, state)
            result -> result
          end

        {:error, _conn, %Mint.TransportError{reason: :closed}, _events} ->
          {:error, :truncated_response}

        {:error, _conn, %Mint.TransportError{reason: :timeout}, _events} ->
          {:error, :timeout}

        {:error, _conn, reason, _events} ->
          {:error, reason}
      end
    end
  end

  defp range_events([], _ref, _range, state), do: {:cont, state}

  defp range_events([{:status, ref, 206} | events], ref, range, state),
    do: range_events(events, ref, range, state)

  defp range_events([{:status, ref, status} | _events], ref, _range, _state),
    do: {:error, {:http_status, status}}

  defp range_events([{:headers, ref, headers} | events], ref, range, state) do
    headers = (state.headers || []) ++ headers

    with :ok <- validate_range_headers(headers, range) do
      range_events(events, ref, range, %{state | headers: headers})
    end
  end

  defp range_events([{:data, ref, chunk} | events], ref, range, state) do
    size = state.size + byte_size(chunk)

    if size > range.size do
      {:error, :response_too_large}
    else
      range_events(events, ref, range, %{state | size: size, chunks: [chunk | state.chunks]})
    end
  end

  defp range_events([{:done, ref} | _events], ref, range, state) do
    if state.size == range.size do
      body = state.chunks |> Enum.reverse() |> IO.iodata_to_binary()
      {:ok, response(206, state.headers, body)}
    else
      {:error, :truncated_response}
    end
  end

  defp range_events([{:error, ref, reason} | _events], ref, _range, _state), do: {:error, reason}

  defp validate_range_headers(headers, range) do
    names = ~w(content-range content-length content-encoding content-type etag x-amz-version-id)
    grouped = Enum.group_by(headers, fn {name, _} -> String.downcase(name) end, &elem(&1, 1))

    cond do
      Enum.any?(names, &(length(Map.get(grouped, &1, [])) > 1)) ->
        {:error, :invalid_range_response}

      grouped["content-range"] != [range.content_range] ->
        {:error, :invalid_range_response}

      Map.get(grouped, "content-length", [Integer.to_string(range.size)]) != [
        Integer.to_string(range.size)
      ] ->
        {:error, :invalid_range_response}

      Map.get(grouped, "content-encoding", ["identity"]) != ["identity"] ->
        {:error, :invalid_range_response}

      Enum.any?(
        Map.get(grouped, "content-type", []),
        &String.starts_with?(String.downcase(&1), "multipart/")
      ) ->
        {:error, :invalid_range_response}

      range.etag != nil and grouped["etag"] != [range.etag] ->
        {:error, :object_changed}

      range.version != nil and grouped["x-amz-version-id"] != [range.version] ->
        {:error, :object_changed}

      true ->
        :ok
    end
  end

  defp request(url, opts, profile) do
    timeout = Keyword.get(opts, :receive_timeout, @default_timeout)
    connect_timeout = Keyword.get(opts, :connect_timeout, timeout)

    headers = request_headers(opts)

    http_options = [
      ssl: tls_options(opts),
      timeout: :infinity,
      connect_timeout: connect_timeout,
      autoredirect: false
    ]

    request_options = [body_format: :binary, sync: false, stream: {:self, :once}]

    case :httpc.request(
           :get,
           {String.to_charlist(url), headers},
           http_options,
           request_options,
           profile
         ) do
      {:ok, request_id} -> await(request_id, profile, opts, timeout)
      {:error, reason} -> {:error, transport_error(reason)}
    end
  end

  defp request_headers(opts) do
    opts
    |> Keyword.get(:headers, [])
    |> Enum.map(fn {name, value} ->
      {String.to_charlist(to_string(name)), String.to_charlist(to_string(value))}
    end)
  end

  # `:httpc` only streams 200/206 bodies; every other status arrives whole, which
  # is what makes a redirect's `location` header readable here without following
  # it. `:stream_start` omits the status; Content-Range identifies partial
  # responses, including a server's unsolicited 206 when no Range was sent.
  defp await(request_id, profile, opts, timeout) do
    receive do
      {:http, {^request_id, :stream_start, headers, handler}} ->
        if Enum.any?(headers, fn {name, _} ->
             String.downcase(to_string(name)) == "content-range"
           end) do
          cancel(request_id, profile)
          {:error, {:http_status, 206}}
        else
          stream({request_id, handler}, profile, opts, timeout, headers, 0, nil)
        end

      {:http, {^request_id, {{_version, status, _reason}, headers, body}}} ->
        # Only 200/206 bodies stream, so a non-2xx body is already buffered by
        # the time it lands here. Check it anyway: the cap is the caller's
        # statement about what it is willing to hold.
        if over_limit?(byte_size(body), opts) do
          {:error, :response_too_large}
        else
          {:ok, response(status, headers, body)}
        end

      {:http, {^request_id, {:error, reason}}} ->
        {:error, transport_error(reason)}
    after
      timeout ->
        cancel(request_id, profile)
        {:error, :timeout}
    end
  end

  defp stream({request_id, handler} = stream_id, profile, opts, timeout, headers, size, acc) do
    :ok = :httpc.stream_next(handler)

    receive do
      {:http, {^request_id, :stream, chunk}} ->
        size = size + byte_size(chunk)

        case consume(chunk, size, opts, acc) do
          {:cont, acc} ->
            stream(stream_id, profile, opts, timeout, headers, size, acc)

          {:halt, _acc} ->
            cancel(request_id, profile)
            {:ok, response(200, headers, "")}

          {:error, reason} ->
            cancel(request_id, profile)
            {:error, reason}
        end

      {:http, {^request_id, :stream_end, trailers}} ->
        {:ok, response(200, headers ++ trailers, "")}

      {:http, {^request_id, {:error, reason}}} ->
        {:error, transport_error(reason)}
    after
      timeout ->
        cancel(request_id, profile)
        {:error, :timeout}
    end
  end

  defp consume(chunk, size, opts, acc) do
    if over_limit?(size, opts) do
      {:error, :response_too_large}
    else
      fun = Keyword.fetch!(opts, :into)
      fun.({:data, chunk}, acc || {nil, Req.Response.new(status: 200)})
    end
  end

  defp over_limit?(size, opts) do
    case Keyword.get(opts, :max_bytes) do
      max when is_integer(max) -> size > max
      _ -> false
    end
  end

  defp response(status, headers, body) do
    Req.Response.new(status: status, headers: normalize_headers(headers), body: body)
  end

  defp normalize_headers(headers) do
    Enum.map(headers, fn {name, value} ->
      {name |> to_string() |> String.downcase(), to_string(value)}
    end)
  end

  # :httpc reports a connection it could not open as
  # {:failed_connect, [{:to_address, _}, {family, _options, reason}]}. Report it
  # as Req would, so a caller that logs or records the reason says
  # "connection refused" rather than an :httpc term.
  defp transport_error({:failed_connect, info} = error) when is_list(info) do
    case List.last(info) do
      {_family, _options, reason} when is_atom(reason) -> %Req.TransportError{reason: reason}
      _ -> error
    end
  end

  defp transport_error(reason), do: reason

  defp cancel(request_id, profile) do
    _ = :httpc.cancel_request(request_id, profile)
    flush(request_id)
  end

  defp flush(request_id) do
    receive do
      {:http, {^request_id, _}} -> flush(request_id)
      {:http, {^request_id, _, _}} -> flush(request_id)
      {:http, {^request_id, _, _, _}} -> flush(request_id)
    after
      0 -> :ok
    end
  end

  @doc false
  @spec tls_options([option()]) :: keyword()
  def tls_options(opts) do
    [
      verify: :verify_peer,
      depth: @depth,
      versions: @tls_versions,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ] ++ trust_anchors(opts)
  end

  # Release images are intentionally minimal and may carry no OS CA bundle, which
  # is the same reason `ServiceRadar.HTTP.EgressProxy` hands Finch a CAStore
  # `cacertfile`. Keep the two agreeing on where trust comes from.
  defp trust_anchors(opts) do
    cond do
      cacerts = Keyword.get(opts, :cacerts) ->
        [cacerts: cacerts]

      path = Keyword.get(opts, :cacertfile) ->
        [cacertfile: String.to_charlist(path)]

      Code.ensure_loaded?(CAStore) and function_exported?(CAStore, :file_path, 0) ->
        [cacertfile: String.to_charlist(CAStore.file_path())]

      true ->
        [cacerts: :public_key.cacerts_get()]
    end
  end
end
