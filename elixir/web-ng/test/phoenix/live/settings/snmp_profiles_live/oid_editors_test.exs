defmodule ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.OidEditorsTest do
  use ExUnit.Case, async: false

  import Phoenix.ConnTest, only: [build_conn: 0]
  import Phoenix.LiveViewTest

  alias ServiceRadarWebNGWeb.Settings.SNMPProfileEditorLive
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.OidRows
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.CustomTemplateModal
  alias ServiceRadarWebNGWeb.Settings.SNMPProfilesLive.Index.View.TargetModal

  @moduletag :db_free
  @endpoint ServiceRadarWebNGWeb.Endpoint

  setup_all do
    {:ok, _apps} = Application.ensure_all_started([:phoenix_pubsub, :phoenix_live_view])
    :ok
  end

  test "the profile list opens a searchable catalog without target-only actions" do
    view = editor()
    view |> element("#snmp-oid-templates") |> render_click()
    assert has_element?(view, "#template_browser_modal", "System Uptime")
    refute has_element?(view, "button[phx-click=add_template_oids]")

    search(view, "INTERFACE COUNTERS")
    assert has_element?(view, "#template_browser_modal", "Interface Counters")
    refute has_element?(view, "#template_browser_modal", "System Uptime")

    search(view, "")
    assert has_element?(view, "#template_browser_modal", "System Uptime")
  end

  test "search filters custom descriptions and distinguishes no matches from an empty catalog" do
    template = %{
      id: Ecto.UUID.generate(),
      name: "Pressure",
      description: "Intake gauges",
      vendor: "custom",
      category: "other",
      oids: []
    }

    view = editor([template])
    view |> element("#snmp-oid-templates") |> render_click()
    view |> element("button", "Custom") |> render_click()

    search(view, "INTAKE")
    assert has_element?(view, "#template_browser_modal", "Pressure")

    search(view, "outlet")
    refute has_element?(view, "#template_browser_modal", "Pressure")
    assert has_element?(view, "#template_browser_modal", "No templates found")
    refute has_element?(view, "#template_browser_modal", "No custom templates yet")
  end

  for {kind, open_event, add_event, modal} <- [
        {"template", "open_custom_template_modal", "add_template_oid", "#custom_template_modal"},
        {"target", "open_target_modal", "add_oid", "#target_modal"}
      ] do
    test "#{kind} keeps the selected type and mode through form changes" do
      view = editor()
      render_hook(view, unquote(open_event))
      modal = unquote(modal)
      view |> element("#{modal} button[phx-click=#{unquote(add_event)}]") |> render_click()

      change_select(view, modal, "data_type", "counter")
      change_select(view, modal, "mode", "walk")

      assert has_element?(view, "#{modal} select[name*='data_type'] option[value=counter][selected]")
      assert has_element?(view, "#{modal} select[name*='mode'] option[value=walk][selected]")
    end
  end

  test "a profile manager without template write access can browse but cannot copy or create templates" do
    {:ok, view, _} = live_isolated(build_conn(), SNMPProfileEditorLive, session: %{"role" => :operator})
    view |> element("#snmp-oid-templates") |> render_click()
    assert has_element?(view, "#template_browser_modal", "System Uptime")
    refute has_element?(view, "button[phx-click=copy_template_to_custom]")
    view |> element("button", "Custom") |> render_click()
    refute has_element?(view, "button[phx-click=open_custom_template_modal]")
  end

  test "removing an earlier row preserves the remaining inputs through an invalid submit" do
    view = editor()
    view |> element("#snmp-oid-templates") |> render_click()
    view |> element("button", "Custom") |> render_click()
    view |> element("button[phx-click=open_custom_template_modal]") |> render_click()
    for _ <- 1..2, do: view |> element("button[phx-click=add_template_oid]") |> render_click()

    [first, second] =
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[data-role=oid-row]") |> LazyHTML.attribute("id")

    key = String.replace_prefix(second, "oid-row-", "")
    fields = %{"oid" => ".1.3.6.1.2.1.2.2.1.10", "mode" => "walk", "data_type" => "counter", "delta" => "true"}
    view |> form("#snmp-template-form", %{"oids" => %{key => fields}}) |> render_change()
    view |> element("##{first} button[phx-click=remove_template_oid]") |> render_click()

    # The name is still missing. Preserve the last edit even when submit beats a debounced change.
    view |> form("#snmp-template-form", %{"oids" => %{key => %{"name" => "intake"}}}) |> render_submit()
    refute has_element?(view, "##{first}")
    assert has_element?(view, "##{second}-name[value=intake]")
    assert has_element?(view, "##{second}-data-type option[value=counter][selected]")
    assert has_element?(view, "##{second}-mode option[value=walk][selected]")
    assert has_element?(view, "##{second}-delta[checked]")
  end

  test "the editors put the resolved object and instance before the numeric OID without changing the poll name" do
    row =
      %{"oid" => ".1.3.6.1.2.1.2.2.1.8.42", "name" => "operatorLabel", "data_type" => "float"}
      |> OidRows.new()
      |> Map.put("catalog_entry", %{module: "EXAMPLE-MIB", name: "portState", instance: [42]})

    template = Phoenix.Component.to_form(%{}, as: :custom_template)
    target = Phoenix.Component.to_form(%{}, as: :target)

    for html <- [
          render_component(&CustomTemplateModal.custom_template_modal/1, form: template, oids: [row]),
          render_component(&TargetModal.target_modal/1, form: target, target_oids: [row])
        ] do
      doc = LazyHTML.from_fragment(html)

      assert doc |> LazyHTML.query("[data-role=snmp-name]:first-child") |> LazyHTML.text() |> String.trim() ==
               "EXAMPLE-MIB::portState.42"

      assert LazyHTML.attribute(LazyHTML.query(doc, "input[name$='[oid]']"), "value") == [row["oid"]]
      assert LazyHTML.attribute(LazyHTML.query(doc, "input[name$='[name]'][id^=oid-row-]"), "value") == ["operatorLabel"]
      assert LazyHTML.attribute(LazyHTML.query(doc, "select[name$='[data_type]'] option[selected]"), "value") == ["float"]
    end
  end

  test "an unresolved OID stays editable and only a MIB manager gets the upload link" do
    template = Phoenix.Component.to_form(%{}, as: :custom_template)
    row = %{oid: ".1.3.6.1.4.1.32473.8.7"} |> OidRows.new() |> Map.put("catalog_entry", nil)

    for can_upload <- [false, true] do
      html =
        render_component(&CustomTemplateModal.custom_template_modal/1,
          form: template,
          oids: [row],
          can_upload_mibs: can_upload
        )

      doc = LazyHTML.from_fragment(html)

      assert LazyHTML.attribute(LazyHTML.query(doc, "input[name$='[oid]']"), "value") == [row["oid"]]
      links = LazyHTML.attribute(LazyHTML.query(doc, "a[href]"), "href")
      assert "/settings/snmp/mibs" in links == can_upload
    end
  end

  test "an edited template preserves unexposed walk limits and stores only the polling fields" do
    oid = ".1.3.6.1.2.1.2.2.1.5"
    row = OidRows.new(%{oid: oid, name: "speed", max_rows: 37, walk_timeout_seconds: 8, mode: :walk})
    inputs = %{row["key"] => %{"scale" => "0.25", "max_rows" => "12", "key" => "other"}}

    assert [row] |> OidRows.put_inputs(inputs) |> OidRows.to_store() == [
             %{
               "oid" => oid,
               "name" => "speed",
               "scale" => 0.25,
               "data_type" => "gauge",
               "delta" => false,
               "mode" => "walk",
               "max_rows" => 37,
               "walk_timeout_seconds" => 8
             }
           ]
  end

  defp editor(templates \\ []) do
    {:ok, view, _} = live_isolated(build_conn(), SNMPProfileEditorLive, session: %{"templates" => templates})
    view
  end

  defp change_select(view, modal, field, value) do
    [name] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#{modal} select[name*='#{field}']")
      |> LazyHTML.attribute("name")

    params = Plug.Conn.Query.decode(URI.encode_query(%{name => value}))
    view |> form("#{modal} form[phx-change]", params) |> render_change()
  end

  defp search(view, text), do: view |> form("#template-search-form", %{"search" => text}) |> render_change()
end
