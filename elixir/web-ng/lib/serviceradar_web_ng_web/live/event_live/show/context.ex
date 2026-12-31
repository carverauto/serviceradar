defmodule ServiceRadarWebNGWeb.EventLive.Show.Context do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.SRQL.ResourceContext.Reference
  alias ServiceRadarWebNGWeb.EventLive.Show.Payload
  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation
  alias ServiceRadarWebNGWeb.Observability.EventDeviceReference

  @event_context_timestamp_keys MapSet.new(
                                  ~w(time timestamp event_time logged_time observed_at created_at updated_at expires_at creationTimestamp updateTimestamp)
                                )

  attr :event, :map, required: true
  attr :timezone, :string, required: true

  def event_context_panel(assigns) do
    facts = event_context_facts(assigns.event)
    assigns = assign(assigns, :facts, facts)

    ~H"""
    <div
      :if={@facts != []}
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Context
        </span>
      </div>
      <div class="grid grid-cols-1 divide-y divide-sr-line sm:grid-cols-2 sm:divide-x sm:divide-y-0 lg:grid-cols-3">
        <div
          :for={fact <- @facts}
          class="flex min-w-0 flex-col gap-1 px-4 py-3 even:bg-sr-subtle/15 sm:even:bg-transparent sm:[&:nth-child(2n)]:bg-sr-subtle/10 lg:[&:nth-child(2n)]:bg-transparent lg:[&:nth-child(3n+2)]:bg-sr-subtle/10"
        >
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
            {fact.label}
          </span>
          <.user_time
            :if={Map.get(fact, :timestamp?, false)}
            id={"event-context-#{String.replace(fact.key, "_", "-")}-time"}
            value={fact.value}
            timezone={@timezone}
            style={:full}
            fallback={fact.value}
            class="break-all font-mono text-[13px] tracking-tight text-sr-ink"
          />
          <span
            :if={not Map.get(fact, :timestamp?, false)}
            class={[
              "break-all text-sm text-sr-ink",
              fact.mono? && "font-mono text-[13px] tracking-tight"
            ]}
            title={Map.get(fact, :title) || fact.value}
          >
            {fact.value}
          </span>
        </div>
      </div>
    </div>
    """
  end

  defp event_context_facts(event) when is_map(event) do
    metadata = Payload.map_value(event, "metadata") || %{}
    unmapped = Payload.map_value(event, "unmapped") || %{}
    raw = Payload.map_value(event, "raw_data") || %{}

    base = [
      %{
        label: "Application",
        value: actor_app_name(event),
        mono?: true
      },
      %{
        label: "Process",
        value: actor_process_name(event),
        mono?: true
      },
      %{
        label: "Status",
        value: scalar_from_maps([event], ["status", "status_detail"]),
        mono?: false
      },
      %{
        label: "Action",
        value: scalar_from_maps([raw, unmapped], ["action"]),
        mono?: false
      },
      %{
        label: "Purpose",
        value: scalar_from_maps([raw, unmapped], ["purpose"]),
        mono?: false
      },
      %{
        label: "Grant type",
        value: scalar_from_maps([raw, unmapped], ["grant_type"]),
        mono?: true
      },
      %{
        label: "Consumer",
        value: scalar_from_maps([raw, unmapped], ["consumer_id"]),
        mono?: true
      },
      %{
        label: "Consumer kind",
        value: scalar_from_maps([raw, unmapped], ["consumer_kind"]),
        mono?: false
      },
      %{
        label: "Agent",
        value: scalar_from_maps([raw, unmapped], ["agent_id"]),
        mono?: true
      },
      %{
        label: "Grant ID",
        value: scalar_from_maps([raw, unmapped], ["credential_broker_grant_id"]),
        mono?: true
      },
      %{
        label: "Rule ID",
        value: scalar_from_maps([raw, unmapped], ["credential_rule_id"]),
        mono?: true
      },
      %{
        label: "Secret ID",
        value: scalar_from_maps([raw, unmapped], ["network_credential_secret_id"]),
        mono?: true
      },
      %{
        label: "Event family",
        value: scalar_from_maps([raw, unmapped], ["event_family"]),
        mono?: true
      },
      %{
        label: "Resolution",
        value: scalar_from_maps([raw, unmapped], ["resolution_location"]),
        mono?: false
      },
      %{
        label: "Job",
        value:
          Presentation.nested_string(unmapped, ["job"]) ||
            Presentation.nested_string(unmapped, ["oban_job"]) ||
            Presentation.nested_string(metadata, ["job"]),
        mono?: true
      },
      %{
        label: "Trace",
        value: scalar_from_maps([event], ["trace_id"]) || Presentation.nested_string(metadata, ["trace_id"]),
        mono?: true
      }
    ]

    # Any remaining flat raw_data keys not already covered.
    used_labels = MapSet.new(Enum.map(base, & &1.label))

    extra =
      raw
      |> flatten_scalar_facts()
      |> Enum.reject(fn fact -> MapSet.member?(used_labels, fact.label) end)

    (base ++ extra)
    |> Enum.reject(fn fact -> not scalar_fact_value?(fact.value) or Presentation.blank_value?(fact.value) end)
    |> Enum.uniq_by(fn fact -> {fact.label, to_string(fact.value)} end)
  end

  defp event_context_facts(_), do: []

  def actor_app_name(event) when is_map(event) do
    Presentation.nested_string(event, ["actor", "app_name"]) ||
      scalar_from_maps([Payload.map_value(event, "actor")], ["app_name"])
  end

  def actor_process_name(event) when is_map(event) do
    Presentation.nested_string(event, ["actor", "process", "name"]) ||
      Presentation.nested_string(event, ["actor", "process"]) ||
      scalar_from_maps([Payload.map_value(event, "actor")], ["process"])
  end

  defp scalar_fact_value?(value) when is_binary(value) or is_number(value) or is_boolean(value), do: true

  defp scalar_fact_value?(value) when is_atom(value) and not is_nil(value), do: true
  defp scalar_fact_value?(_), do: false

  defp scalar_from_maps(maps, keys) when is_list(maps) and is_list(keys) do
    Enum.find_value(maps, fn
      %{} = map ->
        Enum.find_value(keys, fn key ->
          case Payload.map_value(map, key) do
            v when is_binary(v) and v != "" -> v
            v when is_number(v) or is_boolean(v) -> to_string(v)
            _ -> nil
          end
        end)

      _ ->
        nil
    end)
  end

  defp flatten_scalar_facts(%{} = map) do
    map
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.flat_map(fn {key, value} ->
      cond do
        value in [nil, "", []] ->
          []

        is_map(value) or is_list(value) ->
          []

        true ->
          key = to_string(key)

          [
            %{
              key: key,
              label: Presentation.humanize_field(key),
              value: to_string(value),
              mono?: is_binary(value) and String.length(value) > 20,
              timestamp?: MapSet.member?(@event_context_timestamp_keys, key)
            }
          ]
      end
    end)
  end

  defp flatten_scalar_facts(_), do: []

  attr(:related, :map, required: true)

  def related_links(assigns) do
    log_id = Map.get(assigns.related, :log_id)
    alert = Map.get(assigns.related, :alert)
    triggering_event_id = Map.get(assigns.related, :triggering_event_id)

    assigns =
      assigns
      |> assign(:log_id, log_id)
      |> assign(:alert, alert)
      |> assign(:triggering_event_id, triggering_event_id)

    ~H"""
    <div
      :if={is_binary(@log_id) or is_struct(@alert) or is_binary(@triggering_event_id)}
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Related records
        </span>
      </div>
      <div class="flex flex-wrap gap-2 p-4">
        <.ui_button :if={@log_id} href={~p"/logs/#{@log_id}"} size="sm" variant="outline">
          View source log
        </.ui_button>
        <.ui_button
          :if={@triggering_event_id}
          href={~p"/events/#{@triggering_event_id}"}
          size="sm"
          variant="outline"
        >
          View triggering event
        </.ui_button>
        <.ui_button
          :if={is_struct(@alert)}
          href={~p"/alerts/#{@alert.id}"}
          size="sm"
          variant="outline"
        >
          View alert ({@alert.status})
        </.ui_button>
      </div>
    </div>
    """
  end

  attr(:device_ref, :map, required: true)
  attr(:anomaly_context, :map, default: nil)

  def affected_device(%{device_ref: %{guest: guest}} = assigns) when is_binary(guest) do
    assigns = assign(assigns, :label, device_ref_label(assigns.device_ref))

    ~H"""
    <div
      id="event-collection-target"
      class="overflow-hidden rounded-sr-surface border border-sr-line shadow-sr-surface"
    >
      <div class="flex flex-wrap items-center justify-between gap-4 px-4 py-4 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted block mb-1">
            Collection target
          </span>
          <div class="text-sm font-medium text-sr-ink truncate">{@label}</div>
          <div class="mt-0.5 text-xs font-mono text-sr-muted break-all">{@device_ref.uid}</div>
          <div class="mt-0.5 text-xs text-sr-muted">
            Reported for guest <span class="font-mono">{@device_ref.guest}</span>.
            The affected guest is not verified in current inventory.
          </div>
        </div>
        <.ui_button navigate={~p"/devices/#{@device_ref.uid}"} variant="outline" size="sm">
          View collection target →
        </.ui_button>
      </div>
    </div>
    """
  end

  def affected_device(assigns) do
    ctx = assigns.anomaly_context || %{}
    device_href = Map.get(ctx, :device_href) || ~p"/devices/#{assigns.device_ref.uid}"
    iface_href = Map.get(ctx, :interfaces_href)
    snmp_href = Map.get(ctx, :snmp_metrics_href)

    assigns =
      assigns
      |> assign(:label, device_ref_label(assigns.device_ref))
      |> assign(:device_href, device_href)
      |> assign(:iface_href, iface_href)
      |> assign(:snmp_href, snmp_href)
      |> assign(:if_index, Map.get(ctx, :if_index))
      |> assign(:metric_name, Map.get(ctx, :metric_name))

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-sr-brand/30 bg-sr-brand/5 shadow-sr-surface">
      <div class="flex flex-wrap items-center justify-between gap-4 px-4 py-4 sm:px-5">
        <div class="min-w-0">
          <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-brand block mb-1">
            Affected device
          </span>
          <div class="text-sm font-medium text-sr-ink truncate">{@label}</div>
          <div class="mt-0.5 text-xs font-mono text-sr-muted break-all">
            {@device_ref.uid}
          </div>
          <div
            :if={@if_index || @metric_name}
            class="mt-2 flex flex-wrap gap-x-3 gap-y-1 text-xs text-sr-muted"
          >
            <span :if={@if_index} class="font-mono">ifIndex {@if_index}</span>
            <span :if={@metric_name} class="font-mono">{@metric_name}</span>
          </div>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <.ui_button navigate={@device_href} variant="primary" size="sm">
            View device →
          </.ui_button>
          <.ui_button :if={@iface_href} navigate={@iface_href} variant="outline" size="sm">
            Interfaces
          </.ui_button>
          <.ui_button :if={@snmp_href} navigate={@snmp_href} variant="outline" size="sm">
            SNMP metrics
          </.ui_button>
        </div>
      </div>
    </div>
    """
  end

  defp device_ref_label(%{hostname: hostname}) when is_binary(hostname) and hostname != "", do: hostname

  defp device_ref_label(%{uid: uid}), do: uid

  def legacy_ref(event, scope) when is_map(event) do
    case {Reference.extract("events", event), EventDeviceReference.resolve(event, scope)} do
      {{:guest, {target, _, _}, :plugin}, %{uid: target, guest: guest} = ref} when is_binary(guest) -> ref
      {{:device, uid}, %{uid: uid} = ref} -> %{ref | guest: nil}
      {{:unresolved, "missing_reference"}, %{} = ref} -> %{ref | guest: nil}
      _ -> nil
    end
  end

  def legacy_ref(_event, _scope), do: nil
end
