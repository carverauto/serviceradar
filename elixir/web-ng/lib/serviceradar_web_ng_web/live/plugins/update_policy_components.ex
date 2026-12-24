defmodule ServiceRadarWebNGWeb.Plugins.UpdatePolicyComponents do
  @moduledoc """
  The update policy of a plugin assignment on the plugin page: what it is, who
  decides it, why the assignment is not updating, and the control to change it.
  """

  use ServiceRadarWebNGWeb, :html

  attr :assignment_id, :string, required: true
  attr :view, :map, default: nil, doc: "a `PluginUpdatePolicies` view of the assignment"

  def update_policy_status(assigns) do
    ~H"""
    <div
      :if={@view && @view.update_policy}
      id={"assignment-update-policy-#{@assignment_id}"}
      class="mt-1"
    >
      <.ui_badge size="xs" variant="info">{update_policy_label(@view.update_policy)}</.ui_badge>
      <span :if={@view.owner == :credential_rule} class="text-sr-muted">
        follows its credential rule
      </span>
      <span :if={match?({:target_policy, _}, @view.owner)} class="text-sr-muted">
        set by policy {@view.owner_name}
      </span>
      <p :for={note <- @view.notes} class="mt-1 text-sr-muted">{note}</p>
    </div>
    """
  end

  attr :assignment_id, :string, required: true
  attr :view, :map, default: nil
  attr :can_manage, :boolean, required: true

  @doc "Changes the policy of the owner, so for a target policy of every agent it covers."
  def update_policy_button(assigns) do
    assigns = assign(assigns, :owner, editable_owner(assigns.view))

    ~H"""
    <.ui_button
      :if={@can_manage && @owner}
      id={"set-update-policy-#{@assignment_id}"}
      type="button"
      phx-click="set_update_policy"
      phx-value-owner={elem(@owner, 0)}
      phx-value-id={elem(@owner, 1)}
      phx-value-policy={next_update_policy(@view.update_policy)}
      title={if elem(@owner, 0) == :target_policy, do: "Applies to every agent of this policy"}
      size="xs"
      variant="ghost"
    >
      {update_policy_action_label(@view.update_policy)}
    </.ui_button>
    """
  end

  defp editable_owner(%{owner: {_type, _id} = owner}), do: owner
  defp editable_owner(_view), do: nil

  defp update_policy_label(:track_latest_approved), do: "automatic updates"
  defp update_policy_label(:pinned), do: "version pinned"

  defp update_policy_action_label(:track_latest_approved), do: "Pin"
  defp update_policy_action_label(:pinned), do: "Enable auto-update"

  defp next_update_policy(:track_latest_approved), do: "pinned"
  defp next_update_policy(:pinned), do: "track_latest_approved"
end
