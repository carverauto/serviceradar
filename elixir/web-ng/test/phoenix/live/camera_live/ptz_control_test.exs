defmodule ServiceRadarWebNGWeb.CameraLive.PtzControlTest do
  @moduledoc """
  The live page's side of a camera control session, as the page an operator sees:
  each step is rendered through the pad.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [assign: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.TestSupport.CameraPtzSessionStub, as: Session
  alias ServiceRadarWebNGWeb.CameraLive.PtzComponents
  alias ServiceRadarWebNGWeb.CameraLive.PtzControl

  @moduletag :db_free

  @camera_id "00000000-0000-4000-8000-000000000a01"
  @other_camera_id "00000000-0000-4000-8000-000000000a02"
  @user_id "00000000-0000-4000-8000-000000000a99"
  @all %{"pan_tilt" => true, "zoom" => true, "presets" => true}
  @left %{"hold_id" => "hold-1", "pan" => -50, "tilt" => 0, "zoom" => 0}
  @other_operator %{user_id: "00000000-0000-4000-8000-000000000a98", name: "Example Operator"}

  describe "what the page offers" do
    test "only the controls the camera supports" do
      all = shown()
      assert has?(all, "[data-ptz-stick]")
      assert has?(all, "[data-ptz-zoom]")
      assert has?(all, "[data-ptz-home]")
      assert has?(all, "#camera-ptz-take")

      zoom_only = shown(ptz_capabilities: %{"pan_tilt" => false, "zoom" => true, "presets" => false})
      refute has?(zoom_only, "[data-ptz-stick]")
      assert has?(zoom_only, "[data-ptz-zoom]")
      refute has?(zoom_only, "[data-ptz-home]")
      refute has?(zoom_only, "#camera-ptz-presets")

      presets_only = shown(ptz_capabilities: %{"pan_tilt" => false, "zoom" => false, "presets" => true})
      refute has?(presets_only, "[data-ptz-stick], [data-ptz-zoom]")
      assert count(presets_only, "[data-ptz-home]") == 1
    end

    test "nothing for a fixed camera or outside live mode" do
      for socket <- [page(source: [ptz_capabilities: nil]), page(live_mode?: false)] do
        socket = PtzControl.sync(socket)
        assert socket.assigns.ptz == nil
        assert PtzControl.handle_event("ptz_move", @left, socket).assigns.ptz == nil
      end

      refute_received {:ptz, _call}
    end

    test "a disabled pad to a viewer who may not move the camera, until that changes" do
      page = [deps: %{can_move?: fn _scope, @camera_id -> {:ok, false} end}] |> page() |> PtzControl.sync()
      assert disabled?(page)
      assert status(page) == "You may not move this camera."

      # A crafted request reaches neither the session nor the camera.
      for {name, params} <- [{"ptz_move", @left}, {"ptz_take", %{}}, {"ptz_preset", %{"id" => "home"}}] do
        assert event(page, name, params).assigns.ptz == page.assigns.ptz
      end

      refute_received {:ptz, _call}

      page = page |> assign(ptz_deps: deps()) |> PtzControl.sync()
      refute disabled?(page)
      assert_received {:ptz, {:subscribe, @camera_id}}
    end

    test "a disabled pad with the reason while the camera cannot be used" do
      now = DateTime.utc_now()

      for {source, find_agent, reason} <- [
            {[missing_since: now], {:ok, self()}, "Its vendor no longer reports this camera."},
            {[retired_at: now], {:ok, self()}, "This camera was removed."},
            {[], {:error, :agent_offline}, "The camera's agent is offline."},
            {[], {:error, :agent_upgrade_required}, "must be upgraded"}
          ] do
        page = [source: source, deps: %{find_agent: fn "agent-example" -> find_agent end}] |> page() |> PtzControl.sync()
        assert disabled?(page)
        assert status(page) =~ reason

        # A later check finds the camera usable again.
        page = page |> assign(source: source(), ptz_deps: deps()) |> PtzControl.sync()
        refute disabled?(page)
      end
    end

    test "who is in control, until control is free" do
      Session.answer(:controller, @other_operator)
      page = PtzControl.sync(page())
      assert disabled?(page)
      assert status(page) == "In use by Example Operator."

      page = PtzControl.handle_info({:camera_ptz_control, @camera_id, nil}, page)
      refute disabled?(page)

      own = %{user_id: @user_id, name: "Me"}
      page = PtzControl.handle_info({:camera_ptz_control, @camera_id, own}, page)
      assert status(page) == "In use by you in another window."

      page = PtzControl.handle_info({:camera_ptz_control, @other_camera_id, nil}, page)
      assert disabled?(page)
    end

    test "a failed access read keeps the controls, and losing access releases the camera" do
      page = controlling()
      page = page |> with_access({:error, :timeout}) |> PtzControl.sync()
      assert status(page) == "You are in control."
      refute_received {:ptz, :release}

      page = page |> with_access({:ok, false}) |> PtzControl.sync()
      assert disabled?(page)
      assert status(page) == "You may not move this camera."
      assert_received {:ptz, :release}
    end
  end

  describe "moving" do
    test "takes control on the first press and not before" do
      page = PtzControl.sync(page())
      refute_received {:ptz, {:open, _id}}

      page = event(page, "ptz_move", @left)
      assert_received {:ptz, {:open, @camera_id}}
      assert_received {:ptz, {:move, %{hold_id: "hold-1", pan: -50, tilt: 0, zoom: 0}}}
      assert PtzControl.moving?(page)

      page = event(page, "ptz_move", %{@left | "pan" => 0, "tilt" => 50})
      refute_received {:ptz, {:open, _id}}
      assert_received {:ptz, {:move, %{hold_id: "hold-1", tilt: 50}}}

      page = event(page, "ptz_hold", %{"hold_id" => "hold-1"})
      assert_received {:ptz, {:hold, "hold-1"}}

      page = event(page, "ptz_stop", %{})
      assert_received {:ptz, :stop}
      refute PtzControl.moving?(page)
    end

    test "says it is connecting until the camera has answered, and does not repeat a released press" do
      for {name, params} <- [{"ptz_move", @left}, {"ptz_take", %{}}] do
        page = page() |> PtzControl.sync() |> event(name, params)
        assert status(page) == "Connecting to the camera..."
        refute disabled?(page)

        page = event(page, "ptz_stop", %{})
        assert status(page) == "Connecting to the camera..."
        flush_requests()

        # A camera without presets has answered too.
        page = session(page, {:opened, opened([])})
        assert status(page) == "You are in control."
        refute_received {:ptz, {:move, _move}}
      end
    end

    test "sends nothing for a value the pad cannot produce" do
      zoomless = PtzControl.sync(page(source: [ptz_capabilities: %{"pan_tilt" => true, "zoom" => false}]))

      for params <- [
            %{@left | "pan" => -101},
            %{@left | "pan" => "-50"},
            %{@left | "pan" => 0.5},
            %{@left | "pan" => 0},
            %{@left | "pan" => 0, "zoom" => 50},
            %{@left | "hold_id" => ""},
            %{@left | "hold_id" => String.duplicate("h", 65)},
            Map.delete(@left, "tilt")
          ] do
        event(zoomless, "ptz_move", params)
      end

      event(zoomless, "ptz_hold", %{"hold_id" => %{}})
      event(zoomless, "ptz_preset", %{"id" => ["home"]})
      event(zoomless, "ptz_unknown", %{})

      refute_received {:ptz, {:open, _id}}
      refute_received {:ptz, {:move, _move}}
    end

    test "shows why control was refused" do
      for {refusal, reason, disabled?} <- [
            {{:in_use, @other_operator}, "In use by Example Operator.", true},
            {{:in_use, nil}, "Someone else is moving this camera.", true},
            {:forbidden, "You may not move this camera.", true},
            {:agent_offline, "The camera's agent is offline.", true},
            {:unavailable, "Control could not be started. Try again.", false}
          ] do
        Session.answer(:open, {:error, refusal})
        page = page() |> PtzControl.sync() |> event("ptz_move", @left)

        assert LazyHTML.text(html(page)) =~ reason
        assert disabled?(page) == disabled?
        refute PtzControl.moving?(page)
        refute_received {:ptz, {:move, _move}}
      end
    end

    test "says that the camera may still be moving until its stop is confirmed" do
      page = controlling()
      page = session(page, {:stopped, %{reason: :released, confirmed: false}})
      assert has?(html(page), "#camera-ptz-may-be-moving")

      page = session(page, {:stopped, %{reason: :released, confirmed: true}})
      refute has?(html(page), "#camera-ptz-may-be-moving")
    end

    test "keeps confirming a press when the answer to an earlier one arrives" do
      page = controlling() |> event("ptz_stop", %{}) |> event("ptz_move", %{@left | "hold_id" => "hold-2"})
      page = session(page, {:stopped, %{reason: :released, confirmed: true}})
      event(page, "ptz_hold", %{"hold_id" => "hold-2"})
      assert_received {:ptz, {:hold, "hold-2"}}
    end

    test "a failure reported during a press keeps control and the pad" do
      for {failure, text} <- [
            {:assignment_not_found, "The camera plugin that found this camera is not running on its agent."},
            {:ptz_unsupported, "This camera cannot be moved."},
            {:timeout, "The camera did not answer in time."}
          ] do
        page = session(controlling(), {:failed, failure})

        assert LazyHTML.text(html(page)) =~ text
        assert status(page) == "You are in control."
        refute disabled?(page)
        assert PtzControl.moving?(page)

        event(page, "ptz_hold", %{"hold_id" => "hold-1"})
        assert_received {:ptz, {:hold, "hold-1"}}
      end
    end
  end

  describe "the end of control" do
    test "says why, and the rest of a press does not take control again" do
      for {reason, text, disabled?} <- [
            {:idle, "Control ended after 15 seconds without use.", false},
            {:ptz_not_permitted, "The stored camera account may not move this camera.", false},
            {:camera_missing, "Its vendor no longer reports this camera.", true}
          ] do
        page = session(controlling(), {:closed, reason})
        assert LazyHTML.text(html(page)) =~ text
        assert disabled?(page) == disabled?
        refute has?(html(page), "#camera-ptz-release")

        page = page |> event("ptz_hold", %{"hold_id" => "hold-1"}) |> event("ptz_move", %{@left | "pan" => 50})
        refute_received {:ptz, {:open, _id}}
        refute_received {:ptz, {:hold, _hold_id}}

        event(page, "ptz_move", %{@left | "hold_id" => "hold-2"})
        assert_received {:ptz, {:open, @camera_id}}
        assert_received {:ptz, {:move, _move}}
      end
    end

    test "a request to a session that is gone ends control on the page" do
      Session.answer(:hold, {:error, :session_closed})
      page = event(controlling(), "ptz_hold", %{"hold_id" => "hold-1"})
      refute PtzControl.moving?(page)
      assert LazyHTML.text(html(page)) =~ "Control ended. Move the camera again to continue."
    end

    test "the operator releases it" do
      page = event(controlling(), "ptz_release", %{})
      assert_received {:ptz, :release}
      assert status(page) == "Nobody is moving this camera."
    end

    test "the last event of a released session does not end the next one" do
      page = controlling()
      # The session's closing event is queued before its release returns.
      send(self(), {:camera_ptz, @camera_id, {:closed, :released}})
      page = event(page, "ptz_release", %{})
      assert_received {:ptz, :release}

      page = event(page, "ptz_move", %{@left | "hold_id" => "hold-2"})
      assert_received {:ptz, {:open, @camera_id}}

      page = handle_session_events(page)
      assert has?(html(page), "#camera-ptz-release")
      event(page, "ptz_hold", %{"hold_id" => "hold-2"})
      assert_received {:ptz, {:hold, "hold-2"}}
    end

    test "showing another camera releases it, and its late messages change nothing" do
      page = assign(controlling(), camera_source_id: @other_camera_id, source: source(id: @other_camera_id))
      page = PtzControl.sync(page)
      assert_received {:ptz, :release}
      assert page.assigns.ptz.camera_source_id == @other_camera_id

      assert PtzControl.handle_info({:camera_ptz, @camera_id, {:closed, :released}}, page) == page
    end
  end

  describe "preparing" do
    test "lists the presets before anyone takes control, and pressing one takes it" do
      page = PtzControl.sync(page())
      assert_received {:ptz, {:prepare, @camera_id}}
      assert has?(html(page), "#camera-ptz-take")

      page = prepared(page, [%{id: "preset-1", name: "Loading dock"}])
      assert LazyHTML.text(html(page)) =~ "Loading dock"
      refute has?(html(page), "#camera-ptz-take")
      assert status(page) == "Nobody is moving this camera."
      refute_received {:ptz, {:open, _id}}

      page = event(page, "ptz_preset", %{"id" => "preset-1"})
      assert_received {:ptz, {:open, @camera_id}}
      assert status(page) == "Connecting to the camera..."
      refute_received {:ptz, {:preset, _id}}

      page = session(page, {:opened, opened([%{id: "preset-1", name: "Loading dock"}])})
      assert_received {:ptz, {:preset, "preset-1"}}
      assert status(page) == "You are in control."
    end

    test "a stop before the session has opened cancels the chosen preset" do
      page = page() |> PtzControl.sync() |> prepared([%{id: "preset-1", name: "Loading dock"}])
      page = page |> event("ptz_preset", %{"id" => "preset-1"}) |> event("ptz_stop", %{})

      session(page, {:opened, opened([%{id: "preset-1", name: "Loading dock"}])})
      refute_received {:ptz, {:preset, _id}}
    end

    test "is repeated for as long as the page shows the camera, also in control" do
      page = PtzControl.sync(page())
      assert_received {:ptz, {:prepare, @camera_id}}
      page = PtzControl.sync(page)
      assert_received {:ptz, {:prepare, @camera_id}}

      page |> event("ptz_take", %{}) |> PtzControl.sync()
      assert_received {:ptz, {:prepare, @camera_id}}
    end

    test "is not asked for a camera that cannot be moved now" do
      [deps: %{find_agent: fn _agent -> {:error, :agent_offline} end}] |> page() |> PtzControl.sync()
      refute_received {:ptz, {:prepare, _id}}
    end

    test "changes nothing when it is refused, and names no presets after access was lost" do
      page = PtzControl.sync(page())
      Session.answer(:prepare, {:error, :agent_upgrade_required})
      assert PtzControl.sync(page).assigns.ptz == page.assigns.ptz

      page = page |> with_access({:ok, false}) |> PtzControl.sync()
      page = prepared(page, [%{id: "preset-1", name: "Loading dock"}])
      refute LazyHTML.text(html(page)) =~ "Loading dock"
    end
  end

  describe "presets" do
    test "are listed once control is taken, and a removed one is reported" do
      page = page() |> PtzControl.sync() |> event("ptz_take", %{})
      assert_received {:ptz, {:open, @camera_id}}
      assert LazyHTML.text(html(page)) =~ "Reading presets..."

      page = session(page, {:opened, opened([%{id: "preset-1", name: "Loading dock"}])})
      assert LazyHTML.text(html(page)) =~ "Loading dock"
      assert attribute(html(page), "#camera-ptz-preset-0", "phx-value-id") == ["preset-1"]

      page = event(page, "ptz_preset", %{"id" => "preset-1"})
      assert_received {:ptz, {:preset, "preset-1"}}

      Session.answer(:preset, {:error, :preset_not_found})
      page = event(page, "ptz_preset", %{"id" => "preset-1"})
      assert LazyHTML.text(html(page)) =~ "That preset no longer exists on the camera."
      assert status(page) == "You are in control."
    end

    test "Home takes control and is sent once the camera has answered" do
      page = page() |> PtzControl.sync() |> event("ptz_preset", %{"id" => "home"})
      assert_received {:ptz, {:open, @camera_id}}
      refute_received {:ptz, {:preset, _id}}

      page = session(page, {:opened, opened([])})
      assert_received {:ptz, {:preset, "home"}}
      assert LazyHTML.text(html(page)) =~ "This camera has no presets."
    end

    test "a move made while Home waits replaces it" do
      page = page() |> PtzControl.sync() |> event("ptz_preset", %{"id" => "home"}) |> event("ptz_move", @left)
      session(page, {:opened, opened([])})
      refute_received {:ptz, {:preset, _id}}
    end
  end

  defp page(opts \\ []) do
    assign(
      %Socket{},
      [
        current_scope: %{user: %{id: @user_id}},
        camera_source_id: @camera_id,
        source: source(Keyword.get(opts, :source, [])),
        live_mode?: Keyword.get(opts, :live_mode?, true),
        ptz_deps: Map.merge(deps(), Keyword.get(opts, :deps, %{}))
      ] ++ PtzControl.assigns()
    )
  end

  defp deps do
    %{
      session: Session,
      can_move?: fn _scope, _camera_id -> {:ok, true} end,
      find_agent: fn "agent-example" -> {:ok, self()} end
    }
  end

  defp source(overrides \\ []) do
    Map.merge(
      %{
        id: @camera_id,
        assigned_agent_id: "agent-example",
        discovery_assignment_id: "assignment-example",
        ptz_capabilities: @all,
        retired_at: nil,
        missing_since: nil
      },
      Map.new(overrides)
    )
  end

  # A page whose operator is pressing "left" on a camera that has answered, with
  # that exchange already received.
  defp controlling do
    page = page() |> PtzControl.sync() |> event("ptz_move", @left)
    assert_received {:ptz, {:open, @camera_id}}
    assert_received {:ptz, {:move, _move}}
    session(page, {:opened, opened([])})
  end

  defp flush_requests do
    receive do
      {:ptz, _call} -> flush_requests()
    after
      0 -> :ok
    end
  end

  defp with_access(page, result) do
    page
    |> event("ptz_stop", %{})
    |> assign(ptz_deps: %{page.assigns.ptz_deps | can_move?: fn _scope, _camera_id -> result end})
  end

  defp opened(presets), do: %{presets: presets, capabilities: @all}
  defp event(page, name, params), do: PtzControl.handle_event(name, params, page)
  defp session(page, event), do: PtzControl.handle_info({:camera_ptz, @camera_id, event}, page)

  defp prepared(page, presets), do: PtzControl.handle_info({:camera_ptz_prepared, @camera_id, opened(presets)}, page)

  defp handle_session_events(page) do
    receive do
      {:camera_ptz, _id, _event} = message -> message |> PtzControl.handle_info(page) |> handle_session_events()
    after
      0 -> page
    end
  end

  defp shown(source \\ []), do: [source: source] |> page() |> PtzControl.sync() |> html()

  defp html(page), do: (&PtzComponents.pad/1) |> render_component(ptz: page.assigns.ptz) |> LazyHTML.from_fragment()

  defp disabled?(page) do
    html = html(page)
    disabled? = attribute(html, "[data-role=camera-ptz-pad]", "data-disabled") == ["true"]
    assert has?(html, "[data-ptz-home]:disabled") == disabled?
    disabled?
  end

  defp status(page), do: page |> html() |> LazyHTML.query("#camera-ptz-status") |> LazyHTML.text()
  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()
  defp has?(html, selector), do: count(html, selector) > 0
  defp attribute(html, selector, name), do: html |> LazyHTML.query(selector) |> LazyHTML.attribute(name)
end
