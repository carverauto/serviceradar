defmodule ServiceRadarWebNGWeb.DeviceLive.DeviceSummaryComponents do
  @moduledoc false

  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.Components.PrefixTagChips
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceFormData
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceLocationComponents
  alias ServiceRadarWebNGWeb.DeviceLive.DeviceStateData

  attr(:device_row, :map, default: nil)
  attr(:device_deleted, :boolean, default: false)
  attr(:source_retirement, :map, default: nil)
  attr(:editing, :boolean, default: false)
  attr(:can_edit, :boolean, default: false)
  attr(:can_edit_location, :boolean, default: false)
  attr(:snmp_polling_source, :map, default: nil)
  attr(:timezone, :string, default: "Etc/UTC")

  def device_summary_section(assigns) do
    ~H"""
    <div
      :if={is_map(@device_row) and not @editing}
      class="rounded-xl border border-sr-line bg-sr-surface p-4"
    >
      <div class="grid grid-cols-1 xl:grid-cols-3 gap-3">
        <div class="sr-ui-card bg-sr-surface border border-sr-line">
          <div class="sr-ui-card-body p-4 gap-2">
            <div class="flex items-center gap-2">
              <.icon name="hero-identification" class="size-4 text-sr-brand" />
              <h3 class="text-sm font-semibold">Identity</h3>
            </div>
            <div class="space-y-1 text-sm">
              <.kv_inline label="Hostname" value={Map.get(@device_row, "hostname")} />
              <.kv_inline label="IP" value={Map.get(@device_row, "ip")} mono />
              <.kv_inline label="Type" value={device_type_label(@device_row)} />
              <.kv_inline label="Vendor" value={Map.get(@device_row, "vendor_name")} />
              <.kv_inline
                :if={present?(Map.get(@device_row, "model"))}
                label="Model"
                value={Map.get(@device_row, "model")}
              />
              <.kv_inline
                label="Classification"
                value={classification_provenance_label(@device_row)}
              />
              <div
                :if={gnmi_candidate?(@device_row)}
                class="flex items-center gap-2 pt-0.5"
                data-testid="device-gnmi-candidate-badge"
              >
                <span class="shrink-0 text-sr-muted">Telemetry:</span>
                <.ui_badge variant="info" size="xs">
                  gNMI Candidate
                  <span :if={gnmi_candidate_port(@device_row)}>
                    · :{gnmi_candidate_port(@device_row)}
                  </span>
                </.ui_badge>
              </div>
              <% tag_list = DeviceFormData.format_tag_list(Map.get(@device_row, "tags")) %>
              <div :if={tag_list != []} class="flex items-start gap-2">
                <span class="shrink-0 text-sr-muted">Tags:</span>
                <span class="min-w-0 flex-1">
                  <PrefixTagChips.static tags={tag_list} />
                </span>
              </div>
              <.kv_inline
                :if={agent_device?(@device_row)}
                label="Agent"
                value={agent_label(@device_row)}
                mono
              />
            </div>
            <DeviceLocationComponents.device_location_summary_block
              device_row={@device_row}
              can_edit={@can_edit_location}
              device_deleted={@device_deleted}
            />
          </div>
        </div>

        <div class="sr-ui-card bg-sr-surface border border-sr-line">
          <div class="sr-ui-card-body p-4 gap-2">
            <div class="flex items-center justify-between gap-2">
              <div class="flex items-center gap-2">
                <.icon name="hero-signal" class="size-4 text-info" />
                <h3 class="text-sm font-semibold">SNMP</h3>
              </div>
              <.ui_badge
                :if={is_map(@snmp_polling_source)}
                size="xs"
                variant={polling_source_variant(@snmp_polling_source.source)}
              >
                {@snmp_polling_source.source_label}
              </.ui_badge>
            </div>
            <div class="space-y-1 text-sm">
              <.kv_inline
                label="SNMP Name"
                value={snmp_metadata_value(@device_row, "snmp_name", "sys_name")}
              />
              <.kv_inline
                label="SNMP Owner"
                value={snmp_owner(@device_row)}
              />
              <.kv_inline
                label="SNMP Location"
                value={snmp_metadata_value(@device_row, "snmp_location", "sys_location")}
              />
              <.kv_inline
                label="SNMP Description"
                value={snmp_metadata_value(@device_row, "snmp_description", "sys_descr")}
              />
            </div>
            <.snmp_polling_source_block source={@snmp_polling_source} />
          </div>
        </div>

        <div class="sr-ui-card bg-sr-surface border border-sr-line">
          <div class="sr-ui-card-body p-4 gap-2">
            <div class="flex items-center gap-2">
              <.icon name="hero-clock" class="size-4 text-success" />
              <h3 class="text-sm font-semibold">Status</h3>
            </div>
            <div class="space-y-1 text-sm">
              <.kv_inline
                :if={present?(Map.get(@device_row, "gateway_id"))}
                label="Gateway"
                value={Map.get(@device_row, "gateway_id")}
                mono
              />
              <.kv_inline label="Added" mono>
                <.user_time
                  id={"device-summary-#{device_time_key(@device_row)}-added-at"}
                  value={device_added_at(@device_row)}
                  timezone={@timezone}
                  style={:compact}
                />
              </.kv_inline>
              <.kv_inline label="Last Seen" mono>
                <.user_time
                  id={"device-summary-#{device_time_key(@device_row)}-last-seen-at"}
                  value={device_last_seen(@device_row)}
                  fallback="Unknown"
                  timezone={@timezone}
                  style={:compact}
                />
              </.kv_inline>
              <.kv_inline :if={is_map(@source_retirement)} label="Source Retired" mono>
                <.user_time
                  id={"device-summary-#{device_time_key(@device_row)}-source-retired-at"}
                  value={@source_retirement.marked_at}
                  timezone={@timezone}
                  style={:compact}
                />
              </.kv_inline>
              <.kv_inline
                :if={is_map(@source_retirement) and @source_retirement.schedule == :scheduled}
                label="Deletes After"
                mono
              >
                <.user_time
                  id={"device-summary-#{device_time_key(@device_row)}-source-retired-deletes-after"}
                  value={@source_retirement.deletes_after}
                  timezone={@timezone}
                  style={:compact}
                />
              </.kv_inline>
              <.kv_inline
                :if={is_map(@source_retirement) and @source_retirement.schedule != :scheduled}
                label="Deletes After"
                value={source_retired_schedule(@source_retirement.schedule)}
              />
              <.kv_inline :if={@device_deleted} label="Deleted At" mono>
                <.user_time
                  id={"device-summary-#{device_time_key(@device_row)}-deleted-at"}
                  value={Map.get(@device_row, "deleted_at")}
                  timezone={@timezone}
                  style={:compact}
                />
              </.kv_inline>
              <.kv_inline
                :if={@device_deleted and present?(Map.get(@device_row, "deleted_by"))}
                label="Deleted By"
                value={Map.get(@device_row, "deleted_by")}
              />
              <.kv_inline
                :if={@device_deleted and present?(Map.get(@device_row, "deleted_reason"))}
                label="Deleted Reason"
                value={Map.get(@device_row, "deleted_reason")}
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  attr(:source, :map, default: nil)

  defp snmp_polling_source_block(assigns) do
    ~H"""
    <div
      :if={is_map(@source)}
      class="mt-3 space-y-1 border-t border-sr-line pt-3 text-sm"
      data-testid="snmp-polling-source"
    >
      <div class="text-xs font-semibold uppercase tracking-wide text-sr-muted">Polling</div>
      <div class="flex items-start gap-2">
        <span class="shrink-0 text-sr-muted">Profile:</span>
        <.link
          :if={is_binary(@source.profile_href) and present?(@source.profile_name)}
          href={@source.profile_href}
          class="link link-hover min-w-0 flex-1 break-words"
        >
          {@source.profile_name}
        </.link>
        <span
          :if={is_nil(@source.profile_href) or not present?(@source.profile_name)}
          class="text-sr-ink"
        >
          {format_value(@source.profile_name)}
        </span>
      </div>
      <.kv_inline
        :if={present?(@source.target_query)}
        label="Matched by"
        value={@source.target_query}
        mono
      />
      <.kv_inline label="Credential" value={@source.credential_label} />
      <.kv_inline :if={present?(@source.version)} label="Version" value={@source.version} />
      <.kv_inline
        :if={is_integer(@source.poll_interval)}
        label="Interval"
        value={"#{@source.poll_interval}s"}
      />
      <p
        :if={@source.source != :none and not @source.credential_configured?}
        class="text-xs text-warning"
      >
        No community or secret is attached, so this device will not be polled.
      </p>
      <p :if={@source.profile_enabled == false} class="text-xs text-warning">
        This profile is disabled.
      </p>
      <.link href={@source.settings_href} class="link link-hover text-xs">
        Manage SNMP profiles
      </.link>
    </div>
    """
  end

  attr(:label, :string, required: true)
  attr(:value, :any, default: nil)
  attr(:mono, :boolean, default: false)
  slot(:inner_block)

  def kv_inline(assigns) do
    ~H"""
    <div class="flex items-start gap-2">
      <span class="shrink-0 text-sr-muted">{@label}:</span>
      <span class={[
        "min-w-0 flex-1 break-words whitespace-normal text-sr-ink",
        @mono && "font-mono text-xs"
      ]}>
        <%= if @inner_block != [] do %>
          {render_slot(@inner_block)}
        <% else %>
          {format_value(@value)}
        <% end %>
      </span>
    </div>
    """
  end

  # When a marked record will be deleted, if no time can be given.
  defp source_retired_schedule(:held), do: "Not while a de-duplication review names it"
  defp source_retired_schedule(:paused), do: "Not while source retirement is disabled"
  defp source_retired_schedule(_unknown), do: "Depends on the Inventory Cleanup settings"

  defp format_value(nil), do: "—"
  defp format_value(""), do: "—"
  defp format_value(v) when is_binary(v), do: v
  defp format_value(v), do: to_string(v)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)

  defp polling_source_variant(:device_override), do: "warning"
  defp polling_source_variant(:profile), do: "primary"
  defp polling_source_variant(:default_profile), do: "info"
  defp polling_source_variant(_), do: "ghost"

  defp row_metadata(row) when is_map(row) do
    case Map.get(row, "metadata") || Map.get(row, :metadata) do
      map when is_map(map) -> map
      _ -> %{}
    end
  end

  defp row_metadata(_row), do: %{}

  defp metadata_value(row, key) when is_map(row) and is_binary(key) do
    row
    |> row_metadata()
    |> Map.get(key)
  end

  defp metadata_value(_row, _key), do: nil

  defp snmp_metadata_value(row, primary_key, fallback_key) when is_map(row) do
    metadata_value(row, primary_key) || metadata_value(row, fallback_key)
  end

  defp snmp_owner(row) when is_map(row) do
    owner_name =
      case Map.get(row, "owner") do
        %{"name" => name} when is_binary(name) and name != "" -> name
        _ -> nil
      end

    owner_name ||
      metadata_value(row, "snmp_owner") ||
      metadata_value(row, "sys_owner") ||
      metadata_value(row, "sys_contact")
  end

  defp classification_provenance_label(row) when is_map(row) do
    source = row |> metadata_value("classification_source") |> normalize_metadata_source()
    rule_id = metadata_value(row, "classification_rule_id")

    cond do
      present?(rule_id) ->
        "Rule-based (#{rule_id})"

      source in ["snmp_fallback", "snmp_fingerprint_fallback"] or snmp_fallback_derived?(row) ->
        "SNMP fallback-derived"

      true ->
        "Unspecified"
    end
  end

  defp device_type_label(row) when is_map(row) do
    first_present([
      Map.get(row, "type"),
      metadata_value(row, "armis_type"),
      metadata_value(row, "device_type"),
      metadata_value(row, "type"),
      metadata_value(row, "armis_category"),
      metadata_value(row, "category"),
      device_type_name(Map.get(row, "type_id"))
    ])
  end

  defp device_type_name(0), do: "Unknown"
  defp device_type_name(1), do: "Server"
  defp device_type_name(2), do: "Desktop"
  defp device_type_name(3), do: "Laptop"
  defp device_type_name(4), do: "Tablet"
  defp device_type_name(5), do: "Mobile"
  defp device_type_name(6), do: "Virtual"
  defp device_type_name(7), do: "IOT"
  defp device_type_name(8), do: "Browser"
  defp device_type_name(9), do: "Firewall"
  defp device_type_name(10), do: "Switch"
  defp device_type_name(11), do: "Hub"
  defp device_type_name(12), do: "Router"
  defp device_type_name(13), do: "IDS"
  defp device_type_name(14), do: "IPS"
  defp device_type_name(15), do: "Load Balancer"
  defp device_type_name(99), do: "Other"
  defp device_type_name(_type_id), do: nil

  defp snmp_fallback_derived?(row) when is_map(row) do
    metadata = row_metadata(row)
    has_rule = present?(metadata_value(row, "classification_rule_id"))

    has_display_values =
      present?(Map.get(row, "type")) or present?(Map.get(row, "vendor_name")) or
        present?(Map.get(row, "model"))

    has_snmp_evidence =
      is_map(Map.get(metadata, "snmp_fingerprint")) or
        present?(Map.get(metadata, "sys_object_id")) or
        present?(Map.get(metadata, "sys_descr")) or
        present?(Map.get(metadata, "sys_name")) or
        present?(Map.get(metadata, "snmp_description")) or
        present?(Map.get(metadata, "snmp_name")) or
        present?(Map.get(metadata, "ip_forwarding"))

    not has_rule and has_display_values and has_snmp_evidence
  end

  defp normalize_metadata_source(nil), do: ""

  defp normalize_metadata_source(value) do
    value
    |> to_string()
    |> String.trim()
    |> String.downcase()
  end

  defp first_present(values) when is_list(values) do
    Enum.find_value(values, fn
      nil -> nil
      "" -> nil
      value -> value
    end)
  end

  defp device_time_key(row) do
    (Map.get(row, "uid") || Map.get(row, "device_uid") || Map.get(row, "id") || "device")
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
  end

  defp device_added_at(row) when is_map(row) do
    first_present([
      Map.get(row, "first_seen"),
      Map.get(row, "first_seen_time"),
      Map.get(row, :first_seen),
      Map.get(row, :first_seen_time)
    ])
  end

  defp device_last_seen(row) do
    metadata = row_metadata(row)

    # Inventory refreshes can advance last_seen_time without reaching the
    # device. Once sweeps have observed it, use their successful observation;
    # failed attempts without a success leave reachability history unknown.
    cond do
      agent_device?(row) ->
        Map.get(row, "last_seen") || Map.get(row, "last_seen_time")

      Map.has_key?(metadata, "sweep_consecutive_failures") or
          present?(metadata["sweep_last_available_at"]) ->
        metadata["sweep_last_available_at"]

      true ->
        Map.get(row, "last_seen") || Map.get(row, "last_seen_time")
    end
  end

  # Agent status comes from the ocsf_agents linkage resolved at load time
  # (DeviceStateData.tag_agent_device/2); the OCSF agent_list column is dead.
  defp agent_device?(row), do: DeviceStateData.agent?(row)

  defp agent_label(row) do
    case DeviceStateData.agent_labels(row) do
      [label | _rest] -> label
      _ -> "Agent"
    end
  end

  defp gnmi_candidate?(row) do
    case row_metadata(row)["gnmi_candidate"] do
      %{"detected" => true} -> true
      %{detected: true} -> true
      _ -> false
    end
  end

  defp gnmi_candidate_port(row) do
    case row_metadata(row)["gnmi_candidate"] do
      %{"port" => port} when is_integer(port) and port > 0 -> port
      %{port: port} when is_integer(port) and port > 0 -> port
      _ -> nil
    end
  end
end
