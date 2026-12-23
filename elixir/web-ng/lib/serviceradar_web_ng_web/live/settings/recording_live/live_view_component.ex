defmodule ServiceRadarWebNGWeb.Settings.RecordingLive.LiveViewComponent do
  @moduledoc """
  The Live view tab: how many live cameras one person may watch at once.
  """

  use ServiceRadarWebNGWeb, :live_component

  alias AshPhoenix.Form
  alias ServiceRadar.Camera.LiveBudgetSettings

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, Map.take(assigns, [:id, :scope, :can_manage?]))

    cond do
      Map.has_key?(socket.assigns, :form) and socket.assigns.form != nil -> {:ok, socket}
      connected?(socket) -> {:ok, load(socket)}
      true -> {:ok, assign(socket, form: nil, notice: nil)}
    end
  end

  @impl true
  def handle_event("validate_live_budget", %{"live_budget" => params}, socket) do
    form = Form.validate(socket.assigns.form, params)
    {:noreply, assign(socket, form: to_form(form), notice: nil)}
  end

  def handle_event("save_live_budget", %{"live_budget" => params}, socket) do
    case Form.submit(socket.assigns.form, params: params) do
      {:ok, settings} ->
        {:noreply, assign(socket, form: settings_form(settings, socket.assigns.scope), notice: {:info, "Saved."})}

      {:error, form} ->
        {:noreply, assign(socket, form: to_form(form), notice: {:error, "The limit was not saved."})}
    end
  end

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :max_limit, LiveBudgetSettings.max_limit())

    ~H"""
    <div id={@id} class="space-y-4">
      <section class="rounded-xl border border-sr-line bg-sr-surface p-5 space-y-4">
        <h2 class="text-base font-semibold text-sr-ink">Live cameras per person</h2>
        <.form
          :if={@form}
          for={@form}
          id="live-budget-form"
          phx-change="validate_live_budget"
          phx-submit="save_live_budget"
          phx-target={@myself}
          class="flex flex-wrap items-end gap-3"
        >
          <div class="w-56">
            <.input
              field={@form[:per_viewer_live_limit]}
              id="live-budget-limit"
              type="number"
              min="1"
              max={@max_limit}
              label="Live cameras at once"
              wrapper_class="grid gap-1.5"
              disabled={!@can_manage?}
            />
          </div>
          <.ui_button
            :if={@can_manage?}
            id="live-budget-save"
            type="submit"
            variant="outline"
            size="sm"
          >
            Save
          </.ui_button>
        </.form>
        <p :if={@form == nil and @notice == nil} class="text-sm text-sr-muted">Loading…</p>
        <p
          :if={@notice}
          id="live-budget-notice"
          role="status"
          class={["text-sm", if(elem(@notice, 0) == :error, do: "text-rose-400", else: "text-sr-ink")]}
        >
          {elem(@notice, 1)}
        </p>
        <p class="text-xs text-sr-muted">
          Counts every live camera one person has open, across all their tabs and devices. The same camera at the same
          quality counts once. Recording is not counted. Lowering the limit does not stop cameras already playing.
        </p>
      </section>
    </div>
    """
  end

  defp load(socket) do
    scope = socket.assigns.scope

    case LiveBudgetSettings.get_settings(scope: scope) do
      {:ok, settings} ->
        assign(socket, form: settings_form(settings, scope), notice: nil)

      {:error, _reason} ->
        assign(socket, form: nil, notice: {:error, "The live camera limit could not be loaded. Refresh to try again."})
    end
  end

  defp settings_form(settings, scope) do
    limit = if settings, do: settings.per_viewer_live_limit, else: LiveBudgetSettings.default_limit()

    LiveBudgetSettings
    |> Form.for_create(:save,
      domain: ServiceRadar.Camera,
      scope: scope,
      as: "live_budget",
      params: %{"per_viewer_live_limit" => limit}
    )
    |> to_form()
  end
end
