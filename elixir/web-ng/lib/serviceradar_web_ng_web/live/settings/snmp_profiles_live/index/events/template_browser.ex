defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Events.TemplateBrowser do
  @moduledoc false
  use ServiceRadarWebNGWeb, :live_view

  alias ServiceRadar.SNMPProfiles.BuiltinTemplates
  alias ServiceRadar.SNMPProfiles.SNMPOIDTemplate
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Data
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Templates

  def handle_event("open_template_browser", _params, socket) do
    {:noreply,
     socket
     |> assign(:show_template_browser, true)
     |> assign(:can_edit_templates, Ash.can?({SNMPOIDTemplate, :create}, socket.assigns.current_scope))
     |> assign(:template_search, "")
     |> assign(:selected_vendor, "standard")}
  end

  def handle_event("close_template_browser", _params, socket) do
    {:noreply, assign(socket, :show_template_browser, false)}
  end

  def handle_event("select_vendor", %{"vendor" => vendor}, socket) do
    {:noreply, assign(socket, :selected_vendor, vendor)}
  end

  def handle_event("search_templates", %{"search" => search}, socket) do
    {:noreply, assign(socket, :template_search, search)}
  end

  def handle_event("add_template_oids", %{"template_id" => id}, socket) do
    case Enum.find(BuiltinTemplates.all_templates(), &(&1.id == id)) do
      nil -> {:noreply, put_flash(socket, :error, "Template not found")}
      template -> add_oids(socket, template)
    end
  end

  def handle_event("add_custom_template_oids", %{"id" => id}, socket) do
    case Ash.get(SNMPOIDTemplate, id, scope: socket.assigns.current_scope) do
      {:ok, template} -> add_oids(socket, template)
      {:error, _} -> {:noreply, put_flash(socket, :error, "Template not found")}
    end
  end

  def handle_event("copy_template_to_custom", %{"template_id" => template_id}, socket) do
    templates = BuiltinTemplates.all_templates()
    scope = socket.assigns.current_scope

    case Enum.find(templates, &(&1.id == template_id)) do
      nil ->
        {:noreply, put_flash(socket, :error, "Template not found")}

      template ->
        oids = template.oids |> Enum.map(&OidRows.new/1) |> OidRows.to_store()

        attrs = %{
          name: "#{template.name} (Copy)",
          description: template.description,
          vendor: "custom",
          category: template.category,
          oids: oids
        }

        case Templates.create_custom_template(scope, attrs) do
          {:ok, custom_template} ->
            {:noreply,
             socket
             |> Data.reload_templates()
             |> assign(:selected_vendor, "custom")
             |> assign(:template_search, "")
             |> put_flash(:info, "Created custom template: #{custom_template.name}")}

          {:error, _reason} ->
            {:noreply, put_flash(socket, :error, "Failed to create custom template")}
        end
    end
  end

  defp add_oids(socket, template) do
    existing = MapSet.new(socket.assigns.target_oids, & &1["oid"])

    rows =
      template.oids
      |> Enum.map(&OidRows.new/1)
      |> Enum.reject(&MapSet.member?(existing, &1["oid"]))

    {:noreply,
     socket
     |> update(:target_oids, &(&1 ++ rows))
     |> assign(:show_template_browser, false)
     |> put_flash(:info, "Added #{length(rows)} OID(s) from #{template.name}")}
  end
end
