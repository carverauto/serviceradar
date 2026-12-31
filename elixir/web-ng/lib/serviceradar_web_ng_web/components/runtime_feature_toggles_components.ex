defmodule ServiceRadarWebNGWeb.RuntimeFeatureTogglesComponents do
  @moduledoc """
  Shared UI component for rendering CNPG-backed runtime feature toggle cards
  across Settings pages.

  Displays each toggle's effective state, source badge (`Database override` vs
  `Bootstrap default`), deployment availability warning (when unavailable), a
  live enable/disable toggle button, and a reset-to-default action when an
  explicit database override is active.
  """

  use ServiceRadarWebNGWeb, :html

  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Identity.RBAC
  alias ServiceRadar.Security.RuntimeFeatureSettings
  alias ServiceRadar.Security.RuntimeFeatureSettings.Notifier, as: RuntimeFeatureNotifier
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, default: nil
  attr :toggles, :list, required: true
  attr :writable, :boolean, default: true

  def runtime_feature_toggle_card(assigns) do
    ~H"""
    <section
      id={@id}
      class="rounded-lg border border-sr-line bg-sr-surface p-4 space-y-4"
    >
      <div>
        <h2 class="text-base font-semibold text-sr-ink">{@title}</h2>
        <p :if={@description} class="mt-0.5 text-sm text-sr-muted">{@description}</p>
      </div>

      <div class="divide-y divide-sr-line/70">
        <div
          :for={toggle <- @toggles}
          id={"runtime-toggle-#{toggle.key}"}
          class="flex flex-col gap-3 py-3 first:pt-0 last:pb-0 sm:flex-row sm:items-center sm:justify-between"
        >
          <div class="min-w-0 space-y-1">
            <div class="flex flex-wrap items-center gap-2">
              <span class="text-sm font-medium text-sr-ink">{toggle.label}</span>
              <.ui_badge
                size="sm"
                variant={if(toggle.effective_enabled, do: "success", else: "neutral")}
              >
                {if toggle.effective_enabled, do: "Enabled", else: "Disabled"}
              </.ui_badge>
              <.ui_badge
                size="sm"
                variant={if(toggle.source == "database", do: "info", else: "ghost")}
              >
                {if toggle.source == "database", do: "Database override", else: "Bootstrap default"}
              </.ui_badge>
              <.ui_badge :if={!toggle.availability.available} size="sm" variant="warning">
                Unavailable
              </.ui_badge>
            </div>
            <p :if={toggle.description} class="text-xs text-sr-muted">{toggle.description}</p>
            <p
              :if={!toggle.availability.available and toggle.availability.reason}
              class="text-xs text-warning"
            >
              {toggle.availability.reason}
            </p>
            <p class="text-[11px] text-sr-muted">
              Default: {if toggle.bootstrap_default, do: "enabled", else: "disabled"}
              <span :if={toggle.source == "database"}>
                &middot; Override: {if toggle.db_override, do: "enabled", else: "disabled"}
              </span>
            </p>
          </div>

          <div :if={@writable} class="flex shrink-0 items-center gap-2">
            <.ui_button
              :if={toggle.source == "database"}
              id={"runtime-toggle-#{toggle.key}-reset"}
              type="button"
              size="xs"
              variant="ghost"
              phx-click="reset_runtime_toggle"
              phx-value-key={toggle.key}
            >
              Reset to default
            </.ui_button>
            <.ui_button
              id={"runtime-toggle-#{toggle.key}-switch"}
              type="button"
              size="xs"
              variant={if(toggle_configured_enabled?(toggle), do: "outline", else: "primary")}
              phx-click="set_runtime_toggle"
              phx-value-key={toggle.key}
              phx-value-enabled={if(toggle_configured_enabled?(toggle), do: "false", else: "true")}
            >
              {if toggle_configured_enabled?(toggle), do: "Disable", else: "Enable"}
            </.ui_button>
          </div>
        </div>
      </div>
    </section>
    """
  end

  defp toggle_configured_enabled?(%{db_override: override}) when is_boolean(override), do: override
  defp toggle_configured_enabled?(%{bootstrap_default: default}), do: default == true

  @doc "Subscribes a connected LiveView process to runtime feature toggle change broadcasts."
  @spec subscribe_if_connected(Socket.t()) :: :ok
  def subscribe_if_connected(socket) do
    if Phoenix.LiveView.connected?(socket) and is_pid(Process.whereis(ServiceRadar.PubSub)) do
      Phoenix.PubSub.subscribe(ServiceRadar.PubSub, RuntimeFeatureNotifier.topic())
    end

    :ok
  end

  @doc "Describes toggles for `group`, optionally filtered to a subset of atom keys."
  @spec load_toggles(atom(), [atom()] | nil) :: [map()]
  def load_toggles(group, only_keys \\ nil) do
    toggles = RuntimeFeatureSettingsRuntime.describe_group(group)

    case only_keys do
      keys when is_list(keys) ->
        allowed = MapSet.new(keys, &Atom.to_string/1)
        Enum.filter(toggles, &MapSet.member?(allowed, &1.key))

      _ ->
        toggles
    end
  end

  @doc "Handles a `set_runtime_toggle` LiveView event with fresh RBAC enforcement."
  @spec handle_set_event(
          Socket.t(),
          atom(),
          String.t(),
          String.t(),
          String.t(),
          [atom()] | nil
        ) :: {:noreply, Socket.t()}
  def handle_set_event(socket, group, permission, key, enabled, only_keys \\ nil) do
    case parse_toggle_bool(enabled) do
      {:ok, value} -> update_toggle(socket, group, permission, key, value, only_keys)
      :error -> {:noreply, Phoenix.LiveView.put_flash(socket, :error, "Invalid toggle value.")}
    end
  end

  @doc "Handles a `reset_runtime_toggle` LiveView event with fresh RBAC enforcement."
  @spec handle_reset_event(
          Socket.t(),
          atom(),
          String.t(),
          String.t(),
          [atom()] | nil
        ) :: {:noreply, Socket.t()}
  def handle_reset_event(socket, group, permission, key, only_keys \\ nil) do
    update_toggle(socket, group, permission, key, nil, only_keys)
  end

  defp update_toggle(socket, group, permission, key, value, only_keys) do
    scope = socket.assigns.current_scope

    if RBAC.has_permission?(scope.user, permission, fresh?: true) do
      actor = actor_for_scope(scope)

      case RuntimeFeatureSettings.update_group(group, %{key => value}, actor) do
        {:ok, updated} ->
          RuntimeFeatureSettingsRuntime.put_record(updated)

          {:noreply,
           socket
           |> Phoenix.Component.assign(:runtime_toggles, load_toggles(group, only_keys))
           |> Phoenix.LiveView.put_flash(:info, "Runtime setting updated.")}

        {:error, :forbidden} ->
          {:noreply,
           Phoenix.LiveView.put_flash(
             socket,
             :error,
             "You don't have permission to update this setting."
           )}

        {:error, reason} ->
          {:noreply,
           Phoenix.LiveView.put_flash(
             socket,
             :error,
             "Failed to update setting: #{inspect(reason)}"
           )}
      end
    else
      {:noreply,
       Phoenix.LiveView.put_flash(
         socket,
         :error,
         "You don't have permission to update this setting."
       )}
    end
  end

  defp actor_for_scope(%{user: %{} = user, permissions: %MapSet{} = permissions}) do
    Map.put(user, :permissions, permissions)
  end

  defp actor_for_scope(%{user: %{} = user}), do: user

  defp parse_toggle_bool("true"), do: {:ok, true}
  defp parse_toggle_bool("false"), do: {:ok, false}
  defp parse_toggle_bool(_other), do: :error
end
