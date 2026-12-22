defmodule ServiceRadarWebNGWeb.CameraLive.RecordingEvidenceComponents do
  @moduledoc false
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNG.CameraRecordingEvidence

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
        secured?(@evidence) && "border-sr-brand/40 bg-sr-brand/15 text-sr-ink",
        partial_production?(@evidence) && "border-sr-brand/30 bg-sr-brand/5 text-sr-ink",
        test_covered?(@evidence) && "border-amber-500/35 bg-amber-500/10 text-sr-ink",
        !covered?(@evidence) && "border-sr-line text-sr-muted"
      ]}
    >
      <.icon
        :if={covered?(@evidence)}
        name="hero-lock-closed"
        class={[
          "size-3.5 shrink-0",
          if(test_profile?(@evidence), do: "text-amber-400", else: "text-sr-brand")
        ]}
      />
      <span>{label(@evidence)}</span>
      <span :if={!@compact && secured?(@evidence)} class="font-normal text-sr-muted">
        · {block_count(@evidence.total)}
      </span>
    </span>
    """
  end

  attr :profile, :string, required: true
  attr :live, :boolean, default: false

  def camera_lock(assigns) do
    ~H"""
    <span
      data-role="camera-integrity-lock"
      data-profile={@profile}
      title={camera_lock_title(@profile, @live)}
      aria-label={camera_lock_title(@profile, @live)}
      class={[
        "inline-flex size-4 shrink-0 items-center justify-center rounded border",
        if(@profile == "production",
          do: "border-sr-brand/40 bg-sr-brand/15 text-sr-brand",
          else: "border-amber-500/40 bg-amber-500/15 text-amber-400"
        )
      ]}
    >
      <.icon name="hero-lock-closed" class="size-2.5 shrink-0" />
    </span>
    """
  end

  attr :profile, :string, required: true

  def clip_lock(assigns) do
    ~H"""
    <span
      data-role="clip-integrity-lock"
      data-profile={@profile}
      title={receipt_title(@profile, false)}
      aria-label={receipt_title(@profile, false)}
      class={[
        "absolute right-1 bottom-1 inline-flex items-center gap-0.5 rounded border px-1 py-0.5",
        "text-[9px] font-medium leading-none backdrop-blur-xs",
        if(@profile == "production",
          do: "border-sr-brand/50 bg-black/75 text-sr-brand",
          else: "border-amber-400/50 bg-black/75 text-amber-300"
        )
      ]}
    >
      <.icon name="hero-lock-closed" class="size-2.5 shrink-0" />
      <span :if={@profile != "production"}>Test</span>
    </span>
    """
  end

  attr :latest, :boolean, default: false
  attr :profile, :string, required: true

  def receipt(assigns) do
    ~H"""
    <span
      data-role="recording-receipt"
      data-profile={@profile}
      title={receipt_title(@profile, @latest)}
      class="inline-flex items-center gap-1 text-[10px] font-medium leading-4 text-sr-ink"
    >
      <.icon
        name="hero-lock-closed"
        class={[
          "size-3 shrink-0",
          if(@profile == "production", do: "text-sr-brand", else: "text-amber-400")
        ]}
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
        "pointer-events-none absolute bottom-0.5 left-[20px] w-[4px] overflow-hidden",
        if(@anchored, do: "top-3", else: "top-0.5")
      ]}
    >
      <span
        :for={band <- @evidence.bands}
        class={[
          "absolute inset-x-0 rounded-full",
          if(@evidence.profile == "test", do: "bg-amber-400/85", else: "bg-sr-brand")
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

  defp camera_lock_title("production", true),
    do: "Integrity has signed receipts for recorded footage on this camera (live frames are not covered until sealed)."

  defp camera_lock_title("production", false), do: "Integrity has signed receipts for recorded footage on this camera."

  defp camera_lock_title(_, true),
    do:
      "Integrity test receipts exist for recorded footage on this camera (test environment; live frames are not covered)."

  defp camera_lock_title(_, false),
    do: "Integrity test receipts exist for recorded footage on this camera (test environment)."

  defp receipt_label("production", true), do: "Integrity · Latest available block secured"
  defp receipt_label("production", false), do: "Secured by Integrity"
  defp receipt_label(_, true), do: "Integrity · Test receipt for latest block"
  defp receipt_label(_, false), do: "Integrity · Test receipt"

  defp receipt_title("production", true), do: "Integrity has a signed receipt for the latest available block."
  defp receipt_title("production", false), do: "Integrity has a signed receipt for this block."
  defp receipt_title(_, _), do: "This receipt was issued in the Integrity test environment."

  defp covered?(evidence), do: CameraRecordingEvidence.covered?(evidence)
  defp secured?(%{state: :secured, profile: "production"}), do: true
  defp secured?(_), do: false
  defp partial_production?(%{state: :partial, profile: "production", covered: n}) when n > 0, do: true
  defp partial_production?(_), do: false
  defp test_covered?(%{state: :test, profile: "test", covered: n}) when n > 0, do: true
  defp test_covered?(_), do: false
  defp test_profile?(%{profile: "test"}), do: true
  defp test_profile?(_), do: false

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
