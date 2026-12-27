defmodule ServiceRadarWebNG.Plugins.ImportFailureMessages do
  @moduledoc """
  Maps first-party plugin import failures to specific, actionable messages.

  The batch summary and the single-plugin import previously flattened every
  non-atom error to "import was rejected", which hid the real cause: an
  egress proxy rejecting the registry connection reads exactly like a
  signature failure. The transport errors carry enough shape to say what
  failed and where; this module is the one place that vocabulary is
  translated, and it never includes secret material (token values, query
  strings) -- only the failure class and the host it applies to.
  """

  alias Ash.Error.Changes.InvalidAttribute
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient

  @plugin_registry_host FirstPartyReleaseClient.oci_registry()

  @doc """
  Attaches the destination host to a CONNECT-tunnel failure.

  `:httpc` reports an egress proxy refusing a CONNECT as
  `{:could_not_establish_ssl_tunnel, {proto, status, phrase}}`, with no
  destination in it, so only the caller that made the request can say which
  host was refused. Pass the host only, never the URL: a pre-signed asset URL's
  query is a credential. Every other reason is returned unchanged.
  """
  @spec with_refused_host(term(), String.t() | nil) :: term()
  def with_refused_host({:could_not_establish_ssl_tunnel, _response} = reason, host) when is_binary(host) and host != "",
    do: {:egress_tunnel_refused, host, reason}

  def with_refused_host(reason, _host), do: reason

  @doc """
  Renders an import failure reason as operator-facing text.

  Unknown reasons fall back to `"import was rejected"`, the previous
  behavior, rather than leaking an inspected term.
  """
  @spec reason_to_text(term()) :: String.t()
  def reason_to_text(reason)

  # :httpc's CONNECT-tunnel rejection. A 407 is the egress proxy's ACL
  # refusing the destination, not the destination refusing us: the remedy is
  # allowing the host in the proxy policy, so say both halves.
  def reason_to_text({:egress_tunnel_refused, host, {:could_not_establish_ssl_tunnel, {_proto, 407, _phrase}}}) do
    "egress proxy rejected the connection to #{host} (HTTP 407) - allow #{acl_subject(host)} in the egress proxy ACL"
  end

  def reason_to_text({:egress_tunnel_refused, host, {:could_not_establish_ssl_tunnel, {_proto, status, phrase}}})
      when is_integer(status) do
    "egress proxy rejected the CONNECT tunnel to #{host} (HTTP #{status}#{proxy_phrase(phrase)})"
  end

  def reason_to_text({:egress_tunnel_refused, _host, reason}), do: reason_to_text(reason)

  # Without a host, naming one would be a guess: the refusal may be for any
  # host the import or check reached through the proxy.
  def reason_to_text({:could_not_establish_ssl_tunnel, {_proto, 407, _phrase}}) do
    "the egress proxy refused the connection (HTTP 407) - allow the destination host in the egress proxy ACL"
  end

  def reason_to_text({:could_not_establish_ssl_tunnel, {_proto, status, phrase}}) when is_integer(status) do
    "egress proxy rejected the CONNECT tunnel (HTTP #{status}#{proxy_phrase(phrase)})"
  end

  # Registry auth: 401/403 from the OCI token or manifest endpoints is a
  # credential problem, not a transport problem.
  def reason_to_text({:oci_token_http_error, status}) when status in [401, 403],
    do: "plugin registry rejected the credentials (HTTP #{status})"

  def reason_to_text({:oci_manifest_http_error, status}) when status in [401, 403],
    do: "plugin registry rejected the credentials (HTTP #{status})"

  def reason_to_text({:oci_token_http_error, status}), do: "plugin registry token endpoint returned HTTP #{status}"

  def reason_to_text({:oci_manifest_http_error, status}), do: "plugin registry returned HTTP #{status} for the manifest"

  def reason_to_text({:artifact_http_error, status}), do: "plugin artifact download returned HTTP #{status}"

  def reason_to_text({:catalog_index_http_error, status}), do: "catalog index endpoint returned HTTP #{status}"

  # One release's catalog index could not be read. Names the release and the
  # asset only: the asset's download URL may be pre-signed, and its query is a
  # credential.
  def reason_to_text({:release_index_unavailable, release_tag, asset_name, reason}) do
    "release #{release_tag} index #{asset_name} could not be loaded: #{reason_to_text(reason)}"
  end

  def reason_to_text({:catalog_source_unavailable, source_name, reason}) do
    "catalog source #{source_name} could not be loaded: #{reason_to_text(reason)}"
  end

  def reason_to_text(:untrusted_oci_registry), do: "plugin registry is not trusted for this source"

  def reason_to_text(:object_damaged), do: "the stored package is damaged; import or upload it again"

  def reason_to_text(:object_incomplete),
    do: "the stored package could not be read completely; try again, and import or upload it again if this keeps failing"

  def reason_to_text(%Ash.Error.Invalid{errors: errors}) when is_list(errors) do
    extract_ash_error_text(errors)
  end

  def reason_to_text(%InvalidAttribute{field: :manifest, message: message}) do
    "manifest schema invalid: #{message}"
  end

  def reason_to_text(%InvalidAttribute{field: field, message: message}) do
    "#{field} invalid: #{message}"
  end

  def reason_to_text({:invalid_manifest, errors}) when is_list(errors) do
    "manifest schema invalid: #{Enum.join(errors, "; ")}"
  end

  def reason_to_text({:invalid_manifest, error}) when is_binary(error) do
    "manifest schema invalid: #{error}"
  end

  def reason_to_text({:invalid_config_schema, errors}) when is_list(errors) do
    "config schema invalid: #{Enum.join(errors, "; ")}"
  end

  def reason_to_text({:invalid_config_schema, error}) when is_binary(error) do
    "config schema invalid: #{error}"
  end

  def reason_to_text({:invalid_bundle, subreason}) do
    "plugin bundle is invalid: #{reason_to_text(subreason)}"
  end

  def reason_to_text({:error, subreason}), do: reason_to_text(subreason)

  # EgressClient normalizes :httpc connect failures to Req.TransportError with
  # the underlying reason atom; raw atoms arrive from httpc and Req paths.
  def reason_to_text(%Req.TransportError{reason: reason}), do: transport_reason(reason)

  def reason_to_text({:failed_connect, info}) when is_list(info) do
    # Match EgressClient's normalization: the trailing {family, options, reason}
    # tuple carries the connect reason.
    case List.last(info) do
      {_family, _options, reason} when is_atom(reason) -> transport_reason(reason)
      _ -> "import was rejected"
    end
  end

  def reason_to_text(reason) when is_atom(reason), do: transport_reason(reason)

  def reason_to_text(reason) when is_binary(reason), do: reason

  def reason_to_text(_reason), do: "import was rejected"

  @doc """
  Renders the `failed_releases` of a catalog listing as one warning line, or
  `nil` when every indexed release was read.
  """
  @spec failed_releases_text([map()] | nil) :: String.t() | nil
  def failed_releases_text(failed_releases) when is_list(failed_releases) and failed_releases != [] do
    details = Enum.map_join(failed_releases, "; ", &reason_to_text(Map.get(&1, :reason)))
    count = length(failed_releases)
    {noun, verb} = if count == 1, do: {"release", "is"}, else: {"releases", "are"}

    "#{count} #{noun} could not be read and #{verb} not listed: #{details}"
  end

  def failed_releases_text(_failed_releases), do: nil

  defp extract_ash_error_text(errors) do
    Enum.find_value(errors, fn
      %InvalidAttribute{field: :manifest, message: message} ->
        "manifest schema invalid: #{message}"

      %InvalidAttribute{field: field, message: message} ->
        "#{field} invalid: #{message}"

      %{message: message} when is_binary(message) and message != "" ->
        message

      _ ->
        nil
    end) || "import was rejected"
  end

  defp transport_reason(:timeout), do: "connection to the plugin host timed out"
  defp transport_reason(:connect_timeout), do: "connection to the plugin host timed out"
  defp transport_reason(:econnrefused), do: "connection to the plugin host was refused"
  defp transport_reason(:nxdomain), do: "DNS lookup for the plugin host failed"

  defp transport_reason({:tls_alert, alert}) when is_atom(alert) or is_binary(alert),
    do: "TLS connection to the plugin host failed (#{alert})"

  defp transport_reason(:tls_alert), do: "TLS connection to the plugin host failed"
  defp transport_reason(:certificate_expired), do: "TLS certificate for the plugin host expired"
  defp transport_reason(:handshake_failure), do: "TLS handshake with the plugin host failed"

  defp transport_reason(reason) when is_atom(reason) do
    reason
    |> Atom.to_string()
    |> String.replace("_", " ")
  end

  defp transport_reason(_reason), do: "import was rejected"

  defp acl_subject(@plugin_registry_host), do: "the plugin registry host"
  defp acl_subject(host), do: host

  # Preserve the proxy's status phrase when it is text.
  defp proxy_phrase(phrase) when is_list(phrase) or is_binary(phrase), do: ": #{phrase}"

  defp proxy_phrase(_), do: ""
end
