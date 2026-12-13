defmodule ServiceRadarWebNGWeb.CameraLive.RecordingEvidenceComponents do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  attr :evidence, :map, required: true
  attr :id, :string, required: true
  attr :compact, :boolean, default: false

  def status(assigns) do
    ~H"""
    <span
      :if={@evidence && @evidence.state != :empty}
      id={@id}
      data-coverage={@evidence.state}
      title={detail(@evidence)}
      class={[
        "mt-1 flex w-fit max-w-full items-center gap-1 rounded-md border px-1.5 py-0.5 text-[11px] font-medium leading-4",
        secured?(@evidence) && "border-sr-brand/35 bg-sr-brand/10 text-sr-ink",
        !secured?(@evidence) && "border-sr-line text-sr-muted"
      ]}
    >
      <.icon
        :if={secured?(@evidence)}
        name="hero-shield-check"
        class="size-3.5 shrink-0 text-sr-brand"
      />
      <span>{label(@evidence)}</span>
      <span :if={!@compact && secured?(@evidence)} class="font-normal text-sr-muted">
        · {block_count(@evidence.total)}
      </span>
    </span>
    """
  end

  attr :latest, :boolean, default: false
  attr :profile, :string, required: true

  def receipt(assigns) do
    ~H"""
    <span
      data-role="recording-receipt"
      title={receipt_title(@profile, @latest)}
      class="inline-flex items-center gap-1 text-[10px] font-medium leading-4 text-sr-ink"
    >
      <.icon
        :if={@profile == "production"}
        name="hero-shield-check"
        class="size-3.5 shrink-0 text-sr-brand"
      />
      {receipt_label(@profile, @latest)}
    </span>
    """
  end

  attr :evidence, :map, required: true
  attr :anchored, :boolean, required: true

  def rail(assigns) do
    ~H"""
    <div
      :if={@evidence && @evidence.bands != []}
      id="camera-timeline-receipt-track"
      aria-hidden="true"
      class={[
        "pointer-events-none absolute bottom-0.5 left-[21px] w-[3px] overflow-hidden",
        if(@anchored, do: "top-3", else: "top-0.5")
      ]}
    >
      <span
        :for={band <- @evidence.bands}
        class={[
          "absolute inset-x-0",
          if(@evidence.profile == "test", do: "bg-sr-muted", else: "bg-sr-brand")
        ]}
        style={"top: #{band.top}%; height: #{band.height}%"}
      ></span>
    </div>
    """
  end

  attr :evidence, :map, required: true

  def holds_summary(assigns) do
    ~H"""
    <div
      :if={@evidence && @evidence.state != :empty}
      id="camera-timeline-holds-coverage"
      class="rounded-lg border border-sr-line bg-sr-canvas px-3 py-2"
    >
      <.status evidence={@evidence} id="camera-timeline-holds-status" compact />
      <p class="mt-1.5 text-xs leading-5 text-sr-muted">{detail(@evidence)}</p>
      <p class="mt-1 text-xs leading-5 text-sr-muted">
        Placing a hold preserves footage without changing its receipt status.
      </p>
    </div>
    """
  end

  defp receipt_label("production", true), do: "Integrity · Latest available block secured"
  defp receipt_label("production", false), do: "Secured by Integrity"
  defp receipt_label(_, true), do: "Integrity · Test receipt for latest block"
  defp receipt_label(_, false), do: "Integrity · Test receipt"

  defp receipt_title("production", true), do: "Integrity has a signed receipt for the latest available block."
  defp receipt_title("production", false), do: "Integrity has a signed receipt for this block."
  defp receipt_title(_, _), do: "This receipt was issued in the Integrity test environment."

  defp secured?(%{state: :secured, profile: "production"}), do: true
  defp secured?(_), do: false

  defp block_count(1), do: "1 block"
  defp block_count(n), do: "#{n} blocks"
  defp label(%{state: :checking}), do: "Checking Integrity…"
  defp label(%{profile: "test", covered: 1, total: 1}), do: "Integrity · Test receipt"

  defp label(%{profile: "test", covered: n, total: total}) when n > 0,
    do: "Integrity · Test receipts for #{n} of #{block_count(total)}"

  defp label(%{state: :none, profile: "test"}), do: "Integrity · No test receipts"
  defp label(%{state: :secured, profile: "production"}), do: "Secured by Integrity"

  defp label(%{state: :partial, profile: "production", covered: n, total: total}),
    do: "Integrity · #{n} of #{total} secured"

  defp label(%{state: :none}), do: "No confirmed Integrity receipts"
  defp label(%{state: :too_large}), do: "Integrity · Select a shorter range"
  defp label(_), do: "Integrity unavailable"

  defp detail(%{state: :checking}), do: "Checking signed receipts for the timeline window."
  defp detail(%{state: :unavailable}), do: "Could not check the signed receipts for this view."
  defp detail(%{state: :too_large}), do: "Select a shorter range to check signed receipts."

  defp detail(%{profile: "test", covered: n, total: total}) do
    "Test environment. Receipts cover #{n} of #{block_count(total)} in this window. Gaps and live video are excluded. Production protections do not apply."
  end

  defp detail(%{covered: n, total: total}) do
    "Signed receipts cover #{n} of #{block_count(total)} in the timeline window. Gaps and live video are excluded."
  end
end
