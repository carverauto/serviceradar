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
        @evidence.state == :secured && "border-sr-brand/35 bg-sr-brand/10 text-sr-ink",
        @evidence.state != :secured && "border-sr-line text-sr-muted"
      ]}
    >
      <.icon
        :if={@evidence.state == :secured}
        name="hero-shield-check"
        class="size-3.5 shrink-0 text-sr-brand"
      />
      <span>{label(@evidence)}</span>
      <span :if={!@compact && @evidence.state == :secured} class="font-normal text-sr-muted">
        · {block_count(@evidence.total)}
      </span>
    </span>
    """
  end

  attr :latest, :boolean, default: false

  def receipt(assigns) do
    ~H"""
    <span
      data-role="recording-receipt"
      title={
        if(@latest,
          do: "Integrity has a signed receipt for the latest available block.",
          else: "Integrity has a signed receipt for this block."
        )
      }
      class="inline-flex items-center gap-1 text-[10px] font-medium leading-4 text-sr-ink"
    >
      <.icon name="hero-shield-check" class="size-3.5 shrink-0 text-sr-brand" />
      {if @latest, do: "Integrity · Latest available block secured", else: "Secured by Integrity"}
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
        class="absolute inset-x-0 bg-sr-brand"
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

  defp block_count(1), do: "1 block"
  defp block_count(n), do: "#{n} blocks"
  defp label(%{state: :checking}), do: "Checking Integrity…"
  defp label(%{state: :secured}), do: "Secured by Integrity"
  defp label(%{state: :partial, covered: n, total: total}), do: "Integrity · #{n} of #{total} secured"
  defp label(%{state: :none}), do: "No confirmed Integrity receipts"
  defp label(%{state: :too_large}), do: "Integrity · Select a shorter range"
  defp label(_), do: "Integrity unavailable"

  defp detail(%{state: :checking}), do: "Checking signed receipts for the timeline window."
  defp detail(%{state: :unavailable}), do: "Could not check the signed receipts for this view."
  defp detail(%{state: :too_large}), do: "Select a shorter range to check signed receipts."

  defp detail(%{covered: n, total: total}) do
    "Signed receipts cover #{n} of #{block_count(total)} in the timeline window. Gaps and live video are excluded."
  end
end
