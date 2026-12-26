defmodule ServiceRadar.Inventory.DevicePubSub do
  @moduledoc """
  PubSub broadcaster for inventory device lifecycle events.

  Broadcasts to `ServiceRadar.PubSub` when available. If PubSub is not running,
  broadcasts are ignored.
  """

  @pubsub ServiceRadar.PubSub
  @topic "serviceradar:inventory:devices"
  @invalidation_topic "serviceradar:inventory:device_invalidations"
  @identity_transition_topic "serviceradar:inventory:identity_transitions"

  @doc """
  Returns the devices topic.
  """
  def topic, do: @topic

  @doc "Topic for bounded dirty-identity hints, including committed bulk writes."
  def invalidation_topic, do: @invalidation_topic

  @doc "Topic for committed device identity transitions (merges and unmerges)."
  def identity_transition_topic, do: @identity_transition_topic

  @doc """
  Subscribe to device identity transition broadcasts when `ServiceRadar.PubSub` is running.
  """
  def subscribe_identity_transitions do
    case Process.whereis(@pubsub) do
      nil -> :ok
      _pid -> Phoenix.PubSub.subscribe(@pubsub, @identity_transition_topic)
    end
  end

  @doc """
  Broadcast a committed device identity transition naming the previous and resulting
  canonical device ids.
  """
  def broadcast_identity_transition(%{from_device_id: from_id, to_device_id: to_id} = transition)
      when is_binary(from_id) and from_id != "" and is_binary(to_id) and to_id != "" do
    payload = %{
      from_device_id: from_id,
      to_device_id: to_id,
      from_device_ip: extract_from_device_ip(Map.get(transition, :details) || transition),
      reason: Map.get(transition, :reason),
      event_id: Map.get(transition, :event_id)
    }

    safe_broadcast(@identity_transition_topic, {:identity_transition, payload})
  end

  def broadcast_identity_transition(_transition), do: :ok

  @doc "Broadcasts committed identities; consumers reread current state instead of trusting event order."
  def broadcast_invalidated(ids) do
    {selected, rescan?} = bounded_hints(ids)

    selected
    |> Enum.reverse()
    |> Enum.chunk_every(500)
    |> Enum.each(&safe_broadcast(@invalidation_topic, {:devices_invalidated, Enum.uniq(&1)}))

    if rescan?, do: safe_broadcast(@invalidation_topic, :devices_rescan)
    :ok
  end

  # A large ingestion must not put the entire inventory into every subscriber's
  # mailbox. A small rescan hint repairs the omitted suffix through paged reads.
  defp bounded_hints(ids) do
    ids
    |> Stream.uniq()
    |> Enum.reduce_while({[], 0, 0, false}, fn
      id, {acc, count, bytes, _rescan?} when is_binary(id) and id != "" ->
        if count < 5_000 and bytes + byte_size(id) <= 524_288 do
          {:cont, {[id | acc], count + 1, bytes + byte_size(id), false}}
        else
          {:halt, {acc, count, bytes, true}}
        end

      _invalid, acc ->
        {:cont, acc}
    end)
    |> then(fn {ids, _count, _bytes, rescan?} -> {ids, rescan?} end)
  end

  @doc """
  Subscribe to device lifecycle updates.
  """
  def subscribe do
    Phoenix.PubSub.subscribe(@pubsub, @topic)
  end

  @doc """
  Broadcast that a device was created.
  """
  def broadcast_created(%{uid: uid} = device) when is_binary(uid) do
    safe_broadcast(@topic, {:device_created, uid, device})
    broadcast_invalidated([uid])
  end

  def broadcast_created(_), do: :ok

  @doc """
  Broadcast that a device was updated.
  """
  def broadcast_updated(%{uid: uid} = device) when is_binary(uid) do
    safe_broadcast(@topic, {:device_updated, uid, device})
    broadcast_invalidated([uid])
  end

  def broadcast_updated(_), do: :ok

  @doc """
  Broadcast that merged availability history rows for these devices are stored, so a
  reader can redraw their availability timelines without reloading anything else.
  """
  def broadcast_availability_history_stored(uids) when is_list(uids) do
    case uids |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq() do
      [] -> :ok
      stored -> safe_broadcast(@topic, {:availability_history_stored, stored})
    end

    :ok
  end

  @doc """
  Broadcast that a device was deleted.
  """
  def broadcast_deleted(%{uid: uid}) when is_binary(uid) do
    safe_broadcast(@topic, {:device_deleted, uid})
    broadcast_invalidated([uid])
  end

  def broadcast_deleted(_), do: :ok

  defp extract_from_device_ip(details) when is_map(details) do
    case Map.get(details, :from_device_ip) || Map.get(details, "from_device_ip") do
      ip when is_binary(ip) ->
        case String.trim(ip) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp extract_from_device_ip(_details), do: nil

  defp safe_broadcast(topic, event) do
    case Process.whereis(@pubsub) do
      nil -> :ok
      _pid -> Phoenix.PubSub.broadcast(@pubsub, topic, event)
    end
  end
end
