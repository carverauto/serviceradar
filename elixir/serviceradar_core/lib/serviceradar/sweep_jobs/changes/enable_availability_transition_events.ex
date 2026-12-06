defmodule ServiceRadar.SweepJobs.Changes.EnableAvailabilityTransitionEvents do
  @moduledoc """
  Turns on the deployment's `availability_settings.transition_events` flag when a
  sweep group opts into `emit_availability_events`.

  The merged availability resolver gates `device.unavailable` / `device.available`
  events behind both the deployment setting (`availability_settings.transition_events`)
  and the deciding sweep group's `emit_availability_events` flag. Because the
  deployment setting defaults to `false` and has no separate UI control, enabling
  `emit_availability_events` on a sweep group would otherwise remain silently inert
  until support ran `Operator.transition_events(true)`.

  Only triggers when `emit_availability_events` is set to `true` on create or
  transitions from `false` to `true` on update, so unrelated edits to an existing
  group do not override an explicit `Operator.transition_events(false)` mute.
  """

  use Ash.Resource.Change

  alias ServiceRadar.Repo

  @impl true
  def change(changeset, _opts, _context) do
    if enabling_availability_events?(changeset) do
      Ash.Changeset.after_action(changeset, fn _changeset, record ->
        enable_transition_events!()
        {:ok, record}
      end)
    else
      changeset
    end
  end

  @impl true
  def atomic(changeset, opts, context), do: {:ok, change(changeset, opts, context)}

  defp enabling_availability_events?(%Ash.Changeset{action_type: :create} = changeset) do
    Ash.Changeset.get_attribute(changeset, :emit_availability_events) == true
  end

  defp enabling_availability_events?(%Ash.Changeset{action_type: :update} = changeset) do
    Ash.Changeset.changing_attribute?(changeset, :emit_availability_events) and
      Ash.Changeset.get_attribute(changeset, :emit_availability_events) == true and
      changeset.data.emit_availability_events != true
  end

  defp enabling_availability_events?(_changeset), do: false

  defp enable_transition_events! do
    Repo.query!(
      """
      UPDATE platform.availability_settings
      SET transition_events = true,
          updated_at = (now() AT TIME ZONE 'utc')
      WHERE singleton AND NOT transition_events
      """,
      []
    )
  end
end
