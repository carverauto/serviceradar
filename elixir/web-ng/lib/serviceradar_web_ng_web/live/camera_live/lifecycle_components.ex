defmodule ServiceRadarWebNGWeb.CameraLive.LifecycleComponents do
  @moduledoc """
  Camera lifecycle markup: the "Removed" label a retired camera carries wherever
  its recordings are shown, with its retire time and reason, the removed state a
  stale live link lands on, and the missing marker.
  """
  use ServiceRadarWebNGWeb, :html

  alias ServiceRadarWebNGWeb.CameraLifecycleView

  @doc "A compact \"Removed\" badge for a retired camera."
  attr :id, :string, required: true
  attr :source, :map, required: true
  attr :on_dark, :boolean, default: false

  def removed_badge(assigns) do
    ~H"""
    <span
      :if={CameraLifecycleView.retired?(@source)}
      id={@id}
      data-role="camera-removed-badge"
      title={"Removed: #{CameraLifecycleView.reason_label(@source.retired_reason)}"}
      class={[
        "inline-flex items-center gap-1 rounded-md border border-amber-500/50 bg-amber-500/15 px-1.5 py-0.5 text-[11px] font-semibold",
        if(@on_dark, do: "text-amber-200", else: "text-amber-700 dark:text-amber-200")
      ]}
    >
      <.icon name="hero-archive-box-x-mark" class="size-3" /> Removed
    </span>
    """
  end

  @doc "A compact \"Missing\" badge for a camera its vendor stopped reporting."
  attr :id, :string, required: true
  attr :source, :map, required: true

  def missing_badge(assigns) do
    ~H"""
    <span
      :if={CameraLifecycleView.missing?(@source)}
      id={@id}
      data-role="camera-missing-badge"
      title="Its vendor no longer reports this camera"
      class="inline-flex items-center gap-1 rounded-md border border-zinc-500/50 bg-zinc-500/15 px-1.5 py-0.5 text-[11px] font-semibold text-sr-muted"
    >
      <.icon name="hero-question-mark-circle" class="size-3" /> Missing
    </span>
    """
  end

  @doc "One line saying when and why a retired camera was removed."
  attr :id, :string, required: true
  attr :source, :map, required: true
  attr :timezone, :string, default: "Etc/UTC"
  attr :class, :string, default: nil

  def removed_detail(assigns) do
    ~H"""
    <p
      :if={CameraLifecycleView.retired?(@source)}
      id={@id}
      data-role="camera-removed-detail"
      class={["text-[11px] text-amber-700 dark:text-amber-200", @class]}
    >
      Removed
      <.user_time
        id={"#{@id}-retired-at"}
        value={@source.retired_at}
        timezone={@timezone}
        style={:compact}
      /> because {CameraLifecycleView.reason_label(@source.retired_reason)}.
    </p>
    """
  end

  @doc """
  The removed-camera notice: when and why the camera was removed, and (for a
  user who may view recordings) the way to its retained recordings. `retired`
  is `%{at: DateTime.t(), reason: String.t()}`.
  """
  attr :id, :string, required: true
  attr :retired, :map, required: true
  attr :timezone, :string, default: "Etc/UTC"
  attr :recordings_path, :string, default: nil
  attr :recordings_event, :string, default: nil
  attr :class, :string, default: nil
  attr :on_dark, :boolean, default: false

  def removed_notice(assigns) do
    ~H"""
    <div
      id={@id}
      role="status"
      data-role="camera-removed-notice"
      class={[
        "flex flex-col items-start gap-2 rounded-lg border border-amber-500/40 bg-amber-500/10 px-4 py-3 text-left text-sm",
        if(@on_dark, do: "text-zinc-100", else: "text-sr-ink"),
        @class
      ]}
    >
      <div class="flex items-center gap-2 font-semibold">
        <.icon
          name="hero-archive-box-x-mark"
          class={[
            "size-5",
            if(@on_dark, do: "text-amber-400", else: "text-amber-700 dark:text-amber-400")
          ]}
        />
        <span>This camera was removed</span>
      </div>
      <p class={["text-xs", if(@on_dark, do: "text-zinc-400", else: "text-sr-muted")]}>
        Removed
        <.user_time
          id={"#{@id}-retired-at"}
          value={@retired.at}
          timezone={@timezone}
          style={:compact}
        />
        because {CameraLifecycleView.reason_label(@retired.reason)}. It has no live view; its recordings stay available until retention removes them.
      </p>
      <.link
        :if={@recordings_path}
        id={"#{@id}-recordings-link"}
        navigate={@recordings_path}
        class="sr-ops-button text-xs"
      >
        View retained recordings
      </.link>
      <button
        :if={is_nil(@recordings_path) and @recordings_event}
        id={"#{@id}-recordings-link"}
        type="button"
        phx-click={@recordings_event}
        phx-value-mode="timeline"
        class="sr-ops-button text-xs"
      >
        View retained recordings
      </button>
    </div>
    """
  end
end
