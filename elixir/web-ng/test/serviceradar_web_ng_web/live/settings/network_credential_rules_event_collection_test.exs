defmodule ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollectionTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [assign: 2, to_form: 2]
  import Phoenix.LiveViewTest

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadar.Plugins.IntegrationCatalog
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive
  alias ServiceRadarWebNGWeb.Settings.NetworkCredentialRulesLive.EventCollection

  @moduletag :db_free

  @repo_root Path.expand("../../../../../..", __DIR__)

  defp profile(default) do
    %{
      "provisioning" => %{
        "consumers" => [
          %{"params" => %{"host" => %{"$source" => "rule", "field" => "id"}}},
          %{
            "params" => %{
              "collect_events" => %{
                "$source" => "metadata",
                "key" => "collect_events",
                "type" => "boolean",
                "default" => default
              }
            }
          }
        ]
      }
    }
  end

  @unsupported %{"provisioning" => %{"consumers" => [%{"params" => %{}}]}}

  # The plugin runtime reads these spellings of a boolean from rule metadata, so
  # the form must show what the plugin would do rather than reset it on save.
  @cases [
    {true, true},
    {"true", true},
    {"on", true},
    {"1", true},
    {1, true},
    {false, false},
    {"false", false},
    {"off", false},
    {"0", false},
    {0, false}
  ]

  test "shows the value the plugin reads, and the manifest default when there is none" do
    for default <- [true, false] do
      profile = profile(default)

      for {stored, expected} <- @cases do
        assert EventCollection.form_value(%{"collect_events" => stored}, profile) == expected,
               "stored #{inspect(stored)} with default #{default}"

        assert EventCollection.put_metadata(%{"rtsp_port" => 8554}, profile, %{"collect_events" => stored}) ==
                 %{"rtsp_port" => 8554, "collect_events" => expected}
      end

      for metadata <- [%{}, %{"collect_events" => "maybe"}, %{"collect_events" => nil}] do
        assert EventCollection.form_value(metadata, profile) == default
        assert EventCollection.put_metadata(%{}, profile, metadata) == %{"collect_events" => default}
      end

      assert EventCollection.put_form_default(%{}, profile) == %{"collect_events" => default}

      assert EventCollection.put_form_default(%{"collect_events" => "false"}, profile) ==
               %{"collect_events" => "false"}
    end

    refute EventCollection.supported?(@unsupported)
    refute EventCollection.form_value(%{"collect_events" => true}, @unsupported)

    assert EventCollection.put_form_default(%{"collect_events" => "true", "name" => "x"}, @unsupported) == %{
             "name" => "x"
           }

    assert EventCollection.put_metadata(%{}, @unsupported, %{"collect_events" => "true"}) == %{}
  end

  test "shipped plugin manifests drive Collect events checkbox visibility in the rule modal" do
    profiles = shipped_profiles()

    assert EventCollection.supported?(profiles["axis"])
    refute EventCollection.supported?(profiles["unifi-protect"])
    refute EventCollection.supported?(profiles["proxmox"])

    socket = mounted_rule_socket(profiles)

    {:noreply, axis_socket} =
      NetworkCredentialRulesLive.handle_event(
        "change_rule",
        %{"credential_rule" => %{"provider" => "axis"}},
        socket
      )

    axis_html = render_rule_modal(axis_socket)
    assert [axis_checkbox] = query_inputs(axis_html, "input[type='checkbox'][name='credential_rule[collect_events]']")
    assert LazyHTML.attribute(axis_checkbox, "checked") == []
    assert axis_html =~ "Collect events"
    assert axis_html =~ "Record what the matched devices report, such as motion, alarms and faults."

    for provider <- ["unifi-protect", "proxmox"] do
      {:noreply, other_socket} =
        NetworkCredentialRulesLive.handle_event(
          "change_rule",
          %{"credential_rule" => %{"provider" => provider}},
          socket
        )

      other_html = render_rule_modal(other_socket)
      assert query_inputs(other_html, "[name='credential_rule[collect_events]']") == []
      refute other_html =~ "Collect events"
    end
  end

  test "switching providers applies a manifest default of true and clears unsupported state" do
    profiles = Map.put(shipped_profiles(), "example-events-on", default_on_camera_profile())

    socket = mounted_rule_socket(profiles)

    # Start on a provider without collect_events (so the checkbox is absent from the DOM),
    # then switch to a provider whose manifest defaults collect_events to true.
    {:noreply, unifi_socket} =
      NetworkCredentialRulesLive.handle_event(
        "change_rule",
        %{"credential_rule" => %{"provider" => "unifi-protect"}},
        socket
      )

    refute Map.has_key?(unifi_socket.assigns.rule_form.params, "collect_events")
    assert query_inputs(render_rule_modal(unifi_socket), "[name='credential_rule[collect_events]']") == []

    {:noreply, enabled_by_default_socket} =
      NetworkCredentialRulesLive.handle_event(
        "change_rule",
        %{"credential_rule" => %{"provider" => "example-events-on"}},
        unifi_socket
      )

    assert enabled_by_default_socket.assigns.rule_form.params["collect_events"] == true

    assert [checked_box] =
             enabled_by_default_socket
             |> render_rule_modal()
             |> query_inputs("input[type='checkbox'][name='credential_rule[collect_events]']")

    assert LazyHTML.attribute(checked_box, "checked") != []

    # Switching away from a checked supported provider to an unsupported provider drops collect_events.
    {:noreply, back_to_unifi} =
      NetworkCredentialRulesLive.handle_event(
        "change_rule",
        %{"credential_rule" => %{"provider" => "unifi-protect", "collect_events" => "true"}},
        enabled_by_default_socket
      )

    refute Map.has_key?(back_to_unifi.assigns.rule_form.params, "collect_events")
    assert query_inputs(render_rule_modal(back_to_unifi), "[name='credential_rule[collect_events]']") == []

    # Switching next to Axis (default: false) renders unchecked rather than reusing the cleared value.
    {:noreply, axis_socket} =
      NetworkCredentialRulesLive.handle_event(
        "change_rule",
        %{"credential_rule" => %{"provider" => "axis"}},
        back_to_unifi
      )

    assert axis_socket.assigns.rule_form.params["collect_events"] == false

    assert [axis_box] =
             axis_socket
             |> render_rule_modal()
             |> query_inputs("input[type='checkbox'][name='credential_rule[collect_events]']")

    assert LazyHTML.attribute(axis_box, "checked") == []
  end

  test "rendered form reflects API boolean spellings and keeps checked state on validation error" do
    profiles = Map.put(shipped_profiles(), "example-events-on", default_on_camera_profile())

    socket = mounted_rule_socket(profiles)

    for stored <- ["true", "on", "1", 1] do
      edit_socket =
        assign(socket,
          form_mode: :edit,
          rule_form:
            to_form(
              %{
                "name" => "API rule",
                "provider" => "axis",
                "auth_method" => "username_password",
                "purposes" => ["camera_inventory"],
                "scope_type" => "agent",
                "scope_value" => "agent-1",
                "target_query" => ~s(in:devices vendor:"Axis"),
                "priority" => "100",
                "tls_policy" => "verify",
                "collect_events" => EventCollection.form_value(%{"collect_events" => stored}, profiles["axis"])
              },
              as: :credential_rule
            )
        )

      assert [checkbox] =
               edit_socket
               |> render_rule_modal()
               |> query_inputs("input[type='checkbox'][name='credential_rule[collect_events]']")

      assert LazyHTML.attribute(checkbox, "checked") != [], "expected checked for #{inspect(stored)}"
    end

    for stored <- ["false", "off", "0", 0] do
      edit_socket =
        assign(socket,
          form_mode: :edit,
          rule_form:
            to_form(
              %{
                "name" => "API rule off",
                "provider" => "example-events-on",
                "auth_method" => "username_password",
                "purposes" => ["camera_inventory"],
                "scope_type" => "agent",
                "scope_value" => "agent-1",
                "target_query" => ~s(in:devices type:"Camera"),
                "priority" => "100",
                "tls_policy" => "verify",
                "collect_events" =>
                  EventCollection.form_value(%{"collect_events" => stored}, profiles["example-events-on"])
              },
              as: :credential_rule
            )
        )

      assert [checkbox] =
               edit_socket
               |> render_rule_modal()
               |> query_inputs("input[type='checkbox'][name='credential_rule[collect_events]']")

      assert LazyHTML.attribute(checkbox, "checked") == [], "expected unchecked for #{inspect(stored)}"
    end

    # Submitting an invalid rule (blank name) keeps the operator's Collect events toggle checked.
    {:noreply, invalid_socket} =
      NetworkCredentialRulesLive.handle_event(
        "save_rule",
        %{
          "credential_rule" => %{
            "name" => "",
            "provider" => "axis",
            "auth_method" => "username_password",
            "purposes" => ["camera_inventory"],
            "scope_type" => "agent",
            "scope_value" => "agent-1",
            "secret_id" => "00000000-0000-0000-0000-000000000002",
            "target_query" => ~s(in:devices vendor:"Axis"),
            "priority" => "100",
            "tls_policy" => "verify",
            "collect_events" => "true"
          }
        },
        socket
      )

    assert invalid_socket.assigns.flash["error"] == "Name is required"

    assert [checkbox] =
             invalid_socket
             |> render_rule_modal()
             |> query_inputs("input[type='checkbox'][name='credential_rule[collect_events]']")

    assert LazyHTML.attribute(checkbox, "checked") != []
  end

  test "the rule modal offers live delivery only for a plugin version that has it" do
    profiles = shipped_profiles()

    live =
      put_in(profiles, ["axis", "config_schema"], %{
        "properties" => %{"event_mode" => %{"enum" => ["pull_websocket", "listen_websocket"]}}
      })

    values = fn profiles, params ->
      {:noreply, socket} =
        NetworkCredentialRulesLive.handle_event(
          "change_rule",
          %{"credential_rule" => Map.put(params, "provider", "axis")},
          mounted_rule_socket(profiles)
        )

      html = render_rule_modal(socket)

      for selector <- ["option", "option[selected]"] do
        html
        |> query_inputs("select[name='credential_rule[event_mode]'] #{selector}")
        |> Enum.flat_map(&LazyHTML.attribute(&1, "value"))
      end
    end

    assert values.(live, %{}) == [["pull_websocket", "listen_websocket"], ["pull_websocket"]]

    assert values.(live, %{"event_mode" => "listen_websocket"}) ==
             [["pull_websocket", "listen_websocket"], ["listen_websocket"]]

    assert values.(profiles, %{}) == [[], []]
  end

  defp shipped_profiles do
    packages =
      for {id, rel_path} <- [
            {"pkg-axis", "go/cmd/wasm-plugins/axis/plugin.yaml"},
            {"pkg-unifi", "go/cmd/wasm-plugins/unifi-protect/plugin.yaml"},
            {"pkg-proxmox", "go/cmd/wasm-plugins/proxmox/plugin.yaml"}
          ] do
        manifest =
          @repo_root
          |> Path.join(rel_path)
          |> File.read!()
          |> YamlElixir.read_from_string!()

        %{
          id: id,
          plugin_id: manifest["id"],
          version: manifest["version"],
          manifest: manifest,
          config_schema: %{}
        }
      end

    {:ok, catalog} = IntegrationCatalog.from_packages(packages)
    Map.new(catalog.credential_profiles, &{&1["provider"], &1})
  end

  defp default_on_camera_profile do
    shipped_profiles()["axis"]
    |> Map.put("provider", "example-events-on")
    |> Map.put("label", "Example Events-On Camera")
    |> update_in(["provisioning", "consumers"], fn consumers ->
      Enum.map(consumers, fn consumer ->
        if is_map(get_in(consumer, ["params", "collect_events"])) do
          put_in(consumer, ["params", "collect_events", "default"], true)
        else
          consumer
        end
      end)
    end)
  end

  defp mounted_rule_socket(profiles) do
    scope = %Scope{
      user: %{
        id: "00000000-0000-0000-0000-000000000001",
        email: "operator@example.test",
        role: :admin,
        timezone: "Etc/UTC"
      },
      permissions: MapSet.new(["settings.credentials.manage"])
    }

    socket = %Socket{
      assigns: %{
        __changed__: %{},
        current_scope: scope,
        live_action: :new,
        flash: %{},
        settings_active_view: nil,
        settings_active_category: nil,
        settings_breadcrumbs: [],
        settings_nav_tree: %{categories: [], groups: []},
        settings_palette: [],
        settings_stats: []
      },
      private: %{
        live_temp: %{},
        lifecycle: %Lifecycle{}
      }
    }

    {:ok, socket} = NetworkCredentialRulesLive.mount(%{}, %{}, socket)

    assign(socket,
      loading?: false,
      form_mode: :new,
      integration_profiles: profiles
    )
  end

  defp render_rule_modal(socket) do
    render_component(&NetworkCredentialRulesLive.render/1, socket.assigns)
  end

  defp query_inputs(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.to_list()
  end
end
