defmodule ServiceRadarWebNGWeb.EventLive.Show.Details do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.EventLive.Show.Presentation

  @additional_timestamp_keys MapSet.new(~w(updated_at))

  attr(:event, :map, required: true)
  attr(:timezone, :string, required: true)

  def event_details(assigns) do
    # Scalars only — no raw JSON blobs. Nested payloads live in context or raw toggle.
    skip =
      MapSet.new(~w(
        id event_id severity severity_id time event_timestamp timestamp host source
        short_message message activity_name activity_id class_uid category_uid type_uid
        class_name category_name type_name log_provider log_name log_level level
        status status_detail status_id status_code created_at actor raw_data unmapped
        metadata observables device src_endpoint dst_endpoint enrichment
      ))

    facts =
      assigns.event
      |> Enum.flat_map(fn
        {key, value} when is_binary(key) ->
          if MapSet.member?(skip, key) do
            []
          else
            case value do
              v when v in [nil, "", []] ->
                []

              %{} = map ->
                if empty_structure?(map), do: [], else: []

              list when is_list(list) ->
                []

              v when is_boolean(v) ->
                [%{label: Presentation.field_label(key), value: to_string(v), mono?: false}]

              v when is_number(v) ->
                [%{label: Presentation.field_label(key), value: to_string(v), mono?: true}]

              v when is_binary(v) ->
                if looks_like_json?(v) do
                  []
                else
                  [
                    %{
                      key: key,
                      label: Presentation.field_label(key),
                      value: v,
                      mono?: String.length(v) > 24,
                      timestamp?: MapSet.member?(@additional_timestamp_keys, key)
                    }
                  ]
                end

              _ ->
                []
            end
          end

        _ ->
          []
      end)
      |> Enum.sort_by(& &1.label)

    assigns = assign(assigns, :facts, facts)

    ~H"""
    <div
      :if={@facts != []}
      class="overflow-hidden rounded-sr-surface border border-sr-line bg-sr-surface shadow-sr-surface"
    >
      <div class="border-b border-sr-line bg-sr-subtle/30 px-4 py-2.5">
        <span class="font-sans text-xs font-medium uppercase tracking-wide text-sr-muted">
          Additional fields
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
            id={"event-additional-#{String.replace(fact.key, "_", "-")}-time"}
            value={fact.value}
            timezone={@timezone}
            style={:full}
            fallback="—"
            class="break-all font-mono text-[13px] tracking-tight text-sr-ink"
          />
          <span
            :if={not Map.get(fact, :timestamp?, false)}
            class={[
              "break-all text-sm text-sr-ink",
              fact.mono? && "font-mono text-[13px] tracking-tight"
            ]}
          >
            {fact.value}
          </span>
        </div>
      </div>
    </div>
    """
  end

  attr :event, :map, required: true
  attr :open?, :boolean, default: false

  def event_raw_toggle(assigns) do
    json =
      case assigns.event do
        %{} = event ->
          event
          |> Map.delete("source_device_uid")
          |> Jason.encode!(pretty: true)

        _ ->
          ""
      end

    assigns = assign(assigns, :json, json)

    ~H"""
    <div class="overflow-hidden rounded-sr-surface border border-dashed border-sr-line/80 bg-sr-surface/60">
      <div class="flex flex-wrap items-center justify-between gap-2 px-4 py-2.5">
        <span class="font-sans text-xs font-medium text-sr-muted">
          Technical payload
        </span>
        <div class="flex items-center gap-1.5">
          <.ui_button
            :if={@open?}
            type="button"
            size="xs"
            variant="ghost"
            phx-click="copy_json"
          >
            Copy JSON
          </.ui_button>
          <.ui_button type="button" size="xs" variant="outline" phx-click="toggle_raw_json">
            {if @open?, do: "Hide raw event", else: "Show raw event"}
          </.ui_button>
        </div>
      </div>
      <div :if={@open?} class="border-t border-sr-line px-4 py-3">
        <pre class="max-h-80 overflow-auto rounded-sr-control border border-sr-line bg-sr-subtle/30 p-3 font-mono text-[11px] leading-relaxed text-sr-ink/90 selection:bg-sr-brand/25">{@json}</pre>
      </div>
    </div>
    """
  end

  defp looks_like_json?(value) when is_binary(value) do
    trimmed = String.trim(value)
    String.starts_with?(trimmed, "{") or String.starts_with?(trimmed, "[")
  end

  defp empty_structure?(%{} = map) do
    map
    |> Map.values()
    |> Enum.all?(fn
      nil -> true
      "" -> true
      %{} = nested -> empty_structure?(nested)
      list when is_list(list) -> list == [] or Enum.all?(list, &empty_structure?/1)
      _ -> false
    end)
  end

  defp empty_structure?(list) when is_list(list) do
    list == [] or Enum.all?(list, &empty_structure?/1)
  end

  defp empty_structure?(nil), do: true
  defp empty_structure?(""), do: true
  defp empty_structure?(_), do: false
end
