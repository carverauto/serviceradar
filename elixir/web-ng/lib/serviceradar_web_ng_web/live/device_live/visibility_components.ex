defmodule ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.DeviceLive.IntegrationLogos, only: [wordmark: 1]
  import ServiceRadarWebNGWeb.Helpers.WebAddress, only: [web_address?: 1]

  # ---------------------------------------------------------------------------
  # Metadata Summary Section
  # ---------------------------------------------------------------------------

  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.FingerprintPanels
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Fingerprints
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.ListenerPanel
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Listeners
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.MetadataGroups
  alias ServiceRadarWebNGWeb.DeviceLive.VisibilityComponents.Values
  alias ServiceRadarWebNGWeb.SnmpDisplay

  attr(:device_row, :map, required: true)
  attr(:timezone, :string, default: "Etc/UTC")

  def metadata_summary_section(assigns) do
    groups = MetadataGroups.metadata_summary_groups(assigns.device_row)

    assigns =
      assigns
      |> assign(:metadata_groups, groups)
      |> assign(:has_metadata_summary, groups != [])

    ~H"""
    <div :if={@has_metadata_summary} class="rounded-xl border border-sr-line bg-sr-surface">
      <div class="px-4 py-3 border-b border-sr-line">
        <div class="flex items-center gap-2">
          <.icon name="hero-circle-stack" class="size-4 text-secondary" />
          <span class="text-sm font-semibold">Metadata</span>
        </div>
      </div>

      <div class="p-4 space-y-4">
        <div
          :if={@metadata_groups != []}
          class="grid grid-cols-1 md:grid-cols-2 xl:grid-cols-3 gap-3"
        >
          <div
            :for={group <- @metadata_groups}
            class="min-w-0 rounded-lg border border-sr-line bg-sr-subtle/20 p-3"
          >
            <div class="mb-2 flex items-center gap-2">
              <.wordmark :if={group.logo} name={group.logo} class="h-4 w-auto" />
              <.icon :if={is_nil(group.logo)} name={group.icon} class="size-4 text-sr-muted" />
              <span :if={is_nil(group.logo)} class="text-xs font-semibold text-sr-muted">
                {group.title}
              </span>
            </div>

            <div class="space-y-1.5 text-sm">
              <.metadata_kv
                :for={item <- group.items}
                label={item.label}
                value={item.value}
                mono={item.mono}
                oid={Map.get(item, :oid, false)}
                oid_name={Map.get(item, :oid_name)}
                href={Map.get(item, :href)}
                external_href={Map.get(item, :external_href)}
                timezone={@timezone}
                time_id={
                  "device-metadata-#{Values.visibility_device_key(@device_row)}-#{Values.time_key(group.title)}-#{Values.time_key(item.label)}"
                }
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:mono, :boolean, default: false)
  attr(:href, :string, default: nil)
  attr(:external_href, :string, default: nil)
  attr(:oid, :boolean, default: false)
  attr(:oid_name, :string, default: nil)
  attr(:timezone, :string, default: "Etc/UTC")
  attr(:time_id, :string, default: nil)

  def metadata_kv(assigns) do
    assigns = assign(assigns, :external_href, if(web_address?(assigns.external_href), do: assigns.external_href))

    ~H"""
    <div class="flex items-start justify-between gap-3">
      <span class="shrink-0 text-xs text-sr-muted">{@label}</span>
      <.link
        :if={@href}
        navigate={@href}
        class={[
          "min-w-0 text-right text-sm font-medium text-sr-brand hover:underline break-words",
          @mono && "font-mono text-xs"
        ]}
        title={Values.format_metadata_value(@value)}
      >
        {@value}
      </.link>
      <a
        :if={@external_href}
        href={@external_href}
        target="_blank"
        rel="noopener noreferrer"
        class={[
          "min-w-0 text-right text-sm font-medium text-sr-brand hover:underline break-words",
          @mono && "font-mono text-xs"
        ]}
        title={Values.format_metadata_value(@value)}
      >
        {@value}
      </a>
      <SnmpDisplay.oid :if={@oid} value={@value} name={@oid_name} class="items-end text-right" />
      <span
        :if={
          not @oid and is_nil(@href) and is_nil(@external_href) and
            not match?(%DateTime{}, @value) and not match?(%NaiveDateTime{}, @value)
        }
        class={[
          "min-w-0 text-right text-sm font-medium text-sr-ink break-words",
          @mono && "font-mono text-xs"
        ]}
        title={Values.format_metadata_value(@value)}
      >
        {Values.format_metadata_value(@value)}
      </span>
      <.user_time
        :if={
          is_nil(@href) and is_nil(@external_href) and
            (match?(%DateTime{}, @value) or match?(%NaiveDateTime{}, @value))
        }
        id={@time_id || "device-metadata-#{Values.time_key(@label)}"}
        value={@value}
        timezone={@timezone}
        style={:compact}
        class="min-w-0 text-right text-sm font-medium text-sr-ink break-words font-mono text-xs"
      />
    </div>
    """
  end

  def active_fingerprint_tab_visible?(row, scope) when is_map(row) do
    Values.can_view_active_fingerprint?(scope) and
      (Fingerprints.active_fingerprint_summary(row).items != [] or Fingerprints.active_fingerprint_rows(row) != [])
  end

  def active_fingerprint_tab_visible?(_row, _scope), do: false

  def process_listeners_tab_visible?(row) when is_map(row) do
    Values.agent_device?(row) or Listeners.process_listener_rows(row) != []
  end

  def process_listeners_tab_visible?(_row), do: false

  defdelegate network_visibility_section(assigns), to: FingerprintPanels
  defdelegate passive_classification_summary(assigns), to: FingerprintPanels
  defdelegate active_fingerprint_tab_content(assigns), to: FingerprintPanels
  defdelegate process_listeners_tab_content(assigns), to: ListenerPanel
  defdelegate metadata_lookup(metadata, key), to: Values
end
