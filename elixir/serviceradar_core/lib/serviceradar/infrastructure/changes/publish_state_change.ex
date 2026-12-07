defmodule ServiceRadar.Infrastructure.Changes.PublishStateChange do
  @moduledoc """
  Ash change that records state transition events and broadcasts
  PubSub updates for live UI refreshes.

  This change captures the old state before a transition and:
  1. Records a HealthEvent for historical tracking and UI display
  2. Publishes an internal log to NATS for promotion
  3. Broadcasts a PubSub update for live refreshes

  ## Usage

  Add to any state machine transition action:

      update :go_offline do
        change transition_state(:offline)
        change {PublishStateChange, entity_type: :gateway, new_state: :offline}
      end

  ## Options

  - `:entity_type` - The type of entity (required: :gateway, :agent, :checker)
  - `:new_state` - The target state of the transition (required)
  - `:reason` - Optional reason for the transition (defaults to action name)
  """

  use Ash.Resource.Change

  alias ServiceRadar.Changes.AfterAction
  alias ServiceRadar.Infrastructure.HealthTracker

  @impl true
  def init(opts) do
    entity_type = Keyword.fetch!(opts, :entity_type)
    new_state = Keyword.fetch!(opts, :new_state)

    if entity_type not in [:gateway, :agent, :checker, :collector] do
      raise ArgumentError, "entity_type must be one of :gateway, :agent, :checker, :collector"
    end

    {:ok, entity_type: entity_type, new_state: new_state}
  end

  @impl true
  def change(changeset, opts, context) do
    # Capture the old state before the transition. An upsert has no loaded
    # record to read it from, so its caller passes the state it read as
    # `previous_state` in the changeset context.
    old_state = Map.get(changeset.context, :previous_state) || loaded_status(changeset)

    # Add after_action hook to publish the event
    AfterAction.after_action(changeset, &publish_event(&1, old_state, opts, context))
  end

  # The transition actions are atomic, so Ash calls this callback and never
  # `change/3`. Returning `:ok` here registered no hook and the transition was
  # never recorded.
  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  # An atomic update built from a query has no loaded record to read from.
  defp loaded_status(%Ash.Changeset{data: %{status: status}}), do: status
  defp loaded_status(_changeset), do: nil

  defp publish_event(record, old_state, opts, context) do
    new_state = Keyword.fetch!(opts, :new_state)
    entity_type = Keyword.fetch!(opts, :entity_type)

    # Don't publish if state didn't actually change
    if old_state == new_state do
      :ok
    else
      entity_id = get_entity_id(record, entity_type)
      metadata = get_entity_metadata(record, entity_type)

      # Get reason from context or action name
      reason = get_reason(context)

      # Use HealthTracker to record the event and broadcast PubSub updates
      HealthTracker.record_state_change(entity_type, entity_id,
        old_state: old_state,
        new_state: new_state,
        reason: reason,
        metadata: metadata
      )

      :ok
    end
  end

  defp get_entity_id(record, :gateway), do: record.id
  defp get_entity_id(record, :agent), do: record.uid
  defp get_entity_id(record, :checker), do: to_string(record.id)
  defp get_entity_id(record, _), do: to_string(Map.get(record, :id))

  # Get entity-specific metadata fields
  defp get_entity_metadata(record, :gateway), do: %{partition_id: Map.get(record, :partition_id)}

  defp get_entity_metadata(record, :agent) do
    base = %{gateway_id: Map.get(record, :gateway_id)}

    case Map.get(record, :device_uid) do
      uid when is_binary(uid) and uid != "" -> Map.put(base, :device_uid, uid)
      _ -> base
    end
  end

  defp get_entity_metadata(record, :checker), do: %{agent_uid: Map.get(record, :agent_uid)}
  defp get_entity_metadata(_record, _), do: %{}

  defp get_reason(%{action: %{name: action_name}}) when is_atom(action_name) do
    action_name
  end

  defp get_reason(_), do: :unknown
end
