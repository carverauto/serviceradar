defmodule ServiceRadar.NetworkDiscovery.MapperTargets do
  @moduledoc """
  Resolves mapper seeds for preview and dispatch. The query selects inventory
  identities. Only the current primary address of a linked device can become
  a seed, regardless of the address reported by the agent or the query.
  """

  alias ServiceRadar.Ash.Page
  alias ServiceRadar.Identity.AliasPolicy
  alias ServiceRadar.Identity.DeviceLookup
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Plugins.SRQLInputResolver
  alias ServiceRadar.SRQLAst
  alias ServiceRadar.SRQLQuery
  alias ServiceRadar.SRQLTargetQuery
  alias ServiceRadarSRQL.Native

  require Ash.Query

  @max_seed_bytes 1_000_000
  @too_large "The seed list exceeds the command size limit. Narrow the SRQL filters or split this job."
  @query_error "Could not read the complete SRQL selection. Check the query and retry."
  @lookup_error "Could not verify all selected devices. Check inventory access and retry."
  @unsupported "Use one in:devices or in:agents query to select discovery targets."

  def query(%{options: options}) when is_map(options) do
    Map.get(options, "seed_query", options[:seed_query])
  end

  def query(_), do: nil

  def dynamic?(job) do
    case query(job) do
      nil -> false
      text when is_binary(text) -> String.trim(text) != ""
      _ -> true
    end
  end

  @doc "Verify that a selection still belongs to the job being compiled for a collector."
  def current?(job, selection) do
    job.enabled and job.id == selection.job_id and dynamic?(job) and
      job.name == selection.name and job.agent_id == selection.agent_id and
      job.partition == selection.partition and query(job) == selection.query
  end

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
         {:ok, %{"entity" => ^entity}} <- SRQLAst.parse(query),
         :ok <- check_filters(query) do
      {:ok, query}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, @unsupported}
    end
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
    case Ash.load(job, :seeds, actor: Keyword.fetch!(opts, :actor), reuse_values?: false) do
      {:ok, loaded} ->
        manual = loaded.seeds |> Enum.sort_by(&{&1.inserted_at, &1.id}) |> Enum.map(& &1.seed)
        resolve(query(job), manual, job.partition, opts)

      {:error, _} ->
        {:error, "Could not read this job's manual seeds. Retry the run."}
    end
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
           fn rows, acc -> collect_page(rows, entity, partition, actor, acc) end,
           Keyword.take(opts, [:runner])
         ) do
      {:ok, {:error, _} = error} -> error
      {:ok, selection} -> {:ok, selection}
      {:error, _} -> {:error, @query_error}
    end
  rescue
    _ -> {:error, @query_error}
  end

  defp empty, do: %{matched: 0, skipped: %{}, addresses: %{}, duplicates: 0, bytes: 0}

  defp collect_page(rows, entity, partition, actor, acc) do
    ids = Enum.map(rows, & &1["uid"])
    links = links(entity, ids, actor)
    devices = devices(links, actor)
    ips = for {_, %{ip: ip, partition: ^partition}} <- devices, usable?(ip), do: ip

    case DeviceLookup.batch_unambiguous_holders(ips, partition, actor) do
      {:ok, holders} ->
        page = %{devices: devices, holders: holders, partition: partition}
        acc = %{acc | matched: acc.matched + length(rows)}
        updated = Enum.reduce(links, acc, &add_link(&1, page, &2))

        if updated.bytes > @max_seed_bytes,
          do: {:halt, {:error, @too_large}},
          else: {:cont, updated}

      {:error, _} ->
        {:halt, {:error, @lookup_error}}
    end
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
    |> Ash.Query.select([:uid, :partition, :ip])
    |> Page.stream!(actor: actor)
    |> Map.new(&{&1.uid, &1})
  end

  defp add_link(reason, _page, acc) when reason in [:unlinked, :superseded, :missing_agent],
    do: skip(acc, reason)

  defp add_link(uid, page, acc) do
    case page.devices[uid] do
      nil -> skip(acc, :missing_device)
      %{partition: partition} when partition != page.partition -> skip(acc, :other_partition)
      %{ip: ip} -> add_address(ip, uid, page.holders, acc)
    end
  end

  defp add_address(ip, uid, holders, acc) do
    cond do
      not usable?(ip) -> skip(acc, :unusable_ip)
      holders[ip] != uid -> skip(acc, :ambiguous_ip)
      true -> remember(acc, ip, uid)
    end
  end

  defp remember(acc, ip, uid) do
    key = address_key(ip)

    case acc.addresses[key] do
      nil ->
        %{
          acc
          | addresses: Map.put(acc.addresses, key, {uid, ip, 1}),
            bytes: acc.bytes + byte_size(ip) + 3
        }

      {^uid, _, count} ->
        %{acc | addresses: Map.put(acc.addresses, key, {uid, ip, count + 1})}

      {_, _, count} ->
        %{acc | addresses: Map.put(acc.addresses, key, {:ambiguous, nil, count + 1})}
    end
  end

  defp skip(acc, reason, count \\ 1) do
    %{acc | skipped: Map.update(acc.skipped, reason, count, &(&1 + count))}
  end

  defp usable?(ip) do
    AliasPolicy.valid_alias_ip?(ip) and unicast?(address_key(ip))
  end

  defp unicast?({first, _, _, _}), do: first in 1..223
  defp unicast?({first, _, _, _, _, _, _, _}), do: first < 0xFF00
  defp unicast?(_), do: false

  defp address_key(text) do
    case :inet.parse_strict_address(String.to_charlist(text)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, a, b}} -> {div(a, 256), rem(a, 256), div(b, 256), rem(b, 256)}
      {:ok, address} -> address
      _ -> text
    end
  end

  defp combine(manual, selection) do
    manual = manual |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    unique = Enum.uniq_by(manual, &address_key/1)
    keys = MapSet.new(unique, &address_key/1)
    acc = %{selection | duplicates: length(manual) - length(unique)}

    {extra, result} =
      Enum.reduce(selection.addresses, {[], acc}, fn
        {_, {:ambiguous, _, count}}, {extra, acc} ->
          {extra, skip(acc, :ambiguous_ip, count)}

        {key, {_, ip, count}}, {extra, acc} ->
          if MapSet.member?(keys, key) do
            {extra, %{acc | duplicates: acc.duplicates + count}}
          else
            {[ip | extra], %{acc | duplicates: acc.duplicates + count - 1}}
          end
      end)

    seeds = unique ++ Enum.sort(extra)

    if IO.iodata_length(Jason.encode_to_iodata!(seeds)) > @max_seed_bytes do
      {:error, @too_large}
    else
      {:ok,
       %{
         seeds: seeds,
         matched: result.matched,
         manual: length(unique),
         duplicates: result.duplicates,
         skipped: result.skipped
       }}
    end
  end
end
