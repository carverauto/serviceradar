defmodule ServiceRadarWebNG.SRQL.ResourceContext.Guests do
  @moduledoc """
  Resolves current virtualization placement for a source page. The collector
  scopes the search, but only the guest device can supply subject state.
  """
  alias ServiceRadarWebNG.SRQL
  alias ServiceRadarWebNG.SRQL.ResourceContext.Batch
  alias ServiceRadarWebNG.SRQL.ResourceContext.Reference

  @identity ~w(id device_uid host_id provider guest_type vmid controller_id integration_id identity_state observed_at)
  @runtimes ~w(running stopped paused io-error internal-error suspended guest-panicked watchdog inmigrate prelaunch)
  @invalid {:unresolved, "invalid_reference"}
  @conflict {:ambiguous, "conflicting_references"}
  @shared {:ambiguous, "shared_identity"}
  @stale {:stale, "expired_identity"}
  @truncated {:incomplete, "truncated_inventory"}

  def attest(refs, page) do
    ids = for {:guest, _, {:assignment, id, _}} <- refs, uniq: true, do: id
    fleet = assignments(ids, page)

    Enum.map(refs, fn
      {:guest, key, producer} -> with :ok <- attested(producer, fleet), do: {:guest, key}
      other -> other
    end)
  end

  defp assignments([], _), do: {:ok, []}

  defp assignments(ids, page) do
    case Batch.read(ids, %{page | query: page.assignments}) do
      {:ok, rows} -> {:ok, rows}
      {:error, :forbidden} -> {:unresolved, "unsupported_reference"}
      {:error, :deadline} -> {:incomplete, "deadline"}
      _ -> {:incomplete, "inventory_unavailable"}
    end
  end

  defp attested(:plugin, _), do: :ok

  defp attested({:assignment, id, {agent, partition}}, {:ok, rows}) do
    with {:ok, row} <- one(Enum.filter(rows, &(&1.id == id))) do
      case row do
        %{plugin_id: "proxmox-inventory", agent_uid: ^agent, partition_id: ^partition} -> :ok
        _ -> @conflict
      end
    end
  end

  defp attested(_, gap), do: gap

  def lookup(refs, page) do
    keys = for {:guest, key} <- refs, uniq: true, do: key
    targets = for {uid, _, _} <- keys, uniq: true, do: uid
    anchors = read(page, "virtualization_hosts device_uid", targets, 39)
    hosts = Map.new(targets, fn target -> {target, anchor(anchors, target, page.checked)} end)
    clusters = for {_, {:ok, h}} <- hosts, h["cluster_id"], do: h["cluster_id"]
    peers = read(page, "virtualization_hosts cluster_id", clusters, 140)
    groups = Map.new(hosts, fn {target, host} -> {target, members(host, peers, page.checked)} end)
    ids = for {_, {:ok, group}} <- groups, h <- group, do: h["id"]
    inactive = for {_, {:ok, group}} <- groups, h <- group, offline?(h), do: h["id"]
    numbers = keys |> Enum.map(&elem(&1, 2)) |> Enum.uniq() |> Enum.join(",")
    rows = read(page, "virtualization_guests vmid:(#{numbers}) host_id", ids, 159)
    offline = read(page, "virtualization_guests host_id", inactive, 20)

    placements =
      Map.new(keys, fn {target, kind, number} = key ->
        {{:guest, key},
         {:placement, target, place(check_offline(groups[target], offline), rows, number, kind, page.checked)}}
      end)

    verify_unique(placements, page)
  end

  # Reserve twenty candidates and a lookahead row per family for inverse checks. A
  # device may also be assigned to a guest or host outside this page's scopes.
  defp verify_unique(placements, page) do
    ids = for {_, {:placement, _, {:ok, p}}} <- placements, do: p.uid
    hosts = read(page, "virtualization_hosts device_uid", ids, 21)
    guests = read(page, "virtualization_guests device_uid", ids, 21)

    Map.new(placements, fn
      {ref, {:placement, target, {:ok, p}}} -> {ref, {:placement, target, verify(p, hosts, guests)}}
      other -> other
    end)
  end

  defp verify(p, {:ok, hosts}, {:ok, guests}) do
    matches = Enum.filter(guests, &(&1["device_uid"] == p.uid))

    cond do
      Enum.any?(hosts, &(&1["device_uid"] == p.uid)) or length(matches) > 1 -> @shared
      matches == [] -> {:unresolved, "no_match"}
      Map.take(hd(matches), @identity) != Map.take(p.guest, @identity) -> @conflict
      true -> {:ok, p}
    end
  end

  defp verify(_, {:ok, _}, gap), do: gap
  defp verify(_, gap, _), do: gap

  def devices(placements) do
    Enum.flat_map(placements, fn
      {_, {:placement, target, {:ok, p}}} -> [{:device, target}, {:device, p.uid}]
      {_, {:placement, target, _}} -> [{:device, target}]
    end)
  end

  def context({:ok, p}, collected, checked, resolve) do
    now = DateTime.utc_now()

    with %{"subject" => subject, "identity_observed_at" => seen} = ctx <- resolve.(p.uid),
         {:ok, host_at} <- oldest(p.hosts, checked, now),
         {:ok, guest_at} <- oldest([p.guest], checked, now) do
      observations = %{
        "collection_target_last_seen_at" => collected,
        "subject_last_seen_at" => seen,
        "host_inventory_at" => host_at,
        "guest_inventory_at" => guest_at
      }

      Map.merge(ctx, %{
        "subject" => subject |> Map.put("kind", p.kind) |> runtime(p.guest, guest_at),
        "basis" => p.basis,
        "identity_observations" => observations,
        "identity_observed_at" => Enum.min_by([collected, seen, guest_at, host_at], &parse/1, DateTime),
        "resident_host" => %{"uid" => p.resident}
      })
    else
      %{} = gap -> gap
      gap -> context(gap, collected, checked, resolve)
    end
  end

  def context({status, reason}, _, _, _), do: %{"resolution" => Atom.to_string(status), "reason" => reason}

  defp runtime(subject, %{"runtime_state" => state}, at) when state in @runtimes do
    Map.merge(subject, %{"runtime" => state, "runtime_observed_at" => at})
  end

  defp runtime(subject, _, _), do: subject

  defp read(_, _, [], _), do: {:ok, []}

  defp read(page, filter, ids, limit) do
    statement = "in:#{filter}:(#{Enum.join(Enum.uniq(ids), ",")}) limit:#{limit}"

    case Batch.read(statement, Map.put(page, :candidate_limit, limit)) do
      {:ok, %{"results" => rows, "pagination" => %{"next_cursor" => nil}}} when length(rows) <= limit -> {:ok, rows}
      {:ok, _} -> @truncated
      {:error, :deadline} -> {:incomplete, "deadline"}
      _ -> {:incomplete, "inventory_unavailable"}
    end
  end

  defp anchor({:ok, hosts}, uid, checked) do
    with {:ok, h} <- one(Enum.filter(hosts, &(&1["device_uid"] == uid))),
         :ok <- authoritative(h, checked),
         true <- is_nil(h["cluster_id"]) or uuid?(h["cluster_id"]) do
      {:ok, h}
    else
      false -> @invalid
      gap -> gap
    end
  end

  defp anchor(gap, _, _), do: gap

  defp members({:ok, h}, peers, checked) do
    case h["cluster_id"] do
      nil -> {:ok, [h]}
      cluster -> cluster_members(peers, h, cluster, checked)
    end
  end

  defp members(gap, _, _), do: gap

  defp cluster_members({:ok, peers}, h, cluster, checked) do
    group = Enum.filter(peers, &(&1["cluster_id"] == cluster))
    assigned = for p <- group, p["device_uid"], do: p["device_uid"]

    cond do
      not Enum.any?(group, &(&1["id"] == h["id"] and &1["device_uid"] == h["device_uid"])) ->
        @truncated

      Enum.uniq_by(group, & &1["id"]) != group or Enum.uniq(assigned) != assigned ->
        @shared

      not Enum.all?(group, &member?(&1, h)) ->
        @conflict

      true ->
        validate_members(group, h, checked)
    end
  end

  defp cluster_members(gap, _, _, _), do: gap

  defp validate_members(group, anchor, checked) do
    Enum.reduce_while(group, {:ok, []}, fn peer, {:ok, acc} ->
      case authoritative(peer, checked) do
        :ok -> {:cont, {:ok, [earlier_observation(peer, anchor) | acc]}}
        gap -> {:halt, gap}
      end
    end)
  end

  defp earlier_observation(%{"id" => id} = peer, %{"id" => id} = anchor) do
    at = Enum.min([parse(anchor["observed_at"]), parse(peer["observed_at"])], DateTime)
    Map.put(peer, "observed_at", SRQL.encode_result_value(at))
  end

  defp earlier_observation(peer, _), do: peer

  defp member?(p, h) do
    same_owner?(p, h) and
      (Reference.device?(p["device_uid"]) or
         (is_nil(p["device_uid"]) and offline?(p)))
  end

  defp offline?(host), do: host["status"] == "offline"

  defp check_offline({:ok, group} = ok, offline) do
    ids = for h <- group, offline?(h), do: h["id"]

    case {ids, offline} do
      {[], _} -> ok
      {_, {:ok, rows}} -> if Enum.any?(rows, &(&1["host_id"] in ids)), do: @conflict, else: ok
      {_, gap} -> gap
    end
  end

  defp check_offline(gap, _), do: gap

  defp place({:ok, group}, {:ok, guests}, number, kind, checked) do
    hosts = Map.new(group, &{&1["id"], &1})
    local = Enum.filter(guests, &Map.has_key?(hosts, &1["host_id"]))

    with false <- Enum.any?(local, &offline?(hosts[&1["host_id"]])),
         {:ok, g} <- one(Enum.filter(local, &(&1["vmid"] == number))),
         :ok <- authoritative(g, checked),
         true <- same_owner?(g, hd(group)) and g["guest_type"] == kind,
         :ok <- identified(g["device_uid"]) do
      placement(g, group, hosts[g["host_id"]], guests)
    else
      flag when is_boolean(flag) -> @conflict
      gap -> gap
    end
  end

  defp place({:ok, _}, gap, _, _, _), do: gap
  defp place(gap, _, _, _, _), do: gap

  defp identified(nil), do: {:unresolved, "no_match"}
  defp identified(uid), do: if(Reference.device?(uid), do: :ok, else: @invalid)

  defp placement(g, group, resident, guests) do
    uid = g["device_uid"]

    if Enum.any?(group, &(&1["device_uid"] == uid)) or Enum.count(guests, &(&1["device_uid"] == uid)) > 1 do
      @shared
    else
      {:ok,
       %{
         uid: uid,
         guest: g,
         kind: g["guest_type"],
         resident: resident["device_uid"],
         basis: if(resident["cluster_id"], do: "cluster_guest", else: "host_guest"),
         hosts: group
       }}
    end
  end

  defp one([]), do: {:unresolved, "no_match"}
  defp one([item]), do: {:ok, item}
  defp one(_), do: {:ambiguous, "multiple_matches"}

  defp uuid?(id), do: is_binary(id) and byte_size(id) == 36 and Reference.uuid(id) == id
  defp same_owner?(a, b), do: Enum.all?(~w(controller_id integration_id), &(a[&1] == b[&1]))

  defp authoritative(row, checked) do
    with %{"identity_state" => "authoritative", "provider" => "proxmox"} <- row,
         true <- uuid?(row["id"]) and uuid?(row["integration_id"]) and uuid?(row["controller_id"]),
         {:ok, _} <- oldest([row], checked, DateTime.utc_now()) do
      :ok
    else
      @stale -> @stale
      _ -> @invalid
    end
  end

  defp oldest(rows, checked, now) do
    times = Enum.map(rows, &parse(&1["observed_at"]))

    if Enum.all?(times, &fresh?(&1, checked, now)) do
      {:ok, SRQL.encode_result_value(Enum.min(times, DateTime))}
    else
      @stale
    end
  end

  defp fresh?(nil, _, _), do: false

  defp fresh?(dt, checked, now) do
    DateTime.compare(dt, checked) != :gt and DateTime.diff(now, dt, :microsecond) <= 300_000_000
  end

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> dt
      {:error, :missing_offset} -> parse_utc(value)
      _ -> nil
    end
  end

  defp parse(_), do: nil

  defp parse_utc(value) do
    case NaiveDateTime.from_iso8601(value) do
      {:ok, at} -> DateTime.from_naive!(at, "Etc/UTC")
      _ -> nil
    end
  end
end
