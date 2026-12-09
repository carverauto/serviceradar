defmodule ServiceRadar.NetworkDiscovery.TopologyGraph.HorizonEgressLookup do
  @moduledoc """
  Computes the deployment's Horizon egress set from ServiceRadar CNPG facts
  (`EgressScope`) and Horizon's `POST /api/v1/egress/status` lookup.

  Per `openspec/changes/narrow-horizon-egress-topology` (Decision 1):
  - Operator (`egress_upstream_asn`) and BMP upstream ASNs (primary and
    secondary) come directly from CNPG.
  - Covering prefixes and their origin ASNs come from Horizon's
    `POST /api/v1/egress/status` by egress interface global addresses and
    upstream ASNs (chunked to Horizon's 64-entry per-list bound).
  - The lookup runs when egress addresses or upstream ASNs change and once per
    snapshot generation.
  - When the lookup fails, the last successful lookup result is preserved
    (never widening the projection) and `lookup_fresh?` is marked `false` for
    the current inputs so lookup-dependent prune deletes defer until a lookup
    succeeds for the current inputs.
  - Newly eligible covering prefixes, origin ASNs, and upstream ASNs are written
    directly from the lookup result with their attributes and status without
    waiting for the next snapshot shard.
  """

  import Bitwise

  alias Palisade.NetworkAddressPolicy
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.SecretBroker
  alias ServiceRadar.HTTP.EgressClient
  alias ServiceRadar.Integrations.HorizonSettings
  alias ServiceRadar.NetworkDiscovery.TopologyGraph
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressScope
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.EgressStitch
  alias ServiceRadar.NetworkDiscovery.TopologyGraph.ExternalProjection
  alias ServiceRadar.Plugins.PluginAssignment
  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadar.Plugins.SecretRefs

  require Ash.Query
  require Logger

  @cache_table :serviceradar_horizon_egress_lookup_cache
  @cache_key :egress_set_state
  @max_scope_entries 64
  @default_timeout_ms 10_000
  @default_ttl_secs 900
  @horizon_plugin_id "cloud.serviceradar.horizon-feed"

  @horizon_secret_schema %{
    "properties" => %{
      "watchlist_api_key_secret_ref" => %{"secretRef" => true},
      "api_key_secret_ref" => %{"secretRef" => true}
    }
  }

  @forbidden_hosts MapSet.new([
                     "localhost",
                     "localhost.localdomain",
                     "metadata.google.internal",
                     "metadata.goog",
                     "instance-data"
                   ])

  @forbidden_ipv4_cidrs [
    {{0, 0, 0, 0}, 8},
    {{127, 0, 0, 0}, 8},
    {{169, 254, 0, 0}, 16},
    {{224, 0, 0, 0}, 4},
    {{240, 0, 0, 0}, 4}
  ]

  @type egress_set :: %{
          eligible_asns: MapSet.t(pos_integer()),
          eligible_prefixes: MapSet.t(String.t()),
          upstream_asns: MapSet.t(pos_integer()),
          egress_addresses: [String.t()],
          has_egress_addresses?: boolean(),
          covering_by_address: %{
            String.t() => %{prefix: String.t(), origin_asns: [pos_integer()]}
          },
          input_fingerprint: String.t(),
          lookup_fresh?: boolean(),
          snapshot_generation: String.t() | nil
        }

  @type ensure_meta :: %{
          lookup_ran?: boolean(),
          lookup_succeeded?: boolean(),
          changed?: boolean(),
          covering_changed?: boolean(),
          lookup_nodes: [map()]
        }

  @doc """
  Computes the stable SHA-256 fingerprint of the lookup inputs (egress addresses
  and upstream ASNs).
  """
  @spec input_fingerprint([String.t()], [pos_integer()]) :: String.t()
  def input_fingerprint(addresses, upstream_asns)
      when is_list(addresses) and is_list(upstream_asns) do
    payload =
      Jason.encode!(%{
        addresses: Enum.sort(Enum.uniq(addresses)),
        asns: Enum.sort(Enum.uniq(upstream_asns))
      })

    :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower)
  end

  @doc """
  Ensures the egress set is up-to-date for current CNPG inputs and (optionally)
  a Horizon snapshot generation (`:snapshot_generation`).

  Options:
  - `:egress_scope` - preloaded `EgressScope.t()` map
  - `:scope_loader` - zero-arity function returning `{:ok, EgressScope.t()} | {:error, term()}`
  - `:snapshot_generation` - RFC3339 string from the current snapshot shard
  - `:force_lookup` - force a Horizon lookup even if fingerprint and generation are unchanged
  - `:upstream_resolver` - zero-arity function returning `{:ok, %{base_url, api_key}} | {:error, term()}`
  - `:http_post` - `(url, body, headers, opts) -> {:ok, %{status: int, body: map | binary}} | {:error, term()}`
  - `:cache_table` - ETS table name (defaults to `#{@cache_table}`)
  - `:now` - `DateTime.t()` for deterministic timestamps
  """
  @spec ensure_egress_set(keyword()) ::
          {:ok, egress_set(), ensure_meta()} | {:error, :egress_scope_unavailable}
  def ensure_egress_set(opts \\ []) when is_list(opts) do
    table = Keyword.get(opts, :cache_table, @cache_table)
    snapshot_gen = non_blank(Keyword.get(opts, :snapshot_generation))
    force? = Keyword.get(opts, :force_lookup, false)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, scope} <- load_scope(opts) do
      upstream_asns = scope.asns
      addresses = scope.addresses
      fp = input_fingerprint(addresses, upstream_asns)
      cached = get_cached(table)

      should_lookup? =
        force? or
          is_nil(cached) or
          cached.input_fingerprint != fp or
          (is_binary(snapshot_gen) and cached.snapshot_generation != snapshot_gen) or
          not cached.lookup_fresh?

      cond do
        addresses == [] and upstream_asns == [] ->
          empty_set = %{
            eligible_asns: MapSet.new(),
            eligible_prefixes: MapSet.new(),
            upstream_asns: MapSet.new(),
            egress_addresses: [],
            has_egress_addresses?: false,
            covering_by_address: %{},
            input_fingerprint: fp,
            lookup_fresh?: true,
            snapshot_generation: snapshot_gen || (cached && cached.snapshot_generation)
          }

          covering_changed? = covering_changed?(cached, empty_set)
          put_cached(table, empty_set)

          {:ok, empty_set,
           %{
             lookup_ran?: false,
             lookup_succeeded?: true,
             changed?: is_nil(cached) or cached.input_fingerprint != fp or covering_changed?,
             covering_changed?: covering_changed?,
             lookup_nodes: []
           }}

        should_lookup? ->
          run_lookup_and_update(
            table,
            cached,
            addresses,
            upstream_asns,
            fp,
            snapshot_gen,
            now,
            opts
          )

        true ->
          {:ok, cached,
           %{
             lookup_ran?: false,
             lookup_succeeded?: true,
             changed?: false,
             covering_changed?: false,
             lookup_nodes: []
           }}
      end
    end
  end

  @doc """
  Refreshes the egress set from CNPG + Horizon lookup, upserts newly eligible
  prefixes/ASNs returned by the lookup into the graph store, and triggers
  `EgressStitch` reconciliation when covering prefixes or origin ASNs change.
  """
  @spec sync_egress_entities(keyword()) ::
          {:ok, egress_set(), ensure_meta()} | {:error, :egress_scope_unavailable}
  def sync_egress_entities(opts \\ []) when is_list(opts) do
    with {:ok, egress_set, meta} <- ensure_egress_set(opts) do
      maybe_write_lookup_nodes(meta, opts)
      maybe_reconcile_stitch(meta, opts)
      {:ok, egress_set, meta}
    end
  end

  @doc """
  Returns the current cached egress set if present, or loads/refreshes it.
  """
  @spec current_egress_set(keyword()) ::
          {:ok, egress_set()} | {:error, :egress_scope_unavailable}
  def current_egress_set(opts \\ []) when is_list(opts) do
    case ensure_egress_set(opts) do
      {:ok, egress_set, _meta} -> {:ok, egress_set}
      {:error, _} = err -> err
    end
  end

  @doc """
  Executes `POST /api/v1/egress/status` against the configured Horizon upstream
  for the given egress `addresses` and `upstream_asns`, chunking into batches of
  at most #{@max_scope_entries} entries per list.
  """
  @spec fetch_status([String.t()], [pos_integer()], keyword()) ::
          {:ok,
           %{
             prefixes: MapSet.t(String.t()),
             origin_asns: MapSet.t(pos_integer()),
             covering_by_address: %{
               String.t() => %{prefix: String.t(), origin_asns: [pos_integer()]}
             },
             nodes: [map()]
           }}
          | {:error, term()}
  def fetch_status(addresses, upstream_asns, opts \\ [])
      when is_list(addresses) and is_list(upstream_asns) and is_list(opts) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    ttl_secs = Keyword.get(opts, :ttl_secs, @default_ttl_secs)

    with {:ok, %{base_url: base_url, api_key: api_key}} <- resolve_upstream(opts) do
      url = String.trim_trailing(base_url, "/") <> "/api/v1/egress/status"

      headers = [
        {"authorization", "Bearer #{api_key}"},
        {"accept", "application/json"},
        {"content-type", "application/json"}
      ]

      addr_chunks = chunk_or_empty(Enum.uniq(addresses), @max_scope_entries)
      asn_chunks = chunk_or_empty(Enum.uniq(upstream_asns), @max_scope_entries)
      requests = pair_chunks(addr_chunks, asn_chunks)

      requests
      |> Enum.reduce_while({:ok, empty_parsed()}, fn {chunk_addrs, chunk_asns}, {:ok, acc} ->
        body = %{
          "asns" => chunk_asns,
          "prefixes" => [],
          "addresses" => chunk_addrs
        }

        case perform_post(url, body, headers, opts) do
          {:ok, decoded} ->
            {:cont, {:ok, merge_status_response(acc, decoded, chunk_asns, now, ttl_secs)}}

          {:error, reason} ->
            {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, parsed} -> {:ok, finalize_parsed(parsed, upstream_asns, now, ttl_secs)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Parses a single Horizon `POST /api/v1/egress/status` JSON map into eligible
  prefixes, origin ASNs, covering-by-address map, and `ExternalNodeWrite` maps.
  """
  @spec parse_status_response(map(), [pos_integer()], DateTime.t(), pos_integer()) :: %{
          prefixes: MapSet.t(String.t()),
          origin_asns: MapSet.t(pos_integer()),
          covering_by_address: %{
            String.t() => %{prefix: String.t(), origin_asns: [pos_integer()]}
          },
          nodes: [map()]
        }
  def parse_status_response(
        decoded,
        upstream_asns \\ [],
        now \\ DateTime.utc_now(),
        ttl_secs \\ @default_ttl_secs
      )
      when is_map(decoded) do
    empty_parsed()
    |> merge_status_response(decoded, upstream_asns, now, ttl_secs)
    |> finalize_parsed(upstream_asns, now, ttl_secs)
  end

  @doc "Clears the cached egress set state (primarily for tests)."
  @spec invalidate_cache(atom()) :: :ok
  def invalidate_cache(table \\ @cache_table) do
    if :ets.whereis(table) != :undefined do
      :ets.delete(table, @cache_key)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Resolves and validates the configured Horizon base URL and API key."
  @spec resolve_upstream(keyword()) ::
          {:ok, %{base_url: String.t(), api_key: String.t()}}
          | {:error, :not_configured | :invalid_upstream_url}
  def resolve_upstream(opts \\ []) when is_list(opts) do
    raw =
      case Keyword.get(opts, :upstream_resolver) do
        resolver when is_function(resolver, 0) ->
          resolver.()

        _ ->
          case Application.get_env(:serviceradar_core, :horizon_egress_upstream_resolver) do
            resolver when is_function(resolver, 0) -> resolver.()
            _ -> fetch_configured_upstream()
          end
      end

    case raw do
      {:ok, %{base_url: base_url, api_key: api_key}}
      when is_binary(base_url) and is_binary(api_key) ->
        with {:ok, normalized_base} <- validate_base_url(base_url),
             trimmed_key when is_binary(trimmed_key) <- non_blank(api_key) do
          {:ok, %{base_url: normalized_base, api_key: trimmed_key}}
        else
          nil -> {:error, :not_configured}
          {:error, _} = err -> err
        end

      {:error, reason} ->
        {:error, reason}

      _ ->
        {:error, :not_configured}
    end
  end

  @doc "Validates an HTTPS Horizon base URL against SSRF targets."
  @spec validate_base_url(term()) :: {:ok, String.t()} | {:error, :invalid_upstream_url}
  def validate_base_url(url) when is_binary(url) do
    trimmed = String.trim(url)

    if contains_control_chars?(url) do
      {:error, :invalid_upstream_url}
    else
      case URI.new(trimmed) do
        {:ok,
         %URI{scheme: scheme, host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
             uri}
        when is_binary(scheme) and is_binary(host) and host != "" ->
          with "https" <- String.downcase(scheme),
               :ok <- validate_port(port),
               {:ok, normalized_host} <- validate_host(host) do
            normalized_path = uri.path |> to_string() |> String.trim_trailing("/")

            {:ok,
             URI.to_string(%{uri | scheme: "https", host: normalized_host, path: normalized_path})}
          else
            _ -> {:error, :invalid_upstream_url}
          end

        _ ->
          {:error, :invalid_upstream_url}
      end
    end
  end

  def validate_base_url(_), do: {:error, :invalid_upstream_url}

  defp run_lookup_and_update(
         table,
         cached,
         addresses,
         upstream_asns,
         fp,
         snapshot_gen,
         _now,
         opts
       ) do
    case fetch_status(addresses, upstream_asns, opts) do
      {:ok, parsed} ->
        upstream_set = MapSet.new(upstream_asns)
        eligible_asns = MapSet.union(upstream_set, parsed.origin_asns)

        egress_set = %{
          eligible_asns: eligible_asns,
          eligible_prefixes: parsed.prefixes,
          upstream_asns: upstream_set,
          egress_addresses: addresses,
          has_egress_addresses?: addresses != [],
          covering_by_address: parsed.covering_by_address,
          input_fingerprint: fp,
          lookup_fresh?: true,
          snapshot_generation: snapshot_gen || (cached && cached.snapshot_generation)
        }

        covering_changed? = covering_changed?(cached, egress_set)
        changed? = set_changed?(cached, egress_set) or covering_changed?
        put_cached(table, egress_set)

        {:ok, egress_set,
         %{
           lookup_ran?: true,
           lookup_succeeded?: true,
           changed?: changed?,
           covering_changed?: covering_changed?,
           lookup_nodes: parsed.nodes
         }}

      {:error, reason} ->
        Logger.warning(
          "Horizon egress status lookup failed; keeping last successful result: #{inspect(reason)}"
        )

        preserved = preserve_on_failure(cached, addresses, upstream_asns, fp, snapshot_gen)
        put_cached(table, preserved)

        {:ok, preserved,
         %{
           lookup_ran?: true,
           lookup_succeeded?: false,
           changed?: false,
           covering_changed?: false,
           lookup_nodes: []
         }}
    end
  end

  defp preserve_on_failure(nil, addresses, upstream_asns, fp, snapshot_gen) do
    upstream_set = MapSet.new(upstream_asns)

    %{
      eligible_asns: upstream_set,
      eligible_prefixes: MapSet.new(),
      upstream_asns: upstream_set,
      egress_addresses: addresses,
      has_egress_addresses?: addresses != [],
      covering_by_address: %{},
      input_fingerprint: fp,
      lookup_fresh?: false,
      snapshot_generation: snapshot_gen
    }
  end

  defp preserve_on_failure(cached, addresses, upstream_asns, fp, snapshot_gen) do
    upstream_set = MapSet.new(upstream_asns)

    prior_origin_asns =
      cached.covering_by_address
      |> Map.values()
      |> Enum.flat_map(& &1.origin_asns)
      |> MapSet.new()

    %{
      cached
      | eligible_asns: MapSet.union(upstream_set, prior_origin_asns),
        upstream_asns: upstream_set,
        egress_addresses: addresses,
        has_egress_addresses?: addresses != [],
        input_fingerprint: fp,
        lookup_fresh?: false,
        snapshot_generation: snapshot_gen || cached.snapshot_generation
    }
  end

  defp maybe_write_lookup_nodes(%{lookup_succeeded?: true, lookup_nodes: [_ | _] = nodes}, opts) do
    now = opts |> Keyword.get(:now, DateTime.utc_now()) |> DateTime.truncate(:second)
    ttl_secs = Keyword.get(opts, :ttl_secs, @default_ttl_secs)

    snapshot = %{
      schema_version: 1,
      generated_at: DateTime.to_iso8601(now),
      ttl_secs: ttl_secs,
      discard_when_expired: false,
      nodes: nodes,
      edges: []
    }

    upsert_fun =
      case Keyword.get(opts, :upsert_external_topology) do
        fun when is_function(fun, 2) -> fun
        _ -> &TopologyGraph.upsert_external_topology/2
      end

    case upsert_fun.(snapshot, opts) do
      {:ok, _stats} ->
        :ok

      {:error, reason} ->
        Logger.warning("HorizonEgressLookup failed to write lookup entities: #{inspect(reason)}")
        :ok
    end
  end

  defp maybe_write_lookup_nodes(_meta, _opts), do: :ok

  defp maybe_reconcile_stitch(%{covering_changed?: true}, opts) do
    case Keyword.get(opts, :reconcile_egress_fun) do
      fun when is_function(fun, 0) -> fun.()
      _ -> EgressStitch.maybe_reconcile_all_async()
    end

    :ok
  end

  defp maybe_reconcile_stitch(_meta, _opts), do: :ok

  defp covering_changed?(nil, %{covering_by_address: covering}), do: map_size(covering) > 0

  defp covering_changed?(%{covering_by_address: prev}, %{covering_by_address: next}),
    do: prev != next

  defp set_changed?(nil, _next), do: true

  defp set_changed?(prev, next) do
    prev.eligible_asns != next.eligible_asns or
      prev.eligible_prefixes != next.eligible_prefixes or
      prev.input_fingerprint != next.input_fingerprint
  end

  defp load_scope(opts) do
    case Keyword.fetch(opts, :egress_scope) do
      {:ok, %{} = scope} ->
        {:ok, EgressScope.normalize(scope)}

      :error ->
        EgressScope.load(Keyword.take(opts, [:scope_loader]))
    end
  end

  defp perform_post(url, body, headers, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)

    response =
      case Keyword.get(opts, :http_post) do
        fun when is_function(fun, 4) ->
          fun.(url, body, headers, receive_timeout: timeout_ms)

        _ ->
          EgressClient.request_json(:post, url, body,
            headers: headers,
            receive_timeout: timeout_ms,
            redirect: false
          )
      end

    case response do
      {:ok, %{status: status, body: resp_body}} when status in 200..299 ->
        decode_response_body(resp_body)

      {:ok, %{status: status}} when status in [404, 405, 501] ->
        {:error, :endpoint_unavailable}

      {:ok, %{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp decode_response_body(body) when is_map(body), do: {:ok, body}

  defp decode_response_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} when is_map(decoded) -> {:ok, decoded}
      {:ok, _other} -> {:error, :invalid_response}
      {:error, _} -> {:error, :invalid_json}
    end
  end

  defp decode_response_body(_), do: {:error, :invalid_response}

  defp empty_parsed do
    %{
      prefixes: MapSet.new(),
      origin_asns: MapSet.new(),
      covering_by_address: %{},
      prefix_nodes: %{},
      asn_nodes: %{}
    }
  end

  defp merge_status_response(acc, decoded, requested_asns, now, ttl_secs) do
    now_dt = DateTime.truncate(now, :second)
    last_seen = DateTime.to_iso8601(now_dt)
    expires_at = now_dt |> DateTime.shift(second: ttl_secs) |> DateTime.to_iso8601()

    acc =
      Enum.reduce(requested_asns, acc, fn asn, state ->
        upsert_asn_node(state, asn, %{}, last_seen, expires_at)
      end)

    acc =
      decoded
      |> field(:asns, [])
      |> List.wrap()
      |> Enum.reduce(acc, fn entry, state ->
        case parse_pos_int(field(entry, :asn)) do
          nil ->
            state

          asn ->
            outages = entry |> field(:outages, []) |> List.wrap()
            outage_state = derive_outage_state(outages, field(entry, :outage_state))

            attrs = %{
              label:
                non_blank(
                  field(entry, :as_name) || field(entry, :org_name) || field(entry, :label)
                ),
              country_code: non_blank(field(entry, :country_code)),
              outage_state: outage_state
            }

            upsert_asn_node(state, asn, attrs, last_seen, expires_at)
        end
      end)

    acc =
      decoded
      |> field(:prefixes, [])
      |> List.wrap()
      |> Enum.reduce(acc, fn pfx_entry, state ->
        merge_prefix_status(state, pfx_entry, [], last_seen, expires_at, false)
      end)

    decoded
    |> field(:addresses, [])
    |> List.wrap()
    |> Enum.reduce(acc, fn addr_entry, state ->
      status = addr_entry |> field(:status) |> to_string() |> String.trim() |> String.downcase()
      address = non_blank(field(addr_entry, :address))
      covering = field(addr_entry, :covering_prefix)
      origin_entries = addr_entry |> field(:origin_asns, []) |> List.wrap()

      if status == "covered" and is_binary(address) and is_map(covering) do
        {state, origin_asns} =
          Enum.reduce(origin_entries, {state, []}, fn origin_entry, {st, asns_acc} ->
            case parse_pos_int(field(origin_entry, :asn)) do
              nil ->
                {st, asns_acc}

              asn ->
                attrs = %{
                  label:
                    non_blank(field(origin_entry, :as_name) || field(origin_entry, :org_name)),
                  country_code: non_blank(field(origin_entry, :country_code))
                }

                st =
                  st
                  |> Map.update!(:origin_asns, &MapSet.put(&1, asn))
                  |> upsert_asn_node(asn, attrs, last_seen, expires_at)

                {st, [asn | asns_acc]}
            end
          end)

        rpki_origins = extract_rpki_origin_asns(covering)

        all_origins =
          (origin_asns ++ rpki_origins)
          |> Enum.uniq()
          |> Enum.sort()

        state =
          Enum.reduce(all_origins, state, fn asn, st ->
            st
            |> Map.update!(:origin_asns, &MapSet.put(&1, asn))
            |> upsert_asn_node(asn, %{}, last_seen, expires_at)
          end)

        case non_blank(field(covering, :prefix)) do
          nil ->
            state

          cidr ->
            state
            |> Map.update!(:prefixes, &MapSet.put(&1, cidr))
            |> Map.update!(:covering_by_address, fn map ->
              Map.put(map, address, %{prefix: cidr, origin_asns: all_origins})
            end)
            |> merge_prefix_status(covering, all_origins, last_seen, expires_at, true)
        end
      else
        state
      end
    end)
  end

  defp merge_prefix_status(state, pfx_entry, origin_asns, last_seen, expires_at, add_to_eligible?)
       when is_map(pfx_entry) do
    case non_blank(field(pfx_entry, :prefix)) do
      nil ->
        state

      cidr ->
        {rpki_state, max_length} = extract_rpki_summary(pfx_entry)
        rtbh_active = bool_or_nil(field(pfx_entry, :rtbh_active))

        primary_origin =
          List.first(origin_asns) || List.first(extract_rpki_origin_asns(pfx_entry))

        node = %{
          id: cidr,
          kind: "Prefix",
          asn: primary_origin,
          label: nil,
          region: nil,
          ip: nil,
          rpki_state: rpki_state,
          rtbh_active: rtbh_active,
          max_length: max_length,
          irr_status: nil,
          metro: nil,
          iata: nil,
          country_code: nil,
          outage_state: nil,
          port_speed_mbps: nil,
          last_seen: last_seen,
          expires_at: expires_at
        }

        state =
          if add_to_eligible? do
            Map.update!(state, :prefixes, &MapSet.put(&1, cidr))
          else
            state
          end

        Map.update!(state, :prefix_nodes, fn nodes ->
          Map.update(nodes, cidr, node, &merge_non_nil(&1, node))
        end)
    end
  end

  defp merge_prefix_status(state, _entry, _origins, _last_seen, _expires_at, _add?), do: state

  defp upsert_asn_node(state, asn, attrs, last_seen, expires_at) do
    id = "asn:#{asn}"

    node = %{
      id: id,
      kind: "ASN",
      asn: asn,
      label: Map.get(attrs, :label),
      region: nil,
      ip: nil,
      rpki_state: nil,
      rtbh_active: nil,
      max_length: nil,
      irr_status: nil,
      metro: nil,
      iata: nil,
      country_code: Map.get(attrs, :country_code),
      outage_state: Map.get(attrs, :outage_state),
      port_speed_mbps: nil,
      last_seen: last_seen,
      expires_at: expires_at
    }

    Map.update!(state, :asn_nodes, fn nodes ->
      Map.update(nodes, id, node, &merge_non_nil(&1, node))
    end)
  end

  defp finalize_parsed(parsed, upstream_asns, now, ttl_secs) do
    now_dt = DateTime.truncate(now, :second)
    last_seen = DateTime.to_iso8601(now_dt)
    expires_at = now_dt |> DateTime.shift(second: ttl_secs) |> DateTime.to_iso8601()

    eligible_asns = MapSet.union(MapSet.new(upstream_asns), parsed.origin_asns)

    asn_nodes =
      eligible_asns
      |> Enum.sort()
      |> Enum.map(fn asn ->
        id = "asn:#{asn}"

        case Map.get(parsed.asn_nodes, id) do
          nil ->
            %{
              id: id,
              kind: "ASN",
              asn: asn,
              label: "AS#{asn}",
              region: nil,
              ip: nil,
              rpki_state: nil,
              rtbh_active: nil,
              max_length: nil,
              irr_status: nil,
              metro: nil,
              iata: nil,
              country_code: nil,
              outage_state: nil,
              port_speed_mbps: nil,
              last_seen: last_seen,
              expires_at: expires_at
            }

          node ->
            %{node | label: node.label || "AS#{asn}"}
        end
      end)

    prefix_nodes =
      parsed.prefixes
      |> Enum.sort()
      |> Enum.map(&Map.get(parsed.prefix_nodes, &1))
      |> Enum.reject(&is_nil/1)

    %{
      prefixes: parsed.prefixes,
      origin_asns: parsed.origin_asns,
      covering_by_address: parsed.covering_by_address,
      nodes: prefix_nodes ++ asn_nodes
    }
  end

  defp extract_rpki_origin_asns(pfx_entry) do
    case field(pfx_entry, :rpki) do
      rpki when is_map(rpki) ->
        rpki
        |> field(:origins, [])
        |> List.wrap()
        |> Enum.map(&parse_pos_int(field(&1, :origin_asn)))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      _ ->
        []
    end
  end

  defp extract_rpki_summary(pfx_entry) do
    case field(pfx_entry, :rpki) do
      rpki when is_map(rpki) ->
        origins = rpki |> field(:origins, []) |> List.wrap()

        statuses =
          origins
          |> Enum.map(&normalize_rpki_status(field(&1, :status)))
          |> Enum.reject(&is_nil/1)

        rpki_state =
          cond do
            "invalid" in statuses -> "invalid"
            "valid" in statuses -> "valid"
            "stale" in statuses -> "stale"
            "not_found" in statuses -> "not_found"
            true -> normalize_rpki_status(field(rpki, :status))
          end

        max_length =
          origins
          |> Enum.map(&parse_pos_int(field(&1, :max_length)))
          |> Enum.reject(&is_nil/1)
          |> List.first()

        {rpki_state, max_length}

      _ ->
        {normalize_rpki_status(field(pfx_entry, :rpki_state) || field(pfx_entry, :rpki_status)),
         parse_pos_int(field(pfx_entry, :max_length))}
    end
  end

  defp normalize_rpki_status(val) when is_binary(val) do
    case val |> String.trim() |> String.downcase() do
      "" -> nil
      "evaluated" -> nil
      "not_observed" -> nil
      "source_unavailable" -> nil
      other -> other
    end
  end

  defp normalize_rpki_status(_), do: nil

  defp derive_outage_state(outages, explicit_state) do
    explicit = ExternalProjection.normalize_outage_state_value(explicit_state)

    cond do
      is_binary(explicit) ->
        explicit

      Enum.any?(outages, &active_outage_entry?/1) ->
        "confirmed_outage"

      true ->
        "up"
    end
  end

  defp active_outage_entry?(entry) when is_map(entry) do
    status = field(entry, :status) || field(entry, :outage_state) || field(entry, :state)

    case status do
      nil ->
        # Horizon returns active outages in `asns[].outages` unless explicitly resolved.
        is_nil(field(entry, :resolved_at)) and is_nil(field(entry, :ended_at))

      val ->
        ExternalProjection.normalize_outage_state_value(val) == "confirmed_outage"
    end
  end

  defp active_outage_entry?(_), do: false

  defp chunk_or_empty([], _size), do: [[]]
  defp chunk_or_empty(list, size), do: Enum.chunk_every(list, size)

  defp pair_chunks(addr_chunks, asn_chunks) do
    max_len = max(length(addr_chunks), length(asn_chunks))

    for_result =
      for i <- 0..(max_len - 1) do
        {Enum.at(addr_chunks, i, []), Enum.at(asn_chunks, i, [])}
      end

    Enum.reject(for_result, fn {addrs, asns} -> addrs == [] and asns == [] end)
  end

  defp fetch_configured_upstream do
    resolve_from_horizon_settings() ||
      resolve_from_plugin_assignment() ||
      resolve_from_config_or_env() ||
      {:error, :not_configured}
  end

  defp resolve_from_horizon_settings do
    actor = SystemActor.system(:horizon_egress_lookup)

    case HorizonSettings.get_settings(actor: actor) do
      {:ok, %HorizonSettings{enabled: true} = settings} ->
        base_url = non_blank(settings.api_base_url)
        api_key = resolve_settings_api_key(settings)

        if base_url && api_key do
          {:ok, %{base_url: base_url, api_key: api_key}}
        end

      _ ->
        nil
    end
  rescue
    error ->
      Logger.debug("HorizonEgressLookup settings lookup skipped: #{inspect(error.__struct__)}")
      nil
  end

  defp resolve_settings_api_key(%HorizonSettings{} = settings) do
    non_blank(settings.watchlist_api_key) ||
      resolve_credential_secret(settings.watchlist_api_key_secret_id) ||
      non_blank(settings.api_key) ||
      resolve_credential_secret(settings.api_key_secret_id)
  end

  defp resolve_credential_secret(secret_id) when is_binary(secret_id) and secret_id != "" do
    case SecretBroker.resolve_network_credential_secret(secret_id,
           actor: SystemActor.system(:horizon_egress_lookup_secret),
           resolution_location: :control_plane
         ) do
      {:ok, %{value: value}} -> non_blank(value)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp resolve_credential_secret(_), do: nil

  defp resolve_from_plugin_assignment do
    actor = SystemActor.system(:horizon_egress_lookup)

    query =
      PluginPackage
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(plugin_id == @horizon_plugin_id)

    with {:ok, packages} when packages != [] <- Ash.read(query, actor: actor),
         package_ids = Enum.map(packages, & &1.id),
         assignments_query =
           PluginAssignment
           |> Ash.Query.for_read(:read)
           |> Ash.Query.filter(enabled == true and plugin_package_id in ^package_ids),
         {:ok, assignments} <- Ash.read(assignments_query, actor: actor) do
      Enum.find_value(assignments, &extract_assignment_config(&1, actor))
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp extract_assignment_config(assignment, actor) do
    params = assignment.params || %{}
    base_url = non_blank(params["api_base_url"] || params["base_url"] || params["horizon_url"])

    if base_url do
      case resolve_assignment_api_key(params, actor) do
        api_key when is_binary(api_key) -> {:ok, %{base_url: base_url, api_key: api_key}}
        _ -> nil
      end
    end
  end

  defp resolve_assignment_api_key(params, actor) do
    case SecretRefs.resolve_runtime_params(params, @horizon_secret_schema, actor: actor) do
      {:ok, resolved} ->
        non_blank(
          resolved["watchlist_api_key_secret_ref"] ||
            resolved["api_key_secret_ref"] ||
            resolved["watchlist_api_key"] ||
            resolved["api_key"]
        )

      _ ->
        non_blank(params["watchlist_api_key"] || params["api_key"])
    end
  end

  defp resolve_from_config_or_env do
    cfg =
      Application.get_env(:serviceradar_core, :horizon_egress_lookup, []) ++
        Application.get_env(:serviceradar_web_ng, :horizon_proxy, [])

    base_url =
      non_blank(Keyword.get(cfg, :base_url)) ||
        non_blank(System.get_env("SERVICERADAR_HORIZON_API_URL"))

    api_key =
      non_blank(Keyword.get(cfg, :api_key)) ||
        non_blank(System.get_env("SERVICERADAR_HORIZON_API_KEY"))

    if base_url && api_key do
      {:ok, %{base_url: base_url, api_key: api_key}}
    end
  end

  defp validate_port(nil), do: :ok
  defp validate_port(port) when is_integer(port) and port in 1..65_535, do: :ok
  defp validate_port(_), do: {:error, :invalid_upstream_url}

  defp validate_host(host) do
    normalized = host |> String.trim() |> String.downcase() |> String.trim_trailing(".")

    cond do
      normalized == "" or MapSet.member?(@forbidden_hosts, normalized) ->
        {:error, :invalid_upstream_url}

      String.ends_with?(normalized, ".localhost") or String.ends_with?(normalized, ".local") ->
        {:error, :invalid_upstream_url}

      true ->
        case :inet.parse_address(String.to_charlist(normalized)) do
          {:ok, ip} ->
            if forbidden_ip?(ip), do: {:error, :invalid_upstream_url}, else: {:ok, normalized}

          {:error, _} ->
            validate_hostname(normalized)
        end
    end
  end

  defp validate_hostname(host) do
    if String.match?(
         host,
         ~r/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$/
       ) do
      {:ok, host}
    else
      {:error, :invalid_upstream_url}
    end
  end

  defp forbidden_ip?({_, _, _, _} = ip) do
    Enum.any?(@forbidden_ipv4_cidrs, fn {base, bits} ->
      NetworkAddressPolicy.cidr_contains?(ip, "#{:inet.ntoa(base)}/#{bits}")
    end)
  end

  defp forbidden_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp forbidden_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: true
  defp forbidden_ip?({0, 0, 0, 0, 0, 0, high, low}), do: embedded_ipv4_forbidden?(high, low)
  defp forbidden_ip?({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: embedded_ipv4_forbidden?(high, low)
  defp forbidden_ip?({0, 0, 0, 0, 0xFFFF, 0, high, low}), do: embedded_ipv4_forbidden?(high, low)

  defp forbidden_ip?({0x0064, 0xFF9B, 0, 0, 0, 0, high, low}),
    do: embedded_ipv4_forbidden?(high, low)

  defp forbidden_ip?({0x2002, high, low, _, _, _, _, _}), do: embedded_ipv4_forbidden?(high, low)
  defp forbidden_ip?({w1, _, _, _, _, _, _, _}) when (w1 &&& 0xFFC0) == 0xFE80, do: true
  defp forbidden_ip?({w1, _, _, _, _, _, _, _}) when (w1 &&& 0xFF00) == 0xFF00, do: true
  defp forbidden_ip?({_, _, _, _, _, _, _, _}), do: false
  defp forbidden_ip?(_), do: true

  defp embedded_ipv4_forbidden?(high, low) do
    forbidden_ip?({high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF})
  end

  defp contains_control_chars?(str) when is_binary(str) do
    String.match?(str, ~r/[\x00-\x1f\x7f]/)
  end

  defp get_cached(table) do
    case :ets.whereis(table) do
      :undefined ->
        nil

      tid ->
        case :ets.lookup(tid, @cache_key) do
          [{@cache_key, state}] -> state
          _ -> nil
        end
    end
  rescue
    ArgumentError -> nil
  end

  defp put_cached(table, state) do
    tid = ensure_cache_table(table)
    :ets.insert(tid, {@cache_key, state})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp ensure_cache_table(table) do
    case :ets.whereis(table) do
      :undefined ->
        :ets.new(table, [:set, :public, :named_table, read_concurrency: true])

      tid ->
        tid
    end
  rescue
    ArgumentError -> :ets.whereis(table)
  end

  defp merge_non_nil(earlier, later) do
    Map.merge(earlier, later, fn _k, old, new -> if(is_nil(new), do: old, else: new) end)
  end

  defp field(map, key, default \\ nil) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key), default)
    end
  end

  defp non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp non_blank(_), do: nil

  defp parse_pos_int(val) when is_integer(val) and val > 0, do: val

  defp parse_pos_int(val) when is_binary(val) do
    case Integer.parse(String.trim(val)) do
      {n, ""} when n > 0 -> n
      _ -> nil
    end
  end

  defp parse_pos_int(_), do: nil

  defp bool_or_nil(val) when is_boolean(val), do: val
  defp bool_or_nil(_), do: nil
end
