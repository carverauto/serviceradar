defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.CustomTemplateModal do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.OidRows

  attr :form, :any, required: true
  attr :can_upload_mibs, :boolean, default: false
  attr :oids, :list, default: []
  attr :editing, :any, default: nil

  def custom_template_modal(assigns) do
    categories = [
      {"interface", "Interface"},
      {"cpu-memory", "CPU/Memory"},
      {"environment", "Environment"},
      {"bgp", "BGP"},
      {"system", "System"},
      {"other", "Other"}
    ]

    data_types = [
      {"gauge", "Gauge"},
      {"counter", "Counter"},
      {"string", "String"},
      {"integer", "Integer"},
      {"timeticks", "TimeTicks"}
    ]

    assigns =
      assigns
      |> assign(:categories, category_options(categories, assigns.form[:category].value, assigns.editing))
      |> assign(:data_types, data_types)

    ~H"""
    <.ui_modal
      id="custom_template_modal"
      size="md"
      on_cancel="close_custom_template_modal"
      box_class="max-h-[85vh] overflow-y-auto"
    >
      <:title>
        {if @editing, do: "Edit Custom Template", else: "New Custom Template"}
      </:title>

      <.form
        for={@form}
        id="snmp-template-form"
        phx-change="validate_custom_template"
        phx-submit="save_custom_template"
        class="space-y-4"
      >
        <!-- Template Name -->
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Template Name</span>
          </label>
          <.input
            type="text"
            field={@form[:name]}
            class={ui_field_class(class: "w-full")}
            placeholder="e.g., My Router Monitoring"
          />
        </div>

        <!-- Description -->
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Description</span>
          </label>
          <.input
            type="textarea"
            field={@form[:description]}
            class={ui_field_class(class: "w-full min-h-24 py-2.5")}
            rows="2"
            placeholder="Describe what this template monitors..."
          />
        </div>

        <!-- Category -->
        <div class="flex flex-col gap-1.5">
          <label class="flex items-center justify-between gap-2">
            <span class="text-sm font-medium text-sr-ink">Category</span>
          </label>
          <select name={@form[:category].name} class={ui_field_class(class: "w-full")}>
            <option value="" selected={@form[:category].value in [nil, ""]}>
              Select a category...
            </option>
            <%= for {value, label} <- @categories do %>
              <option value={value} selected={@form[:category].value == value}>{label}</option>
            <% end %>
          </select>
        </div>

        <!-- OIDs Section -->
        <div class="flex flex-col gap-1.5">
          <div class="flex items-center justify-between mb-2">
            <label class="flex items-center justify-between gap-2">
              <span class="text-sm font-medium text-sr-ink">OID Definitions</span>
            </label>
            <.ui_button
              type="button"
              variant="ghost"
              size="sm"
              phx-click="add_template_oid"
            >
              <.icon name="hero-plus" class="size-4" /> Add OID
            </.ui_button>
          </div>

          <div
            :if={@oids == []}
            class="text-center py-6 text-sr-muted bg-sr-subtle/30 rounded-lg"
          >
            <.icon name="hero-variable" class="size-8 mx-auto mb-2 opacity-50" />
            <p class="text-sm">No OIDs defined</p>
            <p class="text-xs mt-1">Add OIDs to include in this template</p>
          </div>

          <div :if={@oids != []} class="space-y-3 max-h-[30vh] overflow-y-auto">
            <.oid_rows
              can_upload_mibs={@can_upload_mibs}
              rows={@oids}
              data_types={@data_types}
              on_remove="remove_template_oid"
            />
          </div>
        </div>

        <!-- Modal Actions -->
        <div class="flex justify-end gap-2 pt-1">
          <.ui_button type="button" variant="ghost" phx-click="close_custom_template_modal">
            Cancel
          </.ui_button>
          <.ui_button type="submit" variant="primary">
            {if @editing, do: "Update Template", else: "Create Template"}
          </.ui_button>
        </div>
      </.form>
    </.ui_modal>
    """
  end

  defp category_options(categories, current, editing) do
    original = if editing, do: Map.get(editing, :category)

    extra =
      [current, original]
      |> Enum.filter(&(is_binary(&1) and &1 != ""))
      |> Enum.uniq()
      |> Enum.reject(&List.keymember?(categories, &1, 0))
      |> Enum.map(&{&1, &1})

    extra ++ categories
  end
end
