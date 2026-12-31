defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.CustomTemplateTypesTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.Component
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Edge.SNMPProtoMapper
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.Events.CustomTemplates
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.CustomTemplateModal

  @moduletag :db_free

  test "a new custom template OID offers only data types the agent protocol can encode" do
    socket = Component.assign(%Socket{}, :custom_template_oids, [])
    {:noreply, socket} = CustomTemplates.handle_event("add_template_oid", %{}, socket)

    html =
      render_component(&CustomTemplateModal.custom_template_modal/1,
        form: Component.to_form(%{}, as: :custom_template),
        oids: socket.assigns.custom_template_oids
      )

    types =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("select[name*='data_type'] option")
      |> LazyHTML.attribute("value")

    assert "gauge" in types
    assert Enum.filter(types, &(SNMPProtoMapper.data_type(&1) == :SNMP_DATA_TYPE_UNSPECIFIED)) == []
  end
end
