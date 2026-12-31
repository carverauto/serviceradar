defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Events.CustomTemplates do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias AshPhoenix.Form
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Data
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows

  def handle_event("open_custom_template_modal", _params, socket) do
    scope = socket.assigns.current_scope

    ash_form =
      Form.for_create(SNMPOIDTemplate, :create, domain: ServiceRadar.SNMPProfiles, scope: scope, as: "custom_template")

    {:noreply,
     socket
     |> assign(:show_custom_template_modal, true)
     |> assign(:custom_template_form, to_form(ash_form))
     |> assign(:custom_template_oids, [])
     |> assign(:editing_custom_template, nil)
     |> assign(:ash_custom_template_form, ash_form)}
  end

  def handle_event("edit_custom_template", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Ash.get(SNMPOIDTemplate, id, scope: scope) do
      {:ok, template} ->
        ash_form =
          Form.for_update(template, :update, domain: ServiceRadar.SNMPProfiles, scope: scope, as: "custom_template")

        oids = Enum.map(template.oids || [], &OidRows.new/1)

        {:noreply,
         socket
         |> assign(:show_custom_template_modal, true)
         |> assign(:custom_template_form, to_form(ash_form))
         |> assign(:custom_template_oids, oids)
         |> assign(:editing_custom_template, template)
         |> assign(:ash_custom_template_form, ash_form)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Template not found")}
    end
  end

  def handle_event("close_custom_template_modal", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_custom_template_modal, false)
     |> assign(:custom_template_form, nil)
     |> assign(:custom_template_oids, [])
     |> assign(:editing_custom_template, nil)
     |> assign(:ash_custom_template_form, nil)}
  end

  def handle_event("validate_custom_template", %{"custom_template" => template} = params, socket) do
    ash_form = Form.validate(socket.assigns.ash_custom_template_form, template)

    {:noreply,
     socket
     |> assign(:custom_template_oids, OidRows.put_inputs(socket.assigns.custom_template_oids, params["oids"]))
     |> assign(:custom_template_form, to_form(ash_form))
     |> assign(:ash_custom_template_form, ash_form)}
  end

  def handle_event("save_custom_template", %{"custom_template" => template} = params, socket) do
    oids = OidRows.put_inputs(socket.assigns.custom_template_oids, params["oids"])
    socket = assign(socket, :custom_template_oids, oids)
    vendor = if socket.assigns.editing_custom_template, do: socket.assigns.editing_custom_template.vendor, else: "custom"
    params = Map.merge(template, %{"oids" => OidRows.to_store(oids), "vendor" => vendor})

    ash_form = Form.validate(socket.assigns.ash_custom_template_form, params)

    case Form.submit(ash_form, params: params) do
      {:ok, template} ->
        action = if socket.assigns.editing_custom_template, do: "updated", else: "created"

        {:noreply,
         socket
         |> assign(:show_custom_template_modal, false)
         |> assign(:custom_template_form, nil)
         |> assign(:custom_template_oids, [])
         |> assign(:editing_custom_template, nil)
         |> assign(:ash_custom_template_form, nil)
         |> Data.reload_templates()
         |> put_flash(:info, "Template #{action}: #{template.name}")}

      {:error, ash_form} ->
        {:noreply,
         socket
         |> assign(:custom_template_form, to_form(ash_form))
         |> assign(:ash_custom_template_form, ash_form)
         |> put_flash(:error, "Failed to save template")}
    end
  end

  def handle_event("delete_custom_template", %{"id" => id}, socket) do
    scope = socket.assigns.current_scope

    case Ash.get(SNMPOIDTemplate, id, scope: scope) do
      {:ok, template} ->
        case Ash.destroy(template, scope: scope) do
          :ok ->
            {:noreply,
             socket
             |> Data.reload_templates()
             |> put_flash(:info, "Template deleted: #{template.name}")}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, "Failed to delete template")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Template not found")}
    end
  end

  def handle_event("add_template_oid", _params, socket),
    do: {:noreply, update(socket, :custom_template_oids, &(&1 ++ [OidRows.new()]))}

  def handle_event("remove_template_oid", %{"key" => key}, socket),
    do: {:noreply, update(socket, :custom_template_oids, &OidRows.remove(&1, key))}
end
