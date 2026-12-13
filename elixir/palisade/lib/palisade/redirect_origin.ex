defmodule Palisade.RedirectOrigin do
  @moduledoc """
  Open-redirect, origin-allowlist, and OAuth/OIDC `redirect_uri` validation.
  """

  @control_chars_regex ~r/[\x00-\x1f\x7f]/
  @loopback_hosts MapSet.new(["127.0.0.1", "localhost", "::1", "[::1]"])

  @doc """
  Sanitizes a post-login return path so only same-origin relative paths
  starting with a single `/` are accepted. Rejects scheme-relative (`//`),
  backslash-prefixed (`/\`), external URLs, and control characters, falling back
  to `opts[:default]` (default `"/"`).
  """
  @spec sanitize_relative_path(term(), keyword()) :: String.t()
  def sanitize_relative_path(target, opts \\ []) do
    default = Keyword.get(opts, :default, "/")

    if safe_relative_path?(target) do
      target
    else
      default
    end
  end

  @doc """
  Returns `true` if `origin` is a valid HTTP/HTTPS origin (`scheme://host[:port]`
  with no path, query, fragment, or userinfo) matching an entry in `allowlist`
  after normalizing scheme, host case, and default port.
  """
  @spec allowed_origin?(term(), Enumerable.t()) :: boolean()
  def allowed_origin?(origin, allowlist) when is_binary(origin) do
    with {:ok, normalized_origin} <- parse_origin(origin),
         {:ok, normalized_allowlist} <- normalize_allowlist(allowlist) do
      MapSet.member?(normalized_allowlist, normalized_origin)
    else
      _ -> false
    end
  end

  def allowed_origin?(_origin, _allowlist), do: false

  @doc """
  Validates a candidate OAuth/OIDC `redirect_uri` against `registered_uris`.

  Enforces exact string matching by default and rejects URIs containing
  userinfo, fragments, or control characters. When
  `allow_loopback_ephemeral_port: true` is passed, `http://` loopback redirect
  URIs (`127.0.0.1`, `[::1]`, `localhost`) match a registered loopback URI with
  the same scheme, host, path, and query regardless of port (RFC 8252 §7.3).
  """
  @spec validate_redirect_uri(term(), [String.t()], keyword()) ::
          {:ok, String.t()} | {:error, :invalid_redirect_uri}
  def validate_redirect_uri(uri, registered_uris, opts \\ [])

  def validate_redirect_uri(uri, registered_uris, opts)
      when is_binary(uri) and is_list(registered_uris) and is_list(opts) do
    allow_loopback? = Keyword.get(opts, :allow_loopback_ephemeral_port, false)

    with {:ok, parsed_uri} <- parse_redirect_uri(uri),
         true <- matches_registered?(uri, parsed_uri, registered_uris, allow_loopback?) do
      {:ok, uri}
    else
      _ -> {:error, :invalid_redirect_uri}
    end
  end

  def validate_redirect_uri(_uri, _registered_uris, _opts), do: {:error, :invalid_redirect_uri}

  defp safe_relative_path?(target) when is_binary(target) do
    String.valid?(target) and
      not Regex.match?(@control_chars_regex, target) and
      not String.contains?(target, "\\") and
      String.starts_with?(target, "/") and
      not String.starts_with?(target, "//") and
      valid_relative_uri?(target)
  end

  defp safe_relative_path?(_target), do: false

  defp valid_relative_uri?(target) do
    case URI.parse(target) do
      %URI{scheme: nil, host: nil, userinfo: nil, port: nil, path: path}
      when is_binary(path) ->
        String.starts_with?(path, "/") and not String.starts_with?(path, "//")

      _ ->
        false
    end
  end

  defp parse_origin(origin) when is_binary(origin) do
    with true <- safe_uri_text?(origin),
         %URI{
           scheme: scheme,
           host: host,
           port: port,
           userinfo: nil,
           path: path,
           query: nil,
           fragment: nil
         }
         when is_binary(scheme) and is_binary(host) and host != "" and path in [nil, ""] <-
           URI.parse(origin) do
      normalize_origin(scheme, host, port)
    else
      _ -> :error
    end
  end

  defp safe_uri_text?(value) do
    value != "" and
      String.valid?(value) and
      not Regex.match?(@control_chars_regex, value) and
      not String.contains?(value, "\\") and
      String.trim(value) == value
  end

  defp normalize_origin(scheme, host, port) do
    down_scheme = String.downcase(scheme)

    if down_scheme in ["http", "https"] and valid_port?(port) do
      {:ok, {down_scheme, String.downcase(host), effective_port(down_scheme, port)}}
    else
      :error
    end
  end

  defp normalize_allowlist(allowlist) do
    if Enumerable.impl_for(allowlist) do
      {:ok, Enum.reduce(allowlist, MapSet.new(), &put_normalized_origin/2)}
    else
      :error
    end
  end

  defp put_normalized_origin(str, acc) when is_binary(str) do
    case parse_origin(str) do
      {:ok, norm} -> MapSet.put(acc, norm)
      :error -> acc
    end
  end

  defp put_normalized_origin(_entry, acc), do: acc

  defp parse_redirect_uri(uri) do
    if safe_uri_text?(uri) do
      parse_valid_redirect_uri(uri)
    else
      :error
    end
  end

  defp parse_valid_redirect_uri(uri) do
    case URI.parse(uri) do
      %URI{scheme: scheme, host: host, userinfo: nil, fragment: nil} = parsed
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        if valid_port?(parsed.port), do: {:ok, parsed}, else: :error

      _ ->
        :error
    end
  end

  defp matches_registered?(uri, parsed_uri, registered_uris, allow_loopback?) do
    Enum.any?(registered_uris, fn
      registered when is_binary(registered) ->
        uri == registered or
          (allow_loopback? and loopback_ephemeral_match?(uri, parsed_uri, registered))

      _ ->
        false
    end)
  end

  defp loopback_ephemeral_match?(uri, %URI{} = candidate, registered) do
    with {:ok, %URI{} = reg} <- parse_redirect_uri(registered),
         true <- loopback_http_uri?(candidate) and loopback_http_uri?(reg),
         true <- explicit_port?(uri, candidate.port) do
      candidate.scheme == reg.scheme and
        String.downcase(candidate.host) == String.downcase(reg.host) and
        normalize_path(candidate.path) == normalize_path(reg.path) and
        candidate.query == reg.query
    else
      _ -> false
    end
  end

  defp loopback_http_uri?(%URI{scheme: "http", host: host, userinfo: nil, fragment: nil})
       when is_binary(host) do
    MapSet.member?(@loopback_hosts, String.downcase(host))
  end

  defp loopback_http_uri?(_uri), do: false

  defp explicit_port?(uri, port) when is_binary(uri) and is_integer(port) do
    case String.split(uri, "://", parts: 2) do
      [_scheme, rest] ->
        authority = rest |> String.split(["/", "?", "#"], parts: 2) |> hd()
        String.ends_with?(authority, ":" <> Integer.to_string(port))

      _ ->
        false
    end
  end

  defp explicit_port?(_uri, _port), do: false

  defp normalize_path(nil), do: "/"
  defp normalize_path(""), do: "/"
  defp normalize_path(path), do: path

  defp effective_port("https", nil), do: 443
  defp effective_port("http", nil), do: 80
  defp effective_port(_scheme, port), do: port

  defp valid_port?(nil), do: true
  defp valid_port?(port) when is_integer(port) and port > 0 and port <= 65_535, do: true
  defp valid_port?(_port), do: false
end
