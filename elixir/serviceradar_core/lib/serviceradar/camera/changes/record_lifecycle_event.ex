defmodule ServiceRadar.Camera.Changes.RecordLifecycleEvent do
  @moduledoc """
  Appends a `ServiceRadar.Camera.SourceLifecycleEvent` for a camera source
  lifecycle action, inside the action's transaction: a failed append rolls the
  transition back, so no lifecycle write can skip the log.

  The event carries the state before and after the action, the `:changed_by`
  argument as its actor, and the reason: the `:reason` argument when the action
  has one, else the `:reason` option.

  With `only_first_observation: true` (`:observe_retired`) an event is appended
  only when the source had no `still_reported_at`, so a retired camera that its
  vendor keeps reporting logs that fact once per retirement rather than on every
  discovery run.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Camera.SourceLifecycleEvent

  @impl true
  def change(changeset, opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, record ->
      if record_event?(changeset, opts) do
        append(changeset, record, opts)
      else
        {:ok, record}
      end
    end)
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  @doc "The lifecycle state a camera source record is in."
  @spec state(map()) :: :active | :missing | :retired
  def state(%{retired_at: %DateTime{}}), do: :retired
  def state(%{missing_since: %DateTime{}}), do: :missing
  def state(_source), do: :active

  defp record_event?(changeset, opts) do
    if Keyword.get(opts, :only_first_observation, false),
      do: is_nil(changeset.data.still_reported_at),
      else: true
  end

  defp append(changeset, record, opts) do
    attrs = %{
      camera_source_id: record.id,
      from_state: state(changeset.data),
      to_state: state(record),
      reason: event_reason(changeset, opts),
      actor: Ash.Changeset.get_argument(changeset, :changed_by)
    }

    SourceLifecycleEvent
    |> Ash.Changeset.for_create(:record, attrs,
      actor: SystemActor.system(:camera_source_lifecycle)
    )
    |> Ash.create()
    |> case do
      {:ok, _event} -> {:ok, record}
      {:error, _} = error -> error
    end
  end

  defp event_reason(changeset, opts) do
    case Ash.Changeset.fetch_argument(changeset, :reason) do
      {:ok, reason} when is_binary(reason) -> reason
      _ -> Keyword.get(opts, :reason)
    end
  end
end
