defmodule ServiceRadarWebNGWeb.Settings.RecordingLive.StorageComponents do
  @moduledoc """
  The Storage tab: what recordings use on the recorders and in object storage,
  what goes in per day, and what object storage costs.
  """
  use ServiceRadarWebNGWeb, :html

  import ServiceRadarWebNGWeb.Settings.RecordingLive.HealthComponents, only: [format_bytes: 1]

  attr :report, :any, required: true, doc: "the storage report, `nil` while loading, or `:unavailable`"
  attr :members, :list, required: true
  attr :members_loaded?, :boolean, required: true
  attr :price_form, :map, required: true
  attr :can_manage?, :boolean, required: true
  attr :timezone, :string, default: "Etc/UTC"

  def storage_panel(assigns) do
    ~H"""
    <div id="recording-storage-panel" class="space-y-4">
      <p :if={@report == nil} id="storage-loading" class="text-sm text-sr-muted">
        Loading storage figures…
      </p>
      <p
        :if={@report == :unavailable}
        id="storage-unavailable"
        role="alert"
        class="rounded-xl border border-amber-500/40 bg-amber-500/10 p-4 text-sm text-sr-ink"
      >
        Storage figures could not be loaded. Refresh to try again.
      </p>
      <%= if is_map(@report) do %>
        <.object_storage report={@report} timezone={@timezone} />
        <.cost report={@report} price_form={@price_form} can_manage?={@can_manage?} />
      <% end %>
      <.recorders members={@members} loaded?={@members_loaded?} />
    </div>
    """
  end

  attr :report, :map, required: true
  attr :timezone, :string, required: true

  defp object_storage(%{report: %{configured?: false}} = assigns) do
    ~H"""
    <.card id="storage-object" title="Object storage (S3)">
      <p id="storage-object-none" class="text-sm text-sr-muted">
        No object storage is set up, so recordings stay on the recorders.
        <.link patch={~p"/settings/recording?tab=archive"} class="text-sr-ink underline">
          Set up an archive
        </.link>
      </p>
    </.card>
    """
  end

  defp object_storage(assigns) do
    ~H"""
    <.card id="storage-object" title="Object storage (S3)">
      <dl class="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <.stat id="storage-stored" label="Used" value={format_bytes(@report.stored_bytes)}>
          <span :if={@report.oldest_recorded_at}>
            oldest recording
            <.user_time
              id="storage-oldest"
              value={@report.oldest_recorded_at}
              timezone={@timezone}
              style={:date}
            />
          </span>
        </.stat>
        <.stat id="storage-free" label="Free" value={free(@report)}>
          <span :if={@report.limit_bytes}>of {format_bytes(@report.limit_bytes)}</span>
          <.link
            :if={!@report.limit_bytes and !@report.hosted?}
            patch={~p"/settings/recording?tab=retention"}
            class="underline"
          >
            Set a space limit
          </.link>
        </.stat>
        <.stat id="storage-added" label="Going in" value={per_day(@report.added_per_day)}>
          {removed(@report.removed_per_day)}
        </.stat>
        <.stat id="storage-expected" label="Heading for" value={expected(@report.expected_bytes)}>
          {expected_note(@report)}
        </.stat>
      </dl>

      <p
        :if={@report.estimate_incomplete?}
        id="storage-estimate-incomplete"
        class="text-xs text-sr-muted"
      >
        Some cameras have not recorded long enough to estimate. “Heading for” leaves them out.
      </p>

      <.meter
        :if={@report.limit_bytes}
        id="storage-object-meter"
        label="Object storage used"
        used={@report.stored_bytes}
        limit={@report.limit_bytes}
      />

      <p
        :if={@report.queued_bytes > 0 or @report.pinned_bytes > 0}
        id="storage-object-notes"
        class="text-xs text-sr-muted"
      >
        <span :if={@report.queued_bytes > 0}>
          {format_bytes(@report.queued_bytes)} waiting to upload.
        </span>
        <span :if={@report.pinned_bytes > 0}>
          {format_bytes(@report.pinned_bytes)} cannot be deleted (on hold, quarantined, or refused by the provider).
        </span>
      </p>

      <.daily_uploads days={@report.days} />
    </.card>
    """
  end

  attr :days, :list, required: true

  # One series, so the title names it and there is no legend. The table below
  # carries every figure without hovering.
  defp daily_uploads(assigns) do
    assigns =
      assign(assigns,
        peak: assigns.days |> Enum.map(& &1.added_bytes) |> Enum.max(),
        moved?: Enum.any?(assigns.days, &(&1.added_bytes > 0 or &1.removed_bytes > 0))
      )

    ~H"""
    <figure :if={@moved?} id="storage-daily" class="space-y-2">
      <figcaption class="flex items-baseline justify-between gap-2 text-xs text-sr-muted">
        <span class="font-medium text-sr-ink">Uploaded per day, last {length(@days)} days</span>
        <span>highest {format_bytes(@peak)}</span>
      </figcaption>
      <div
        :if={@peak > 0}
        id="storage-daily-bars"
        class="flex h-28 items-end gap-0.5 border-b border-sr-line"
        aria-hidden="true"
      >
        <div :for={day <- @days} class="group relative flex h-full flex-1 items-end justify-center">
          <div
            :if={day.added_bytes > 0}
            class="w-full max-w-6 rounded-t bg-sr-brand group-hover:opacity-80"
            style={"height: max(2px, #{percent(day.added_bytes, @peak)}%)"}
          />
          <div class="pointer-events-none absolute bottom-full z-10 mb-1 hidden whitespace-nowrap rounded-md border border-sr-line bg-sr-surface px-2 py-1 text-[11px] text-sr-ink shadow group-hover:block">
            {day.date}: {format_bytes(day.added_bytes)} in, {format_bytes(day.removed_bytes)} removed
          </div>
        </div>
      </div>
      <div
        :if={@peak > 0}
        class="flex justify-between text-[11px] text-sr-muted"
        aria-hidden="true"
      >
        <span>{List.first(@days).date}</span>
        <span>today (UTC)</span>
      </div>
      <details class="text-xs text-sr-muted">
        <summary class="cursor-pointer">Show as table</summary>
        <table id="storage-daily-table" class="mt-2 w-full max-w-md text-left tabular-nums">
          <thead>
            <tr>
              <th class="py-1 font-medium">Day (UTC)</th>
              <th class="py-1 text-right font-medium">Uploaded</th>
              <th class="py-1 text-right font-medium">Removed</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={day <- Enum.reverse(@days)} class="border-t border-sr-line">
              <td class="py-1">{day.date}</td>
              <td class="py-1 text-right text-sr-ink">{format_bytes(day.added_bytes)}</td>
              <td class="py-1 text-right text-sr-ink">{format_bytes(day.removed_bytes)}</td>
            </tr>
          </tbody>
        </table>
      </details>
    </figure>
    """
  end

  attr :report, :map, required: true
  attr :price_form, :map, required: true
  attr :can_manage?, :boolean, required: true

  # Under a plan the bucket and its price are the plan's, so there is no
  # provider bill to estimate.
  defp cost(%{report: %{configured?: configured?, hosted?: hosted?}} = assigns) when hosted? or not configured?, do: ~H""

  defp cost(assigns) do
    ~H"""
    <.card id="storage-cost" title="Estimated object storage cost">
      <dl :if={@report.cost} class="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
        <.stat id="storage-cost-now" label="At today's size" value={per_month(@report.cost.now)} />
        <.stat
          :if={@report.cost.expected}
          id="storage-cost-expected"
          label="Heading for"
          value={per_month(@report.cost.expected)}
        >
          at {format_bytes(@report.expected_bytes)}
        </.stat>
        <.stat
          :if={@report.cost.growth}
          id="storage-cost-growth"
          label="Added to the bill every month"
          value={"+" <> per_month(@report.cost.growth)}
        >
          {expected_note(@report)}
        </.stat>
      </dl>
      <.form
        for={@price_form}
        id="storage-price-form"
        phx-submit="save_storage_price"
        class="flex flex-wrap items-end gap-3"
      >
        <div class="w-56">
          <.input
            field={@price_form[:price]}
            id="storage-price-input"
            type="text"
            inputmode="decimal"
            label="Price per GB per month (USD)"
            wrapper_class="grid gap-1.5"
            placeholder="0.023"
            disabled={!@can_manage?}
          />
        </div>
        <.ui_button
          :if={@can_manage?}
          id="storage-price-save"
          type="submit"
          variant="outline"
          size="sm"
        >
          Save price
        </.ui_button>
      </.form>
      <p class="text-xs text-sr-muted">
        Copy the price from your storage provider. If it is listed per TB, divide it by 1,000. The estimate covers
        storage only, not requests or downloads, and only what ServiceRadar stored.
      </p>
    </.card>
    """
  end

  attr :members, :list, required: true
  attr :loaded?, :boolean, required: true

  defp recorders(assigns) do
    ~H"""
    <.card id="storage-recorders" title="Recorders">
      <p :if={@members == []} id="storage-recorders-none" class="text-sm text-sr-muted">
        {no_recorders(@loaded?)}
      </p>
      <ul :if={@members != []} class="space-y-4">
        <.recorder
          :for={member <- @members}
          id={member.storage_id}
          name={Map.get(member, :member_name) || member.storage_id}
          live={Map.get(member, :live_status) || %{}}
        />
      </ul>
    </.card>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :live, :map, required: true

  defp recorder(assigns) do
    assigns =
      assign(assigns,
        used: assigns.live[:used_bytes],
        limit: assigns.live[:max_spool_bytes],
        free: assigns.live[:available_bytes]
      )

    ~H"""
    <li id={"storage-recorder-#{@id}"} class="space-y-1.5">
      <div class="flex flex-wrap items-baseline justify-between gap-2 text-sm">
        <span class="font-medium text-sr-ink">{@name}</span>
        <span class="text-sr-muted">{recorder_space(@used, @limit, @free)}</span>
      </div>
      <.meter
        :if={@used && @limit && @limit > 0}
        id={"storage-recorder-meter-#{@id}"}
        label={"Space used on #{@name}"}
        used={@used}
        limit={@limit}
      />
    </li>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true

  defp card(assigns) do
    ~H"""
    <section id={@id} class="rounded-xl border border-sr-line bg-sr-surface p-5 space-y-4">
      <h2 class="text-base font-semibold text-sr-ink">{@title}</h2>
      {render_slot(@inner_block)}
    </section>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, required: true
  slot :inner_block

  defp stat(assigns) do
    ~H"""
    <div id={@id} class="rounded-lg border border-sr-line bg-sr-subtle/30 p-3">
      <dt class="text-xs text-sr-muted">{@label}</dt>
      <dd class="mt-1 text-lg font-semibold text-sr-ink">{@value}</dd>
      <dd :if={@inner_block != []} class="text-xs text-sr-muted">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :used, :integer, required: true
  attr :limit, :integer, required: true

  defp meter(assigns) do
    assigns = assign(assigns, :percent, percent(assigns.used, assigns.limit))

    ~H"""
    <div class="flex items-center gap-3">
      <div
        id={@id}
        class="h-2 w-full overflow-hidden rounded-full bg-sr-line/60"
        role="progressbar"
        aria-label={@label}
        aria-valuemin="0"
        aria-valuemax="100"
        aria-valuenow={@percent}
      >
        <div class="h-full rounded-full bg-sr-brand" style={"width: #{@percent}%"} />
      </div>
      <span class="shrink-0 text-xs tabular-nums text-sr-muted">{@percent}%</span>
    </div>
    """
  end

  defp no_recorders(true), do: "No recorder has stored any footage yet."
  defp no_recorders(false), do: "Recorder figures are not available."

  defp recorder_space(nil, _limit, _free), do: "Not reporting its disk right now"

  defp recorder_space(used, limit, free) do
    Enum.join([
      "#{format_bytes(used)} used",
      limit && " of #{format_bytes(limit)} for recordings",
      free && ", #{format_bytes(free)} free on disk"
    ])
  end

  defp percent(used, limit), do: min(100, round(used * 100 / limit))

  defp per_day(nil), do: "No full day yet"
  defp per_day(bytes), do: format_bytes(bytes) <> " a day"

  defp removed(nil), do: nil
  defp removed(0), do: "nothing removed lately"
  defp removed(bytes), do: format_bytes(bytes) <> " a day removed"

  defp free(%{limit_bytes: nil, hosted?: true}), do: "Set by your plan"
  defp free(%{limit_bytes: nil}), do: "No limit set"
  defp free(report), do: format_bytes(report.free_bytes)

  defp expected(nil), do: "Not known yet"
  defp expected(:growing), do: "Keeps growing"
  defp expected(bytes), do: format_bytes(bytes)

  defp expected_note(%{expected_bytes: nil}), do: nil
  defp expected_note(%{expected_bytes: limit, limit_bytes: limit} = report), do: limit_note(report)
  defp expected_note(%{object_retention_enforced?: false}), do: "no working delete credential, so nothing is deleted"

  defp expected_note(%{expected_bytes: :growing}), do: "recordings are kept forever"
  defp expected_note(_report), do: "once every camera reaches its retention"

  defp limit_note(%{object_retention_enforced?: false}),
    do: "the space limit; then uploads pause (no working delete credential)"

  defp limit_note(%{policy: :reap_oldest}), do: "close to the space limit; the oldest footage is then overwritten"
  defp limit_note(_report), do: "the space limit; then uploads pause"

  defp per_month(amount), do: "$#{Decimal.to_string(amount, :normal)} a month"
end
