defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.OidRows do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows

  attr :rows, :list, required: true, doc: "Rows of `Index.OidRows`"
  attr :data_types, :list, required: true
  attr :can_upload_mibs, :boolean, default: false
  attr :show_scale, :boolean, default: true
  attr :on_remove, :string, required: true, doc: "The event that removes a row"

  @doc "Binds every OID input to the parent form using a stable row key."
  def oid_rows(assigns) do
    ~H"""
    <div
      :for={row <- @rows}
      id={"oid-row-#{row["key"]}"}
      data-role="oid-row"
      class="flex items-start gap-2 p-3 bg-sr-subtle/30 rounded-lg"
    >
      <div class="flex-1 grid grid-cols-2 gap-2">
        <p
          :if={row["catalog_entry"]}
          data-role="snmp-name"
          class="col-span-2 break-all font-mono text-sm font-medium text-sr-ink"
        >
          {display_name(row["catalog_entry"])}
        </p>
        <.link
          :if={@can_upload_mibs && not OidRows.resolved?(row["catalog_entry"]) && row["oid"] != ""}
          href={~p"/settings/snmp/mibs"}
          target="_blank"
          rel="noopener noreferrer"
          class="col-span-2 text-xs text-sr-brand hover:underline"
        >
          Upload a MIB to resolve this OID
        </.link>

        <.input
          type="text"
          label="OID"
          id={"oid-row-#{row["key"]}-oid"}
          name={"oids[#{row["key"]}][oid]"}
          value={row["oid"]}
          placeholder=".1.3.6.1.2.1.1.1.0"
          phx-debounce="300"
          wrapper_class="min-w-0"
          label_class="text-xs font-medium text-sr-ink"
          class={ui_field_class(size: "sm", mono: true, class: "w-full text-xs")}
        />

        <.input
          type="text"
          label="Name"
          id={"oid-row-#{row["key"]}-name"}
          name={"oids[#{row["key"]}][name]"}
          value={row["name"]}
          placeholder="e.g., ifInOctets"
          phx-debounce="300"
          wrapper_class="min-w-0"
          label_class="text-xs font-medium text-sr-ink"
          class={ui_field_class(size: "sm", class: "w-full text-xs")}
        />

        <.input
          type="select"
          label="Type"
          id={"oid-row-#{row["key"]}-data-type"}
          name={"oids[#{row["key"]}][data_type]"}
          value={row["data_type"]}
          options={data_type_options(@data_types, row["data_type"])}
          wrapper_class="min-w-0"
          label_class="text-xs font-medium text-sr-ink"
          class={ui_field_class(size: "sm", class: "w-full text-xs")}
        />

        <.input
          type="select"
          label="Mode"
          id={"oid-row-#{row["key"]}-mode"}
          name={"oids[#{row["key"]}][mode]"}
          value={row["mode"]}
          options={[{"GET", "get"}, {"Walk", "walk"}]}
          wrapper_class="min-w-0"
          label_class="text-xs font-medium text-sr-ink"
          class={ui_field_class(size: "sm", class: "w-full text-xs")}
        />

        <.input
          :if={@show_scale}
          type="text"
          label="Scale"
          id={"oid-row-#{row["key"]}-scale"}
          name={"oids[#{row["key"]}][scale]"}
          value={row["scale"]}
          placeholder="1.0"
          phx-debounce="300"
          wrapper_class="min-w-0"
          label_class="text-xs font-medium text-sr-ink"
          class={ui_field_class(size: "sm", class: "w-full text-xs")}
        />

        <.input
          type="checkbox"
          label="Calculate delta (rate of change)"
          id={"oid-row-#{row["key"]}-delta"}
          name={"oids[#{row["key"]}][delta]"}
          value={row["delta"]}
          wrapper_class="col-span-2"
          label_class="text-xs text-sr-muted"
          class={ui_checkbox_class()}
        />
      </div>

      <.ui_icon_button
        type="button"
        size="sm"
        variant="ghost"
        phx-click={@on_remove}
        phx-value-key={row["key"]}
        title="Remove OID"
      >
        <.icon name="hero-x-mark" class="size-4" />
      </.ui_icon_button>
    </div>
    """
  end

  defp display_name(%{name: name, module: module, instance: instance}) do
    object = if module in [nil, ""], do: name, else: "#{module}::#{name}"
    Enum.join([object | instance], ".")
  end

  # A stored type that the editor does not offer stays selected, so that saving keeps it.
  defp data_type_options(data_types, stored) do
    options = for {value, label} <- data_types, do: {label, value}
    if List.keymember?(data_types, stored, 0), do: options, else: [{stored, stored} | options]
  end
end
