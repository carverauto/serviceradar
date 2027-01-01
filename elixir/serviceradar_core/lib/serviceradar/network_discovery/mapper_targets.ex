defmodule ServiceRadar.NetworkDiscovery.MapperTargets do
  @moduledoc """
  Resolves mapper seeds for preview and dispatch. The query selects inventory
  identities. Only the current primary address of a linked device can become
  a seed, regardless of the address reported by the agent or the query.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.DeviceHostnameRdns
  alias ServiceRadar.NetworkDiscovery.MapperJob
  alias ServiceRadar.Plugins.SRQLInputResolver
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLQuery
  alias ServiceRadar.SRQLTargetQuery
  alias ServiceRadarSRQL.Native

  require Ash.Query

  @run_fields [
    :id,
    :name,
    :agent_id,
    :partition,
    :interval,
    :discovery_mode,
    :discovery_type,
    :concurrency,
    :timeout,
    :retries,
    :options,
    :snmp_credential_secret_id
  ]
  @controller_fields [
    :id,
    :name,
    :base_url,
    :username,
    :insecure_skip_verify,
    :credential_secret_id,
    :updated_at
  ]
  @run_relationships [:seeds, :unifi_controllers, :mikrotik_controllers]
  # The gateway turns a larger command result into a failure.
  @max_result_bytes 64 * 1024
  @max_go_duration 9_223_372_036_854_775_807
  @go_units %{
    "ns" => 1,
    "us" => 1_000,
    "\u00B5s" => 1_000,
    "\u03BCs" => 1_000,
    "ms" => 1_000_000,
    "s" => 1_000_000_000,
    "m" => 60_000_000_000,
    "h" => 3_600_000_000_000
  }
  @too_large "The seed list exceeds the command size limit. Narrow the SRQL filters or split this job."
  @query_error "Could not read the complete SRQL selection. Check the query and retry."
  @lookup_error "Could not verify all selected devices. Check inventory access and retry."
  @unsupported "Use one in:devices or in:agents query to select discovery targets."

  def query(job), do: option(job, :seed_query)

  defp option(%{options: options}, key) when is_map(options) do
    Map.get(options, Atom.to_string(key), options[key])
  end

  defp option(_, _), do: nil

  def dynamic?(job) do
    case query(job) do
      nil -> false
      text when is_binary(text) -> String.trim(text) != ""
      _ -> true
    end
  end

  @doc "Verify that a selection still belongs to the job being compiled for a collector."
  def current?(job, selection) do
    job.enabled and dynamic?(job) and snapshot(job) == selection.job
  end

  @doc "The saved settings that decide when a job runs and what a run uses."
  def settings(job), do: Map.take(job, [:enabled | @run_fields])

  @doc "Read the selected job again and verify that the selection still belongs to it."
  def recheck(%{job: %{id: id}} = selection) do
    actor = SystemActor.system(:mapper_selection_recheck)

    case Ash.get(MapperJob, id, actor: actor, load: @run_relationships, not_found_error?: false) do
      {:ok, nil} ->
        {:error, :mapper_job_changed}

      {:ok, job} ->
        if current?(job, selection), do: :ok, else: {:error, :mapper_job_changed}

      {:error, _} = error ->
        error
    end
  end

  @doc """
  Check that the collector can report a query-driven run. It returns the seeds
  with the job and discovery identifiers in one result.
  """
  def check_run_size(job, seeds) do
    result = %{
      discovery_id: Ash.UUIDv7.generate(),
      job_id: job.id || Ash.UUIDv7.generate(),
      job_name: job.name || "",
      seeds: seeds
    }

    if dynamic?(job) and collector_json_size(result) > @max_result_bytes,
      do: {:error, @too_large},
      else: :ok
  end

  # Go escapes these characters in JSON strings and Jason does not.
  defp collector_json_size(value) do
    json = Jason.encode!(value)
    byte_size(Regex.replace(~r/[<>&\x{2028}\x{2029}]/u, json, fn _ -> "\\u0000" end))
  end

  defp snapshot(job) do
    job
    |> Map.take(@run_fields)
    |> Map.merge(controllers(job))
    |> Map.merge(%{query: query(job), manual: manual_seeds(job)})
  end

  @doc "The non-secret revisions of both controller types from a job that has them loaded."
  def controllers(job) do
    %{
      unifi: controller_revisions(job.unifi_controllers),
      mikrotik: controller_revisions(job.mikrotik_controllers)
    }
  end

  defp controller_revisions(controllers) do
    controllers |> Enum.sort_by(& &1.id) |> Enum.map(&Map.take(&1, @controller_fields))
  end

  @doc """
  The operator's entries from a job with loaded seeds, in the submitted order.
  Entries saved without an order follow, oldest first.
  """
  def manual_seeds(%{seeds: seeds} = job) when is_list(seeds) do
    positions = job |> option(:seed_order) |> seed_positions()

    seeds
    |> Enum.sort_by(fn seed ->
      position = Map.get(positions, seed.seed, map_size(positions))
      {position, DateTime.to_unix(seed.inserted_at, :microsecond), seed.id}
    end)
    |> Enum.map(& &1.seed)
  end

  defp seed_positions(order) when is_binary(order) do
    order |> String.split("\n") |> Enum.uniq() |> Enum.with_index() |> Map.new()
  end

  defp seed_positions(_), do: %{}

  @doc "Record the submitted order next to the seed rows, which carry none."
  def put_seed_order(options, seeds) do
    options = Map.drop(options, ["seed_order", :seed_order])

    if match?([_, _ | _], seeds),
      do: Map.put(options, "seed_order", Enum.join(seeds, "\n")),
      else: options
  end

  @doc "The job options meant for the collector, without the ones core evaluates."
  def collector_options(job) do
    Map.drop(job.options || %{}, ["seed_query", :seed_query, "seed_order", :seed_order])
  end

  @doc "Whether the collector can start from this entry. It does not resolve hostnames."
  def collector_seed?(seed) do
    case String.split(seed, "/", parts: 2) do
      [address] -> DeviceLookup.canonical_ip(address) != nil
      [address, bits] -> DeviceLookup.canonical_ip(address) != nil and prefix?(address, bits)
    end
  end

  defp prefix?(address, bits) do
    max = if String.contains?(address, ":"), do: 128, else: 32
    bits =~ ~r/\A\d{1,3}\z/ and String.to_integer(bits) <= max
  end

  @doc "Parse an interval that core can schedule, a positive number of whole seconds."
  def interval_seconds(text) do
    case duration_ns(text) do
      {:ok, ns} when ns > 0 and rem(ns, 1_000_000_000) == 0 -> {:ok, div(ns, 1_000_000_000)}
      _ -> :error
    end
  end

  @doc "Parse a duration as the collector does, with Go's `time.ParseDuration` syntax."
  def duration_ns("-" <> text), do: with({:ok, ns} <- unsigned_ns(text), do: {:ok, -ns})
  def duration_ns("+" <> text), do: unsigned_ns(text)
  def duration_ns(text) when is_binary(text), do: unsigned_ns(text)
  def duration_ns(_), do: :error

  defp unsigned_ns("0"), do: {:ok, 0}

  defp unsigned_ns(text) do
    token = ~r/\G(?=\.?[0-9])([0-9]*)(?:\.([0-9]*))?(ns|us|\x{B5}s|\x{3BC}s|ms|s|m|h)/u
    tokens = Regex.scan(token, text)
    total = tokens |> Enum.map(&token_ns/1) |> Enum.sum()

    if tokens != [] and Enum.map_join(tokens, &hd/1) == text and total <= @max_go_duration,
      do: {:ok, total},
      else: :error
  end

  defp token_ns([_, whole, fraction, unit]) do
    unit_ns = @go_units[unit]
    scale = Integer.pow(10, byte_size(fraction))
    digits(whole) * unit_ns + div(digits(fraction) * unit_ns, scale)
  end

  defp digits(""), do: 0
  defp digits(text), do: String.to_integer(text)

  def put_query(options, text) do
    stripped = Map.drop(options || %{}, ["seed_query", :seed_query])

    case normalize(text) do
      {:ok, nil} -> {:ok, stripped}
      {:ok, query} -> {:ok, Map.put(stripped, "seed_query", query)}
      {:error, _} = error -> error
    end
  end

  defp normalize(nil), do: {:ok, nil}
  defp normalize(text) when is_binary(text), do: validate(String.trim(text))
  defp normalize(_), do: {:error, @unsupported}

  defp validate(""), do: {:ok, nil}

  defp validate(text) do
    with {:ok, query} <- SRQLTargetQuery.validate(text),
         entity when entity in ["devices", "agents"] <- SRQLAst.entity(query),
         true <- single_entity?(query),
         {:ok, %{"entity" => ^entity}} <- SRQLAst.parse(query),
         :ok <- check_filters(query) do
      {:ok, query}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, @unsupported}
    end
  end

  # The parser keeps only the last in: token, so its AST cannot show a repeat.
  defp single_entity?(query) do
    query
    |> DeviceHostnameRdns.srql_tokens()
    |> Enum.count(fn token ->
      token |> String.split(":", parts: 2) |> hd() |> String.trim() |> String.downcase() == "in"
    end) == 1
  end

  # Parsing checks syntax. Translation also validates the fields for this
  # entity without executing a query or reading any inventory rows.
  defp check_filters(query) do
    case Native.translate(SRQLQuery.page_by_uid(query), 1, nil, nil, nil) do
      {:ok, _} ->
        :ok

      {:error, "invalid request: " <> reason} ->
        {:error, "Check the SRQL filters. " <> reason}

      {:error, _} ->
        {:error, "Could not validate the SRQL filters. Check the field names and values."}
    end
  end

  def for_job(job, opts) do
    actor = Keyword.fetch!(opts, :actor)

    case Ash.load(job, @run_relationships, actor: actor, reuse_values?: false) do
      {:ok, loaded} ->
        with {:ok, result} <- resolve_run(job, manual_seeds(loaded), job.partition, opts) do
          {:ok, Map.put(result, :job, snapshot(loaded))}
        end

      {:error, _} ->
        {:error, "Could not read this job's manual seeds and controllers. Retry the run."}
    end
  end

  @doc "Resolve a job's seeds and check that a collector can run and report them."
  def resolve_run(job, manual, partition, opts) do
    with {:ok, result} <- resolve(query(job), manual, partition, opts),
         :ok <- check_run_size(job, result.seeds) do
      {:ok, result}
    end
  end

  @doc "Combine a job's manual seeds with the devices its query selected."
  def run_seeds(job, manual, devices) do
    seeds = manual |> distinct() |> add_addresses(devices)
    with :ok <- check_run_size(job, seeds), do: {:ok, seeds}
  end

  @doc "Evaluate unsaved inputs without persisting or starting a job."
  def resolve(text, manual, partition, opts) do
    with {:ok, query} <- normalize(text),
         {:ok, selection} <- collect(query, partition, opts) do
      combine(manual, selection)
    end
  end

  defp collect(nil, _partition, _opts), do: {:ok, empty()}

  defp collect(query, partition, opts) do
    entity = SRQLAst.entity(query)
    descriptor = %{name: "mapper_seed_query", entity: entity, query: query}
    actor = Keyword.fetch!(opts, :actor)

    case SRQLInputResolver.reduce_pages(
           descriptor,
           empty(),
           fn rows, acc -> collect_page(rows, entity, partition, actor, acc) end
         ) do
      {:ok, {:error, _} = error} -> error
      {:ok, selection} -> exclude_shared_addresses(selection, partition, actor)
      {:error, _} -> {:error, @query_error}
    end
  rescue
    _ -> {:error, @query_error}
  end

  defp exclude_shared_addresses(selection, partition, actor) do
    ips = for {_, {_, ip, _}} <- selection.addresses, is_binary(ip), do: ip

    case DeviceLookup.batch_unambiguous_holders(ips, partition, actor) do
      {:ok, holders} ->
        addresses =
          Map.new(selection.addresses, fn {key, {uid, ip, count}} ->
            if is_binary(ip) and holders[ip] == uid,
              do: {key, {uid, ip, count}},
              else: {key, {:ambiguous, nil, count}}
          end)

        {:ok, %{selection | addresses: addresses}}

      {:error, _} ->
        {:error, @lookup_error}
    end
  end

  defp empty, do: %{matched: 0, skipped: %{}, addresses: %{}}

  defp collect_page(rows, entity, partition, actor, acc) do
    ids = Enum.map(rows, & &1["uid"])
    links = links(entity, ids, actor)
    devices = devices(links, actor)
    page = %{devices: devices, partition: partition, cidrs: known_cidrs(devices, partition)}
    acc = %{acc | matched: acc.matched + length(rows)}
    {:cont, Enum.reduce(links, acc, &add_link(&1, page, &2))}
  rescue
    _ -> {:halt, {:error, @lookup_error}}
  end

  defp links("devices", ids, _actor), do: ids

  defp links("agents", ids, actor) do
    valid_ids = Enum.filter(ids, &is_binary/1)

    agents =
      Agent
      |> Ash.Query.filter(uid in ^valid_ids)
      |> Ash.Query.select([:uid, :device_uid, :status, :superseded_by])
      |> Page.stream!(actor: actor)
      |> Map.new(&{&1.uid, &1})

    Enum.map(ids, fn id ->
      case agents[id] do
        nil -> :missing_agent
        %{status: :superseded} -> :superseded
        %{superseded_by: replacement} when not is_nil(replacement) -> :superseded
        %{device_uid: uid} when uid in [nil, ""] -> :unlinked
        %{device_uid: uid} -> uid
      end
    end)
  end

  defp devices(links, actor) do
    ids = links |> Enum.filter(&is_binary/1) |> Enum.uniq()

    Device
    |> Ash.Query.for_read(:read, %{}, actor: actor)
    |> Ash.Query.filter(uid in ^ids)
    |> Ash.Query.select([:uid, :partition, :ip, :is_active])
    |> Page.stream!(actor: actor)
    |> Map.new(&{&1.uid, &1})
  end

  defp known_cidrs(devices, partition) do
    eligible =
      for {uid, %{partition: ^partition, is_active: true, ip: ip}} <- devices,
          usable?(ip, []),
          do: uid

    AliasPolicy.known_cidrs_by_device_ids!(eligible)
  end

  defp add_link(reason, _page, acc) when reason in [:unlinked, :superseded, :missing_agent],
    do: skip(acc, reason)

  defp add_link(uid, page, acc) do
    case page.devices[uid] do
      nil -> skip(acc, :missing_device)
      %{partition: partition} when partition != page.partition -> skip(acc, :other_partition)
      %{is_active: false} -> skip(acc, :inactive_device)
      %{ip: ip} -> add_address(ip, uid, page.cidrs[uid] || [], acc)
    end
  end

  defp add_address(ip, uid, cidrs, acc) do
    if usable?(ip, cidrs), do: remember(acc, ip, uid), else: skip(acc, :unusable_ip)
  end

  defp remember(acc, ip, uid) do
    key = address_key(ip)

    case acc.addresses[key] do
      nil ->
        %{acc | addresses: Map.put(acc.addresses, key, {uid, ip, 1})}

      {^uid, _, count} ->
        %{acc | addresses: Map.put(acc.addresses, key, {uid, ip, count + 1})}

      {_, _, count} ->
        %{acc | addresses: Map.put(acc.addresses, key, {:ambiguous, nil, count + 1})}
    end
  end

  defp skip(acc, reason, count \\ 1) do
    %{acc | skipped: Map.update(acc.skipped, reason, count, &(&1 + count))}
  end

  defp usable?(ip, cidrs) do
    AliasPolicy.valid_alias_ip?(ip, cidrs) and unicast?(DeviceLookup.canonical_ip(ip))
  end

  defp unicast?(nil), do: false

  defp unicast?(canonical) do
    case :inet.parse_strict_address(String.to_charlist(canonical)) do
      {:ok, {first, _, _, _}} -> first in 1..223
      {:ok, address} -> elem(address, 0) < 0xFF00
    end
  end

  defp address_key(text), do: DeviceLookup.canonical_ip(text) || text

  defp combine(manual, selection) do
    manual = present(manual)
    unique = distinct(manual)

    devices =
      for {_, {uid, ip, _}} <- selection.addresses, uid != :ambiguous, do: %{uid: uid, ip: ip}

    seeds = add_addresses(unique, devices)

    {selected, skipped} =
      Enum.reduce(selection.addresses, {0, selection}, fn
        {_, {:ambiguous, _, count}}, {selected, acc} ->
          {selected, skip(acc, :ambiguous_ip, count)}

        {_, {_, _, count}}, {selected, acc} ->
          {selected + count, acc}
      end)

    {:ok,
     %{
       seeds: seeds,
       devices: devices,
       matched: selection.matched,
       manual: length(unique),
       duplicates: length(manual) + selected - length(seeds),
       skipped: skipped.skipped
     }}
  end

  defp present(manual) do
    manual |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp distinct(manual), do: manual |> present() |> Enum.uniq_by(&address_key/1)

  defp add_addresses(unique, devices) do
    keys = MapSet.new(unique, &address_key/1)
    unique ++ Enum.sort(for %{ip: ip} <- devices, address_key(ip) not in keys, do: ip)
  end
end
