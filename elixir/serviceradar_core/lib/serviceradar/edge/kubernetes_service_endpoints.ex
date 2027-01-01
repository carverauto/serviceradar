defmodule ServiceRadar.Edge.KubernetesServiceEndpoints do
  @moduledoc """
  Discovers collector listener endpoints from Kubernetes `Service` objects in
  the current namespace.

  Fails open to `%{}` outside Kubernetes, on timeouts, or when RBAC denies
  `get`/`list` on `services`. Results are cached per namespace for 30 seconds
  so collector list views do not hammer the Kubernetes API server.
  """

  @default_sa_token_path "/var/run/secrets/kubernetes.io/serviceaccount/token"
  @default_sa_ca_path "/var/run/secrets/kubernetes.io/serviceaccount/ca.crt"
  @default_sa_namespace_path "/var/run/secrets/kubernetes.io/serviceaccount/namespace"
  @cache_ttl_ms 30_000
  @request_timeout_ms 2_000
  @ignored_port_names MapSet.new(["metrics", "grpc", "http-metrics"])

  @type endpoint :: %{
          address: String.t(),
          ip: String.t(),
          port: pos_integer() | nil,
          protocol: String.t() | nil,
          scope: String.t(),
          service_name: String.t() | nil
        }

  @doc """
  Returns a map of Kubernetes app label to sorted, deduplicated listener
  endpoints for the namespace.

  ## Options

    * `:k8s_endpoints` - Pre-computed `%{app_label => [endpoint]}` map override.
    * `:service_fetcher` - Zero-arity or one-arity `(namespace) -> {:ok, body} | {:error, reason}`
      override for testing or custom transports.
    * `:namespace` - Override namespace (defaults to `POD_NAMESPACE`, then the
      mounted ServiceAccount namespace file, then `"default"`).
    * `:cache?` - Set `false` to bypass the 30-second cache (default `true`).
  """
  @spec list_by_app(keyword()) :: %{optional(String.t()) => [endpoint()]}
  def list_by_app(opts \\ []) do
    cond do
      is_map(opts[:k8s_endpoints]) ->
        opts[:k8s_endpoints]

      is_function(opts[:service_fetcher], 0) ->
        fetch_with(opts[:service_fetcher])

      is_function(opts[:service_fetcher], 1) ->
        ns = resolve_namespace(opts)
        fetch_with(fn -> opts[:service_fetcher].(ns) end)

      not in_cluster?(opts) ->
        %{}

      true ->
        ns = resolve_namespace(opts)
        cache? = Keyword.get(opts, :cache?, true)
        fetch_cached(ns, cache?, opts)
    end
  end

  @doc """
  Pure parser that extracts listener endpoints grouped by Kubernetes app label
  from a `v1/ServiceList` response map.
  """
  @spec extract_endpoints_by_app(map()) :: %{optional(String.t()) => [endpoint()]}
  def extract_endpoints_by_app(%{"items" => items}) when is_list(items) do
    items
    |> Enum.reduce(%{}, fn service, acc ->
      case service_app_label(service) do
        nil ->
          acc

        app_label ->
          endpoints = service_endpoints(service)

          if endpoints == [] do
            acc
          else
            Map.update(acc, app_label, endpoints, &(&1 ++ endpoints))
          end
      end
    end)
    |> Map.new(fn {app, endpoints} ->
      {app, sort_and_dedupe(endpoints)}
    end)
  end

  def extract_endpoints_by_app(_), do: %{}

  @doc """
  Sorts and deduplicates endpoints with external endpoints first, then cluster,
  then host endpoints.
  """
  @spec sort_and_dedupe([endpoint()]) :: [endpoint()]
  def sort_and_dedupe(endpoints) when is_list(endpoints) do
    endpoints
    |> Enum.uniq_by(&{&1.ip, &1.port, &1.protocol, &1.scope})
    |> Enum.sort_by(fn ep ->
      {scope_rank(ep.scope), ep.port || 0, ep.protocol || "", ep.service_name || "", ep.ip}
    end)
  end

  @doc "Formats an IP and optional port into an endpoint address string (bracketing IPv6 literals)."
  @spec format_address(String.t(), pos_integer() | nil) :: String.t()
  def format_address(ip, nil), do: ip

  def format_address(ip, port) when is_binary(ip) and is_integer(port) do
    if String.contains?(ip, ":") and not String.starts_with?(ip, "[") do
      "[#{ip}]:#{port}"
    else
      "#{ip}:#{port}"
    end
  end

  defp scope_rank("external"), do: 0
  defp scope_rank("cluster"), do: 1
  defp scope_rank("host"), do: 2
  defp scope_rank(_), do: 3

  defp fetch_with(fun) do
    case fun.() do
      {:ok, body} when is_map(body) -> extract_endpoints_by_app(body)
      _ -> %{}
    end
  rescue
    _ -> %{}
  end

  defp fetch_cached(namespace, false, opts) do
    fetch_with(fn -> fetch_services_from_api(namespace, opts) end)
  end

  defp fetch_cached(namespace, true, opts) do
    cache_key = {__MODULE__, :cache, namespace}
    now_ms = System.monotonic_time(:millisecond)

    case :persistent_term.get(cache_key, nil) do
      {expires_at_ms, endpoints} when is_integer(expires_at_ms) and expires_at_ms > now_ms ->
        endpoints

      _ ->
        endpoints = fetch_with(fn -> fetch_services_from_api(namespace, opts) end)
        :persistent_term.put(cache_key, {now_ms + @cache_ttl_ms, endpoints})
        endpoints
    end
  end

  defp in_cluster?(opts) do
    host = Keyword.get(opts, :kubernetes_host) || System.get_env("KUBERNETES_SERVICE_HOST")
    token_path = Keyword.get(opts, :sa_token_path, @default_sa_token_path)
    ca_path = Keyword.get(opts, :sa_ca_path, @default_sa_ca_path)

    is_binary(host) and String.trim(host) != "" and File.exists?(token_path) and
      File.exists?(ca_path)
  end

  defp resolve_namespace(opts) do
    cond do
      ns = non_empty_string(Keyword.get(opts, :namespace)) ->
        ns

      ns = non_empty_string(System.get_env("POD_NAMESPACE")) ->
        ns

      true ->
        case File.read(Keyword.get(opts, :sa_namespace_path, @default_sa_namespace_path)) do
          {:ok, content} -> non_empty_string(content) || "default"
          _ -> "default"
        end
    end
  end

  defp fetch_services_from_api(namespace, opts) do
    host = Keyword.get(opts, :kubernetes_host) || System.get_env("KUBERNETES_SERVICE_HOST")
    port = Keyword.get(opts, :kubernetes_port) || System.get_env("KUBERNETES_SERVICE_PORT", "443")
    token_path = Keyword.get(opts, :sa_token_path, @default_sa_token_path)
    ca_path = Keyword.get(opts, :sa_ca_path, @default_sa_ca_path)

    with true <- is_binary(host) and String.trim(host) != "",
         {:ok, token} <- File.read(token_path),
         true <- File.exists?(ca_path) do
      url = "https://#{host}:#{port}/api/v1/namespaces/#{URI.encode_www_form(namespace)}/services"

      headers = [
        {"authorization", "Bearer " <> String.trim(token)},
        {"accept", "application/json"}
      ]

      connect_options = [
        timeout: @request_timeout_ms,
        transport_opts: [
          verify: :verify_peer,
          cacertfile: ca_path
        ]
      ]

      case Req.get(url,
             headers: headers,
             connect_options: connect_options,
             receive_timeout: @request_timeout_ms,
             retry: false
           ) do
        {:ok, %Req.Response{status: status, body: body}}
        when status in 200..299 and is_map(body) ->
          {:ok, body}

        _ ->
          {:error, :unavailable}
      end
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  end

  defp service_app_label(service) when is_map(service) do
    selector_app = get_in(service, ["spec", "selector", "app"])
    label_app = get_in(service, ["metadata", "labels", "app"])
    name_label = get_in(service, ["metadata", "labels", "app.kubernetes.io/name"])

    non_empty_string(selector_app) || non_empty_string(label_app) || non_empty_string(name_label)
  end

  defp service_app_label(_), do: nil

  defp service_endpoints(service) do
    name = get_in(service, ["metadata", "name"])
    spec = Map.get(service, "spec") || %{}
    svc_type = Map.get(spec, "type")
    ports = listener_ports(Map.get(spec, "ports"))

    external =
      if svc_type == "LoadBalancer" do
        ingress_hosts =
          service
          |> get_in(["status", "loadBalancer", "ingress"])
          |> extract_ingress_addresses()

        expand_endpoints(ingress_hosts, ports, "external", name)
      else
        []
      end

    cluster_ips =
      case non_empty_string(Map.get(spec, "clusterIP")) do
        nil -> []
        "None" -> []
        ip -> [ip]
      end

    cluster = expand_endpoints(cluster_ips, ports, "cluster", name)

    external ++ cluster
  end

  defp listener_ports(ports) when is_list(ports) do
    Enum.flat_map(ports, fn
      %{"port" => port} = entry when is_integer(port) and port > 0 ->
        port_name = entry |> Map.get("name") |> non_empty_string() |> downcase_or_nil()

        if port_name && MapSet.member?(@ignored_port_names, port_name) do
          []
        else
          proto =
            entry
            |> Map.get("protocol", "TCP")
            |> non_empty_string()
            |> downcase_or_nil() || "tcp"

          [{port, proto}]
        end

      _ ->
        []
    end)
  end

  defp listener_ports(_), do: []

  defp extract_ingress_addresses(ingress) when is_list(ingress) do
    Enum.flat_map(ingress, fn
      entry when is_map(entry) ->
        case non_empty_string(entry["ip"]) || non_empty_string(entry["hostname"]) do
          nil -> []
          addr -> [addr]
        end

      _ ->
        []
    end)
  end

  defp extract_ingress_addresses(_), do: []

  defp expand_endpoints(addresses, ports, scope, service_name) do
    for addr <- addresses, {port, proto} <- ports do
      %{
        address: format_address(addr, port),
        ip: addr,
        port: port,
        protocol: proto,
        scope: scope,
        service_name: service_name
      }
    end
  end

  defp non_empty_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_empty_string(_), do: nil

  defp downcase_or_nil(nil), do: nil
  defp downcase_or_nil(str), do: String.downcase(str)
end
