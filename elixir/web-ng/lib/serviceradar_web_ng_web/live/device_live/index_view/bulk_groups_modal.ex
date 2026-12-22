defmodule ServiceRadarWebNGWeb.DeviceLive.IndexView.BulkGroupsModal do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  attr(:form, :any, required: true)
  attr(:group_options, :list, required: true)
  attr(:selected_count, :integer, required: true)

  def bulk_groups_modal(assigns) do
    ~H"""
    <.ui_modal id="bulk_groups_modal" size="form" on_cancel="close_bulk_groups_modal">
      <:title>Device Groups</:title>

      <p class="text-sm text-sr-muted">
        Targeting {@selected_count} selected device(s). A device can belong to any
        number of groups; adding keeps its other groups.
      </p>

      <p :if={@group_options == []} class="mt-3 text-sm text-sr-muted">
        No device groups exist yet. Create them under Settings, Device groups.
      </p>

      <.form
        :if={@group_options != []}
        for={@form}
        id="bulk-groups-form"
        phx-submit="apply_bulk_groups"
        class="mt-4 space-y-4"
      >
        <.input
          field={@form[:group_id]}
          id="bulk-groups-group"
          type="select"
          label="Device group"
          prompt="Choose a group"
          options={@group_options}
        />
        <.input
          field={@form[:mode]}
          id="bulk-groups-mode"
          type="select"
          label="Change"
          options={[{"Add to group", "add"}, {"Remove from group", "remove"}]}
        />

        <div class="flex justify-end gap-2 pt-2">
          <.ui_button type="button" phx-click="close_bulk_groups_modal" variant="ghost">
            Cancel
          </.ui_button>
          <.ui_button type="submit" variant="primary">Apply</.ui_button>
        </div>
      </.form>
    </.ui_modal>
    """
  end
end
