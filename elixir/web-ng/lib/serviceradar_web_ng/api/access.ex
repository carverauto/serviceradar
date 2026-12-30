defmodule ServiceRadarWebNG.Api.Access do
  @moduledoc """
  Shared read functions used by HTTP controllers and MCP tools.

  MCP must not grow a second query path. Callers pass `current_scope` and
  Ash is always authorized.
  """

  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadarWebNG.Devices.MergedAvailability
  alias ServiceRadarWebNG.HorizonProxy
  alias ServiceRadarWebNG.SRQL.EntityAccess

  require Ash.Query

  @default_limit 100

  # An HTTP-surface policy bound, not a storage limit: `Device.read` imposes no
  # ceiling, so a client wanting the whole inventory pages or streams. Keep this
  # explicit rather than relying on any resource-level cap -- Ash silently clamps a
  # page above the action's `max_page_size` and then reports the short page as
  # complete, so a bound that is enforced here stays visible instead of becoming a
  # truncation nobody can see.
  @max_limit 500
  @max_offset 100_000

  @uid_pattern ~r/^[A-Za-z0-9][A-Za-z0-9:._-]*$/
  @graph_seed_pattern ~r/^[A-Za-z0-9][A-Za-z0-9:._\/-]*$/

  @spec default_limit() :: pos_integer()
  def default_limit, do: @default_limit

  @spec max_limit() :: pos_integer()
  def max_limit, do: @max_limit

  @spec execute_query(term(), map()) :: {:ok, map()} | {:error, term()}
  def execute_query(scope, params) when is_map(params) do
    params = params |> stringify_keys() |> Map.put("scope", scope)

    # A pre-gate only. The permitted signal set for a signal-scoped entity
    # (`otel_services`) is deliberately NOT forwarded in `params`: those come
    # from the HTTP/MCP client, so a set carried there would be client-settable.
    # `query_request/1` re-derives the set from the same server-side `scope`
    # through `EntityAccess.authorize_signals/3` and passes it to translate.
    with :ok <- EntityAccess.authorize(Map.get(params, "query"), scope) do
      srql_module().query_request(params)
    end
  end

  @spec srql_catalog(term()) :: map()
  def srql_catalog(scope) do
    case Application.fetch_env!(:serviceradar_web_ng, :srql_catalog) do
      {mod, fun} -> apply(mod, fun, [scope])
      fun when is_function(fun, 1) -> fun.(scope)
    end
  end

  @doc """
  Restrict a catalog payload to one entity. MCP agents should pass `entity`
  so they do not ingest the full ~50-entity map.
  """
  @spec slice_srql_catalog(map(), String.t() | nil) :: {:ok, map()} | {:error, String.t()}
  def slice_srql_catalog(catalog, entity) when entity in [nil, ""], do: {:ok, catalog}

  def slice_srql_catalog(catalog, entity) when is_binary(entity) do
    wanted = entity |> String.trim() |> String.downcase()
    entities = Map.get(catalog, "entities") || %{}
    aliases = Map.get(catalog, "entity_aliases") || %{}
    canonical = resolve_catalog_alias(wanted, aliases, entities)

    case Enum.find(entities, fn {id, meta} ->
           down = String.downcase(to_string(id))
           down == canonical or down == wanted or entity_meta_has_alias?(meta, wanted)
         end) do
      {id, meta} ->
        {:ok, Map.put(catalog, "entities", %{id => meta})}

      nil ->
        known =
          entities
          |> Map.keys()
          |> Enum.map(&to_string/1)
          |> Enum.sort()
          |> Enum.join(", ")

        {:error, "unknown SRQL entity #{inspect(entity)}. Known ids: #{known}"}
    end
  end

  def slice_srql_catalog(_catalog, _entity), do: {:error, "entity must be a string"}

  defp resolve_catalog_alias(wanted, aliases, _entities) when is_map(aliases) do
    case Enum.find(aliases, fn {alias_name, _target} ->
           String.downcase(to_string(alias_name)) == wanted
         end) do
      {_alias_name, target} when is_binary(target) -> String.downcase(target)
      _ -> wanted
    end
  end

  defp resolve_catalog_alias(wanted, _aliases, _entities), do: wanted

  defp entity_meta_has_alias?(%{"aliases" => list}, wanted) when is_list(list) do
    Enum.any?(list, &(String.downcase(to_string(&1)) == wanted))
  end

  defp entity_meta_has_alias?(_meta, _wanted), do: false

  # Reads the inventory as operators see it (`Device :inventory`): a record marked
  # source_retired is listed only when `include_retired` is true.
  @spec list_devices(term(), map()) :: [struct()]
  def list_devices(scope, opts) when is_map(opts) do
    Device
    |> Ash.Query.for_read(:inventory, %{include_retired: opts[:include_retired] == true}, scope: scope)
    |> Ash.Query.sort(last_seen_time: :desc)
    |> maybe_filter_search(opts[:search])
    |> maybe_filter_status(opts[:status])
    |> maybe_filter_gateway_id(opts[:gateway_id])
    |> maybe_filter_device_type(opts[:device_type])
    |> Ash.read!(
      scope: scope,
      page: [limit: opts[:limit] || @default_limit, offset: opts[:offset] || 0]
    )
    |> Map.fetch!(:results)
  end

  @spec get_device(term(), term()) ::
          {:ok, struct()} | {:error, :not_found} | {:error, {:invalid, String.t()}}
  def get_device(scope, uid) do
    with {:ok, parsed} <- parse_uid(uid) do
      case Device.get_by_uid(parsed, false, scope: scope) do
        {:ok, device} -> {:ok, device}
        {:error, %Ash.Error.Query.NotFound{}} -> {:error, :not_found}
        {:error, %Ash.Error.Forbidden{}} -> {:error, :not_found}
        {:error, _} -> {:error, :not_found}
      end
    end
  end

  @doc """
  Read-only Horizon IP/prefix/ASN intelligence lookup via `ServiceRadarWebNG.HorizonProxy`
  (same path and RBAC permission as `GET /api/horizon/v1/intel/lookup`).
  """
  @spec horizon_intel_lookup(term(), map()) :: {:ok, map()} | {:error, term()}
  def horizon_intel_lookup(scope, params) when is_map(params) do
    with {:ok, route} <-
           HorizonProxy.resolve_route("GET", "v1", ["intel", "lookup"], "/api/horizon/v1/intel/lookup"),
         :ok <- require_permission(scope, route.required_permission),
         {:ok, query_pairs} <- build_horizon_intel_query(params),
         {:ok, query_string} <- HorizonProxy.validate_query_string(URI.encode_query(query_pairs)),
         {:ok, upstream} <- HorizonProxy.resolve_upstream(),
         {:ok, %{status: status, body: body}} <- HorizonProxy.forward(route, upstream, query_string: query_string) do
      decode_horizon_intel_response(status, body)
    else
      {:error, :forbidden} -> {:error, :forbidden}
      {:error, :not_configured} -> {:error, "horizon is not configured"}
      {:error, :invalid_upstream_url} -> {:error, "horizon upstream configuration is invalid"}
      {:error, :upstream_timeout} -> {:error, "horizon upstream request timed out"}
      {:error, :upstream_unavailable} -> {:error, "horizon upstream is unavailable"}
      {:error, :invalid_query} -> {:error, "invalid intel lookup parameters"}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, _reason} -> {:error, "horizon intel lookup failed"}
    end
  end

  @doc """
  Bounded topology reasoning requiring `observability.events.view`.

  Runs `blast_radius` and `multi_hop_trace` against `TopologyGraph.GraphStore`,
  and serves `shared_fate_spofs` and `customer_cone` from Horizon via
  `ServiceRadarWebNG.HorizonProxy` scoped to this deployment's egress data.
  """
  @spec topology_blast_radius(term(), map()) :: {:ok, map()} | {:error, term()}
  def topology_blast_radius(scope, params) when is_map(params) do
    with :ok <- require_permission(scope, "observability.events.view"),
         {:ok, mode} <- parse_graph_mode(params[:mode] || params["mode"]) do
      opts = [
        max_hops: clamp_graph_bound(params[:max_hops] || params["max_hops"], 4, 8),
        limit: clamp_graph_bound(params[:limit] || params["limit"], 50, 200),
        min_targets: clamp_graph_bound(params[:min_targets] || params["min_targets"], 2, 200)
      ]

      dispatch_graph_mode(mode, params, opts)
    end
  end

  defp dispatch_graph_mode("shared_fate_spofs", _params, opts) do
    limit = Keyword.fetch!(opts, :limit)
    min_targets = Keyword.fetch!(opts, :min_targets)

    case HorizonProxy.call_egress(:shared_fate, %{
           "min_targets" => min_targets,
           "limit" => limit
         }) do
      {:ok, %{data: report, scope: egress_scope}} ->
        spofs =
          report
          |> Map.get("nodes", [])
          |> List.wrap()
          |> Enum.map(&map_shared_fate_spof(&1, egress_scope))

        {:ok,
         %{
           "mode" => "shared_fate_spofs",
           "spofs" => spofs,
           "count" => length(spofs),
           "coverage" => Map.get(report, "coverage"),
           "truncated" => Map.get(report, "nodes_truncated") == true
         }}

      {:error, :empty_egress_scope} ->
        {:ok,
         %{
           "mode" => "shared_fate_spofs",
           "spofs" => [],
           "count" => 0,
           "coverage" => "none",
           "truncated" => false
         }}

      {:error, reason} ->
        map_horizon_egress_error(reason)
    end
  end

  defp dispatch_graph_mode("blast_radius", params, opts) do
    with {:ok, seed} <- parse_graph_seed(params[:seed] || params["seed"], "seed"),
         {:ok, result} <- TopologyGraph.blast_radius(seed, opts) do
      {:ok, Map.put(result, "mode", "blast_radius")}
    end
  end

  defp dispatch_graph_mode("customer_cone", params, opts) do
    max_hops = Keyword.fetch!(opts, :max_hops)
    limit = Keyword.fetch!(opts, :limit)

    with {:ok, seed} <- parse_graph_seed(params[:seed] || params["seed"], "seed") do
      case HorizonProxy.call_egress(:customer_cone, %{
             "seed" => seed,
             "max_hops" => max_hops,
             "limit" => limit
           }) do
        {:ok, %{data: report, scope: egress_scope, params: %{seed_asn: seed_asn}}} ->
          customer_asns =
            report
            |> Map.get("customer_asns", [])
            |> List.wrap()
            |> Enum.filter(&is_integer/1)

          impacted_asns = Enum.uniq([seed_asn | customer_asns])

          impacted_devices =
            impacted_asns
            |> Enum.flat_map(&Map.get(egress_scope.devices_by_asn, &1, []))
            |> Enum.uniq()
            |> Enum.sort()
            |> Enum.map(&%{"id" => &1, "kind" => "Device"})

          customer_asn_nodes =
            Enum.map(customer_asns, fn asn ->
              %{"id" => "asn:#{asn}", "kind" => "ASN", "asn" => asn}
            end)

          {:ok,
           %{
             "mode" => "customer_cone",
             "asn_id" => seed,
             "max_hops" => max_hops,
             "truncated" => Map.get(report, "truncated") == true,
             "customer_asns" => customer_asn_nodes,
             "impacted_devices" => impacted_devices,
             "asns" => Map.get(report, "asns", [])
           }}

        {:error, reason} ->
          map_horizon_egress_error(reason)
      end
    end
  end

  defp dispatch_graph_mode("multi_hop_trace", params, opts) do
    with {:ok, seed} <- parse_graph_seed(params[:seed] || params["seed"], "seed"),
         {:ok, target} <- parse_optional_graph_seed(params[:target] || params["target"]),
         {:ok, result} <- TopologyGraph.multi_hop_trace(%{from: seed, to: target}, opts) do
      {:ok, Map.put(result, "mode", "multi_hop_trace")}
    end
  end

  defp map_shared_fate_spof(node, egress_scope) when is_map(node) do
    upstream_asns =
      node
      |> Map.get("upstream_asns", [])
      |> List.wrap()
      |> Enum.filter(&is_integer/1)

    targets =
      node
      |> Map.get("targets", [])
      |> List.wrap()

    devices =
      upstream_asns
      |> Enum.flat_map(&Map.get(egress_scope.devices_by_asn, &1, []))
      |> Enum.uniq()
      |> Enum.sort()

    %{
      "id" => Map.get(node, "id"),
      "kind" => Map.get(node, "kind"),
      "asn" => Map.get(node, "asn"),
      "targets" => targets,
      "target_count" => length(targets),
      "upstream_asns" => upstream_asns,
      "devices" => devices,
      "device_count" => length(devices)
    }
  end

  defp map_horizon_egress_error(:not_configured), do: {:error, "horizon_not_configured"}
  defp map_horizon_egress_error(:endpoint_unavailable), do: {:error, "horizon_endpoint_unavailable"}
  defp map_horizon_egress_error(:seed_outside_egress_scope), do: {:error, "seed_outside_egress_scope"}
  defp map_horizon_egress_error(:empty_egress_scope), do: {:error, "empty_egress_scope"}
  defp map_horizon_egress_error(:egress_scope_unavailable), do: {:error, "egress_scope_unavailable"}
  defp map_horizon_egress_error(:invalid_body), do: {:error, "invalid seed"}
  defp map_horizon_egress_error(:invalid_upstream_url), do: {:error, "horizon_endpoint_unavailable"}
  defp map_horizon_egress_error(:upstream_timeout), do: {:error, "horizon_endpoint_unavailable"}
  defp map_horizon_egress_error(:upstream_unavailable), do: {:error, "horizon_endpoint_unavailable"}
  defp map_horizon_egress_error({:http_error, _status}), do: {:error, "horizon_endpoint_unavailable"}
  defp map_horizon_egress_error(reason) when is_binary(reason), do: {:error, reason}
  defp map_horizon_egress_error(_reason), do: {:error, "horizon_endpoint_unavailable"}

  defp parse_graph_mode(mode) when is_binary(mode) do
    case String.trim(mode) do
      valid when valid in ["blast_radius", "shared_fate_spofs", "customer_cone", "multi_hop_trace"] ->
        {:ok, valid}

      _ ->
        {:error, "mode must be one of blast_radius, shared_fate_spofs, customer_cone, multi_hop_trace"}
    end
  end

  defp parse_graph_mode(_),
    do: {:error, "mode must be one of blast_radius, shared_fate_spofs, customer_cone, multi_hop_trace"}

  defp parse_optional_graph_seed(nil), do: {:ok, nil}
  defp parse_optional_graph_seed(""), do: {:ok, nil}
  defp parse_optional_graph_seed(val), do: parse_graph_seed(val, "target")

  defp parse_graph_seed(value, field_name) when is_binary(value) do
    trimmed = String.trim(value)

    cond do
      trimmed == "" -> {:error, "#{field_name} is required"}
      String.length(trimmed) > 255 -> {:error, "#{field_name} is too long"}
      valid_graph_seed?(trimmed) -> {:ok, trimmed}
      true -> {:error, "invalid #{field_name}"}
    end
  end

  defp parse_graph_seed(value, _field_name) when is_integer(value) and value > 0, do: {:ok, Integer.to_string(value)}

  defp parse_graph_seed(_, field_name), do: {:error, "#{field_name} is required"}

  defp valid_graph_seed?(trimmed) do
    Regex.match?(@graph_seed_pattern, trimmed) or valid_ip_or_cidr?(trimmed)
  end

  defp valid_ip_or_cidr?(value) do
    case String.split(value, "/", parts: 2) do
      [ip_part] ->
        match?({:ok, _}, :inet.parse_strict_address(String.to_charlist(ip_part)))

      [ip_part, mask_part] ->
        with {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip_part)),
             {mask, ""} <- Integer.parse(mask_part) do
          valid_cidr_mask?(addr, mask)
        else
          _ -> false
        end
    end
  end

  defp clamp_graph_bound(val, _default, max) when is_integer(val) and val > 0, do: min(val, max)
  defp clamp_graph_bound(_, default, _max), do: default

  # ServiceRadarWebNG cannot reference ServiceRadarWebNG.RBAC or Scope due to
  # Boundary rules, so mirror EntityAccess's CoreRBAC permission check here.
  defp require_permission(%{permissions: %MapSet{} = permissions}, permission) when is_binary(permission) do
    if CoreRBAC.Catalog.holds?(permissions, permission), do: :ok, else: {:error, :forbidden}
  end

  defp require_permission(%{user: user}, permission) when not is_nil(user) and is_binary(permission) do
    if CoreRBAC.has_permission?(user, permission), do: :ok, else: {:error, :forbidden}
  end

  defp require_permission(_scope, _permission), do: {:error, :forbidden}

  defp build_horizon_intel_query(params) do
    with {:ok, asn} <- parse_optional_asn(params[:asn] || params["asn"]),
         {:ok, prefix} <- parse_optional_prefix(params[:prefix] || params["prefix"]),
         {:ok, ip} <- parse_optional_ip(params[:ip] || params["ip"]) do
      pairs =
        Enum.reject(
          [
            {"asn", asn},
            {"ip", ip},
            {"prefix", prefix}
          ],
          fn {_k, v} -> is_nil(v) end
        )

      if pairs == [] do
        {:error, "at least one of asn, prefix, or ip is required"}
      else
        {:ok, pairs}
      end
    end
  end

  defp parse_optional_asn(nil), do: {:ok, nil}
  defp parse_optional_asn(""), do: {:ok, nil}

  defp parse_optional_asn(asn) when is_integer(asn) and asn > 0 and asn <= 4_294_967_295 do
    {:ok, Integer.to_string(asn)}
  end

  defp parse_optional_asn(asn) when is_binary(asn) do
    case Integer.parse(String.trim(asn)) do
      {value, ""} -> parse_optional_asn(value)
      _ -> {:error, "asn must be a positive 32-bit integer"}
    end
  end

  defp parse_optional_asn(_), do: {:error, "asn must be a positive 32-bit integer"}

  defp parse_optional_ip(nil), do: {:ok, nil}
  defp parse_optional_ip(""), do: {:ok, nil}

  defp parse_optional_ip(ip) when is_binary(ip) do
    trimmed = String.trim(ip)

    case :inet.parse_strict_address(String.to_charlist(trimmed)) do
      {:ok, _addr} -> {:ok, trimmed}
      {:error, _} -> {:error, "ip must be a valid IPv4 or IPv6 address"}
    end
  end

  defp parse_optional_ip(_), do: {:error, "ip must be a valid IPv4 or IPv6 address"}

  defp parse_optional_prefix(nil), do: {:ok, nil}
  defp parse_optional_prefix(""), do: {:ok, nil}

  defp parse_optional_prefix(prefix) when is_binary(prefix) do
    trimmed = String.trim(prefix)

    with [ip_part, mask_part] <- String.split(trimmed, "/", parts: 2),
         {:ok, addr} <- :inet.parse_strict_address(String.to_charlist(ip_part)),
         {mask, ""} <- Integer.parse(mask_part),
         true <- valid_cidr_mask?(addr, mask) do
      {:ok, trimmed}
    else
      _ -> {:error, "prefix must be a valid IPv4 or IPv6 CIDR (e.g. 1.1.1.0/24)"}
    end
  end

  defp parse_optional_prefix(_), do: {:error, "prefix must be a valid IPv4 or IPv6 CIDR (e.g. 1.1.1.0/24)"}

  defp valid_cidr_mask?(addr, mask) when tuple_size(addr) == 4, do: mask >= 0 and mask <= 32
  defp valid_cidr_mask?(addr, mask) when tuple_size(addr) == 8, do: mask >= 0 and mask <= 128
  defp valid_cidr_mask?(_, _), do: false

  defp decode_horizon_intel_response(status, body) when status >= 200 and status < 300 do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, decoded} -> {:ok, %{"data" => decoded}}
      {:error, _} -> {:error, "horizon returned invalid JSON"}
    end
  end

  defp decode_horizon_intel_response(status, body) do
    message =
      case Jason.decode(body) do
        {:ok, %{"error" => err}} when is_binary(err) -> err
        {:ok, %{"message" => msg}} when is_binary(msg) -> msg
        _ -> "horizon upstream returned status #{status}"
      end

    {:error, message}
  end

  @spec parse_uid(term()) :: {:ok, String.t()} | {:error, {:invalid, String.t()}}
  def parse_uid(value) when is_binary(value) do
    value = String.trim(value)

    cond do
      value == "" -> {:error, {:invalid, "invalid uid"}}
      String.length(value) > 200 -> {:error, {:invalid, "invalid uid"}}
      Regex.match?(@uid_pattern, value) -> {:ok, value}
      true -> {:error, {:invalid, "invalid uid"}}
    end
  end

  def parse_uid(_), do: {:error, {:invalid, "invalid uid"}}

  @spec clamp_limit(term()) :: pos_integer()
  def clamp_limit(nil), do: @default_limit
  def clamp_limit(limit) when is_integer(limit) and limit > 0, do: min(limit, @max_limit)

  def clamp_limit(limit) when is_binary(limit) do
    case Integer.parse(String.trim(limit)) do
      {value, ""} -> clamp_limit(value)
      _ -> @default_limit
    end
  end

  def clamp_limit(_), do: @default_limit

  @spec clamp_offset(term()) :: non_neg_integer()
  def clamp_offset(nil), do: 0
  def clamp_offset(offset) when is_integer(offset) and offset >= 0, do: min(offset, @max_offset)

  def clamp_offset(offset) when is_binary(offset) do
    case Integer.parse(String.trim(offset)) do
      {value, ""} -> clamp_offset(value)
      _ -> 0
    end
  end

  def clamp_offset(_), do: 0

  @doc """
  The API maps of `devices`, each with its canonical availability (read in one query):
  `is_available` stays the last decided boolean, and `availability_state` is the only
  source of `unknown`.
  """
  @spec devices_to_maps([struct()]) :: [map()]
  def devices_to_maps(devices) do
    availability = devices |> Enum.map(& &1.uid) |> MergedAvailability.load()
    Enum.map(devices, &device_to_map(&1, Map.get(availability, &1.uid)))
  end

  @spec device_to_map(struct(), MergedAvailability.t() | nil) :: map()
  def device_to_map(device, availability \\ nil) do
    Map.merge(
      %{
        "uid" => device.uid,
        "type" => device.type,
        "name" => device.name,
        "hostname" => device.hostname,
        "ip" => device.ip,
        "mac" => device.mac,
        "vendor_name" => device.vendor_name,
        "gateway_id" => device.gateway_id,
        "is_available" => device.is_available,
        "last_seen_time" => normalize_value(device.last_seen_time),
        "first_seen_time" => normalize_value(device.first_seen_time)
      },
      MergedAvailability.api_fields(availability)
    )
  end

  defp stringify_keys(params) do
    Map.new(params, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      {key, value} -> {key, value}
    end)
  end

  defp srql_module do
    Application.get_env(:serviceradar_web_ng, :srql_module, ServiceRadarWebNG.SRQL)
  end

  defp maybe_filter_search(query, nil), do: query
  defp maybe_filter_search(query, ""), do: query

  defp maybe_filter_search(query, search) when is_binary(search) do
    like = "%#{escape_like(search)}%"

    Ash.Query.filter(
      query,
      fragment("? ILIKE ? OR ? ILIKE ? OR ? ILIKE ?", hostname, ^like, ip, ^like, uid, ^like)
    )
  end

  defp maybe_filter_search(query, _), do: query

  # Status reads the canonical availability state, so `online`, `offline` and
  # `unknown` partition the inventory the way the device list counts it.
  defp maybe_filter_status(query, status) when status in [:online, "online"],
    do: filter_availability_state(query, "available")

  defp maybe_filter_status(query, status) when status in [:offline, "offline"],
    do: filter_availability_state(query, "unavailable")

  defp maybe_filter_status(query, status) when status in [:unknown, "unknown"],
    do: filter_availability_state(query, "unknown")

  defp maybe_filter_status(query, _), do: query

  defp filter_availability_state(query, state) do
    Ash.Query.filter(
      query,
      fragment(
        "? IN (SELECT s.uid FROM platform.ocsf_devices AS s WHERE s.availability_state = ?)",
        uid,
        ^state
      )
    )
  end

  defp maybe_filter_gateway_id(query, nil), do: query
  defp maybe_filter_gateway_id(query, ""), do: query

  defp maybe_filter_gateway_id(query, gateway_id) when is_binary(gateway_id) do
    Ash.Query.filter(query, gateway_id == ^gateway_id)
  end

  defp maybe_filter_gateway_id(query, _), do: query

  defp maybe_filter_device_type(query, nil), do: query
  defp maybe_filter_device_type(query, ""), do: query

  defp maybe_filter_device_type(query, device_type) when is_binary(device_type) do
    Ash.Query.filter(query, type == ^device_type)
  end

  defp maybe_filter_device_type(query, _), do: query

  defp escape_like(value) do
    value
    |> String.replace("\\", "\\\\")
    |> String.replace("%", "\\%")
    |> String.replace("_", "\\_")
  end

  defp normalize_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp normalize_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp normalize_value(value), do: value
end
