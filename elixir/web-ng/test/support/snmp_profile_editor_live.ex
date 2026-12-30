defmodule ServiceRadarWebNGWeb.Settings.SNMPProfileEditorLive do
  @moduledoc "Mounts the SNMP editor components and their event handlers without loading the inventory."

  use Phoenix.LiveView

  alias AshPhoenix.Form
  alias ServiceRadar.Identity.User
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Events
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.CustomTemplateModal
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.ProfilesPanel
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.TargetModal
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.TemplateBrowserModal

  @impl true
  def mount(_params, session, socket) do
    user = %User{id: Ecto.UUID.generate(), role: session["role"] || :admin, status: :active}
    scope = Scope.for_user(user)
    editing = session["editing_template"]

    socket =
      assign(socket,
        current_scope: scope,
        selected_profile: %{id: Ecto.UUID.generate()},
        show_template_browser: false,
        show_custom_template_modal: false,
        editing_custom_template: nil,
        show_target_modal: false,
        custom_templates: session["templates"] || []
      )

    socket =
      if editing do
        ash_form =
          Form.for_update(editing, :update,
            domain: ServiceRadar.SNMPProfiles,
            scope: scope,
            as: "custom_template"
          )

        assign(socket,
          show_custom_template_modal: true,
          editing_custom_template: editing,
          ash_custom_template_form: ash_form,
          custom_template_form: to_form(ash_form),
          custom_template_oids: Enum.map(editing.oids || [], &OidRows.new/1)
        )
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  defdelegate handle_event(event, params, socket), to: Events

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <ProfilesPanel.profiles_panel profiles={[]} />
      <TargetModal.target_modal
        :if={@show_target_modal}
        form={@target_form}
        target_oids={@target_oids}
      />
      <TemplateBrowserModal.template_browser_modal
        :if={@show_template_browser}
        search={@template_search}
        selected_vendor={@selected_vendor}
        custom_templates={@custom_templates}
        can_edit={@can_edit_templates}
        add_to_target={@show_target_modal}
      />
      <CustomTemplateModal.custom_template_modal
        :if={@show_custom_template_modal}
        form={@custom_template_form}
        oids={@custom_template_oids}
        editing={@editing_custom_template}
      />
    </div>
    """
  end
end
