defmodule ServiceRadarWebNGWeb.NcmLive.ProfileEvents do
  @moduledoc """
  Event handlers for NCM backup profile creation and external Wasm NCM
  cut-over precedence (`supersede_external_ncm`).
  """

  import Phoenix.LiveView, only: [put_flash: 3]

  alias ServiceRadarWebNG.Ncm
  alias ServiceRadarWebNG.RBAC
  alias ServiceRadarWebNGWeb.NcmLive.Events
  alias ServiceRadarWebNGWeb.NcmLive.Forms

  def handle_save_profile(params, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      attrs = %{
        name: params["name"],
        target_query: params["target_query"],
        vendor_syntax: params["vendor_syntax"] || "cisco_ios",
        transport: params["transport"] || "ssh",
        schedule_cron: params["schedule_cron"] || "0 */6 * * *",
        supersede_external_ncm: params["supersede_external_ncm"] in [true, "true", "on"]
      }

      case Ncm.create_profile(scope, attrs) do
        {:ok, _profile} ->
          {:noreply,
           socket
           |> put_flash(:info, "Backup profile saved")
           |> Events.load_tab_async("profiles")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to save profile: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end

  def handle_toggle_supersede_external_ncm(id, enabled_str, socket) do
    scope = socket.assigns.current_scope

    if RBAC.can?(scope, "ncm.scripts.execute") do
      enabled? = enabled_str in [true, "true"]

      case Ncm.update_profile(scope, id, %{supersede_external_ncm: enabled?}) do
        {:ok, _profile} ->
          msg =
            if enabled?,
              do: "Profile now supersedes external NCM imports",
              else: "Profile switched to shadow coexistence mode"

          {:noreply,
           socket
           |> put_flash(:info, msg)
           |> Events.load_tab_async("profiles")}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, "Failed to update profile: #{Forms.format_error(reason)}")}
      end
    else
      {:noreply, put_flash(socket, :error, "Requires ncm.scripts.execute permission")}
    end
  end
end
