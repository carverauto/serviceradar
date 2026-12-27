defmodule ServiceRadarWebNGWeb.Api.MobileCameraPtzControllerTest do
  use ExUnit.Case, async: true

  import Phoenix.ConnTest, only: [build_conn: 0, json_response: 2]
  import Plug.Conn, only: [assign: 3, get_resp_header: 2, put_private: 3]

  alias ServiceRadar.Camera.PtzTarget
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.CameraPtz.MobileSession
  alias ServiceRadarWebNGWeb.Api.MobileCameraPtzController

  @moduletag :db_free

  @all_caps %{"pan_tilt" => true, "zoom" => true, "presets" => true}
  @pan_tilt_only %{"pan_tilt" => true, "zoom" => false, "presets" => false}
  @zoom_only %{"pan_tilt" => false, "zoom" => true, "presets" => false}

  @user_a %{id: "00000000-0000-4000-8000-0000000000a1", email: "alex@example.com", display_name: "Alex Operator"}
  @user_b %{id: "00000000-0000-4000-8000-0000000000a2", email: "blake@example.com", display_name: "Blake Operator"}
  @viewer %{id: "00000000-0000-4000-8000-0000000000a3", email: "sam@example.com", display_name: "Sam Viewer"}

  defmodule FakePtzServer do
    @moduledoc false
    use GenServer

    def start_link(test_pid), do: GenServer.start_link(__MODULE__, %{test_pid: test_pid, responses: %{}})

    def set_response(pid, op, value), do: GenServer.call(pid, {:set_response, op, value})

    @impl true
    def init(state), do: {:ok, state}

    @impl true
    def handle_call({:set_response, op, value}, _from, state) do
      {:reply, :ok, %{state | responses: Map.put(state.responses, op, value)}}
    end

    def handle_call({:op, op, payload}, _from, state) do
      send(state.test_pid, {:ptz, op, payload})
      {:reply, Map.get(state.responses, op, :ok), state}
    end
  end

  defmodule FakePtzSession do
    @moduledoc false
    @table __MODULE__.Table

    def ensure_table do
      if :ets.whereis(@table) == :undefined do
        :ets.new(@table, [:named_table, :public, :set])
      end

      :ok
    end

    def put_config(camera_id, config) do
      :ets.insert(@table, {camera_id, config})
      :ok
    end

    defp config(camera_id) do
      case :ets.lookup(@table, camera_id) do
        [{^camera_id, cfg}] -> cfg
        [] -> %{}
      end
    end

    def prepare(_scope, camera_id) do
      cfg = config(camera_id)
      if test_pid = cfg[:test_pid], do: send(test_pid, {:ptz_prepare, camera_id})

      case cfg[:prepare] do
        {:send, prepared} ->
          send(self(), {:camera_ptz_prepared, camera_id, prepared})
          :ok

        :ok ->
          :ok

        other when not is_nil(other) ->
          other

        nil ->
          :ok
      end
    end

    def controller(camera_id), do: config(camera_id)[:controller]

    def open(_scope, camera_id, opts) do
      cfg = config(camera_id)
      test_pid = opts[:test_pid] || cfg[:test_pid]
      if test_pid, do: send(test_pid, {:ptz_open, camera_id, self()})

      case opts[:open_result] || cfg[:open_result] do
        {:error, _reason} = err -> err
        _ -> {:ok, opts[:fake_server] || cfg[:fake_server]}
      end
    end

    def move(pid, move_map), do: GenServer.call(pid, {:op, :move, move_map})
    def hold(pid, hold_id), do: GenServer.call(pid, {:op, :hold, hold_id})
    def stop(pid), do: GenServer.call(pid, {:op, :stop, nil})
    def preset(pid, preset_id), do: GenServer.call(pid, {:op, :preset, preset_id})
    def release(pid), do: GenServer.call(pid, {:op, :release, nil})
  end

  setup_all do
    FakePtzSession.ensure_table()
    :ok
  end

  setup do
    sup = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    fake_server = start_supervised!({FakePtzServer, self()})
    camera_id = Ecto.UUID.generate()

    FakePtzSession.put_config(camera_id, %{
      test_pid: self(),
      fake_server: fake_server,
      controller: nil
    })

    on_exit(fn ->
      case MobileSession.whereis(camera_id) do
        pid when is_pid(pid) ->
          ref = Process.monitor(pid)
          Process.exit(pid, :shutdown)

          receive do
            {:DOWN, ^ref, :process, ^pid, _} -> :ok
          after
            200 -> :ok
          end

        nil ->
          :ok
      end
    end)

    %{sup: sup, fake_server: fake_server, camera_id: camera_id}
  end

  describe "GET /ptz" do
    test "returns 400 for non-UUID camera ID", ctx do
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.show(%{"camera_source_id" => "not-a-uuid"})

      assert %{"error" => "invalid_request"} = json_response(conn, 400)
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    end

    test "returns 404 when caller lacks devices.cameras.view (existence-hiding)", ctx do
      FakePtzSession.put_config(ctx.camera_id, %{
        test_pid: self(),
        controller: %{user_id: @user_b.id, name: @user_b.display_name}
      })

      conn =
        ctx
        |> build_request(@viewer, "grant-v", viewable?: false, authorize: {:error, :forbidden})
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{"error" => "not_found"} = json_response(conn, 404)
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      refute_received {:ptz_prepare, _}
      refute_received {:ptz_open, _, _}
    end

    test "returns 403 when viewable without PTZ control and hides controller and capabilities", ctx do
      FakePtzSession.put_config(ctx.camera_id, %{
        test_pid: self(),
        controller: %{user_id: @user_b.id, name: @user_b.display_name},
        prepare: {:send, %{presets: [%{id: "p1", name: "Gate"}], capabilities: @all_caps}}
      })

      conn =
        ctx
        |> build_request(@viewer, "grant-v", viewable?: true, authorize: {:error, :forbidden})
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      body = json_response(conn, 403)
      assert body["error"] == "forbidden"
      refute Map.has_key?(body, "controller_name")
      refute Map.has_key?(body, "capabilities")
      refute Map.has_key?(body, "presets")
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      refute_received {:ptz_prepare, _}
    end

    test "returns 200 supported: false for a fixed camera without calling prepare or open", ctx do
      fixed_target = target(ctx.camera_id, ptz_capabilities: nil)

      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: fixed_target)
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{
               "data" => %{
                 "supported" => false,
                 "capabilities" => %{"pan_tilt" => false, "zoom" => false, "presets" => false},
                 "presets" => [],
                 "controller_name" => nil,
                 "is_controlled_by_me" => false
               }
             } = json_response(conn, 200)

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      refute_received {:ptz_prepare, _}
      refute_received {:ptz_open, _, _}
    end

    test "returns 200 with prepared presets and controller_name but not another client's control", ctx do
      FakePtzSession.put_config(ctx.camera_id, %{
        test_pid: self(),
        controller: %{user_id: @user_a.id, name: @user_a.display_name},
        prepare:
          {:send,
           %{
             presets: [%{id: "home", name: "Home"}, %{id: "gate", name: "Gate"}],
             capabilities: @all_caps
           }}
      })

      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{
               "data" => %{
                 "supported" => true,
                 "capabilities" => %{"pan_tilt" => true, "zoom" => true, "presets" => true},
                 "presets" => [%{"id" => "home", "name" => "Home"}, %{"id" => "gate", "name" => "Gate"}],
                 "controller_name" => "Alex Operator",
                 "is_controlled_by_me" => false
               }
             } = json_response(conn, 200)

      assert get_resp_header(conn, "cache-control") == ["private, no-store"]
      assert_received {:ptz_prepare, camera_id}
      assert camera_id == ctx.camera_id
    end
  end

  describe "POST /ptz/move, /hold, /stop, /preset, /release lifecycle" do
    test "opens MobileSession, moves, holds, stops, queues preset until opened, and releases cleanly", ctx do
      move_params = %{
        "camera_source_id" => ctx.camera_id,
        "hold_id" => "hold-1",
        "pan" => -40,
        "tilt" => 15,
        "zoom" => 0
      }

      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(move_params)

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert get_resp_header(conn, "cache-control") == ["private, no-store"]

      assert_received {:ptz_open, camera_id, session_pid}
      assert camera_id == ctx.camera_id
      assert session_pid == MobileSession.whereis(ctx.camera_id)
      assert_received {:ptz, :move, %{hold_id: "hold-1", pan: -40, tilt: 15, zoom: 0}}

      # Hold
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.hold(%{"camera_source_id" => ctx.camera_id, "hold_id" => "hold-1"})

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz, :hold, "hold-1"}

      preset_request = build_request(ctx, @user_a, "grant-1")

      preset_task =
        Task.async(fn ->
          MobileCameraPtzController.preset(preset_request, %{
            "camera_source_id" => ctx.camera_id,
            "preset_id" => " home "
          })
        end)

      wait_for_waiting_preset(session_pid)
      refute Task.yield(preset_task, 0)
      refute_received {:ptz, :preset, _}

      send(
        session_pid,
        {:camera_ptz, ctx.camera_id, {:opened, %{presets: [%{id: "home", name: "Home"}], capabilities: @all_caps}}}
      )

      assert %{"data" => %{"ok" => true}} = json_response(Task.await(preset_task), 200)
      assert_received {:ptz, :preset, "home"}

      # Subsequent GET /ptz reads cached presets from owned session without calling prepare
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{
               "data" => %{
                 "supported" => true,
                 "presets" => [%{"id" => "home", "name" => "Home"}],
                 "controller_name" => "Alex Operator",
                 "is_controlled_by_me" => true
               }
             } = json_response(conn, 200)

      refute_received {:ptz_prepare, _}

      # Stop keeps session alive
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.stop(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz, :stop, nil}
      assert MobileSession.whereis(ctx.camera_id) == session_pid

      # Release stops the MobileSession and frees global name
      ref = Process.monitor(session_pid)

      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.release(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz, :release, nil}
      assert_receive {:DOWN, ^ref, :process, ^session_pid, :normal}
      assert MobileSession.whereis(ctx.camera_id) == nil
    end

    test "validates move and preset parameters strictly", ctx do
      base = %{"camera_source_id" => ctx.camera_id}

      invalid_moves = [
        Map.merge(base, %{"hold_id" => "h1", "pan" => 200, "tilt" => 0, "zoom" => 0}),
        Map.merge(base, %{"hold_id" => "h1", "pan" => 0, "tilt" => 0, "zoom" => 0}),
        Map.merge(base, %{"hold_id" => "", "pan" => 10, "tilt" => 0, "zoom" => 0}),
        Map.merge(base, %{"hold_id" => "h1", "pan" => 10.5, "tilt" => 0, "zoom" => 0})
      ]

      for params <- invalid_moves do
        conn =
          ctx
          |> build_request(@user_a, "grant-1")
          |> MobileCameraPtzController.move(params)

        assert %{"error" => "invalid_request"} = json_response(conn, 400)
      end

      # Zoom rejected on pan-tilt-only camera
      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: target(ctx.camera_id, ptz_capabilities: @pan_tilt_only))
        |> MobileCameraPtzController.move(Map.merge(base, %{"hold_id" => "h1", "pan" => 0, "tilt" => 0, "zoom" => 20}))

      assert %{"error" => "invalid_request"} = json_response(conn, 400)

      # Pan rejected on zoom-only camera
      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: target(ctx.camera_id, ptz_capabilities: @zoom_only))
        |> MobileCameraPtzController.move(Map.merge(base, %{"hold_id" => "h1", "pan" => 20, "tilt" => 0, "zoom" => 0}))

      assert %{"error" => "invalid_request"} = json_response(conn, 400)

      # Preset rejected when presets capability is false
      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: target(ctx.camera_id, ptz_capabilities: @pan_tilt_only))
        |> MobileCameraPtzController.preset(Map.put(base, "preset_id", "home"))

      assert %{"error" => "ptz_unsupported"} = json_response(conn, 422)

      # Empty/whitespace preset_id rejected with 400
      for preset_id <- ["", "   ", 123] do
        conn =
          ctx
          |> build_request(@user_a, "grant-1")
          |> MobileCameraPtzController.preset(Map.put(base, "preset_id", preset_id))

        assert %{"error" => "invalid_request"} = json_response(conn, 400)
      end

      refute_received {:ptz_open, _, _}
    end
  end

  describe "RBAC enforcement on all mutation endpoints" do
    test "returns 404 when not viewable and 403 when viewable without PTZ control", ctx do
      actions = [
        {:move, %{"camera_source_id" => ctx.camera_id, "hold_id" => "h1", "pan" => 10, "tilt" => 0, "zoom" => 0}},
        {:hold, %{"camera_source_id" => ctx.camera_id, "hold_id" => "h1"}},
        {:stop, %{"camera_source_id" => ctx.camera_id}},
        {:preset, %{"camera_source_id" => ctx.camera_id, "preset_id" => "home"}},
        {:release, %{"camera_source_id" => ctx.camera_id}}
      ]

      for {action, params} <- actions do
        conn_hidden =
          apply(MobileCameraPtzController, action, [
            build_request(ctx, @viewer, "grant-v", viewable?: false, authorize: {:error, :forbidden}),
            params
          ])

        assert %{"error" => "not_found"} = json_response(conn_hidden, 404)

        conn_forbidden =
          apply(MobileCameraPtzController, action, [
            build_request(ctx, @viewer, "grant-v", viewable?: true, authorize: {:error, :forbidden}),
            params
          ])

        assert %{"error" => "forbidden"} = json_response(conn_forbidden, 403)
      end

      refute_received {:ptz_open, _, _}
    end
  end

  describe "preset requested while the session is opening" do
    test "returns the dispatch error once opening completes", ctx do
      FakePtzServer.set_response(ctx.fake_server, :preset, {:error, :preset_not_found})

      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz_open, _, session_pid}

      preset_request = build_request(ctx, @user_a, "grant-1")

      preset_task =
        Task.async(fn ->
          MobileCameraPtzController.preset(preset_request, %{
            "camera_source_id" => ctx.camera_id,
            "preset_id" => "gone"
          })
        end)

      wait_for_waiting_preset(session_pid)
      send(session_pid, {:camera_ptz, ctx.camera_id, {:opened, %{presets: [], capabilities: @all_caps}}})

      assert %{"error" => "preset_not_found"} = json_response(Task.await(preset_task), 404)
      assert MobileSession.whereis(ctx.camera_id) == session_pid
    end

    test "a stop before opening completes cancels the preset instead of reporting success", ctx do
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz_open, _, session_pid}

      preset_request = build_request(ctx, @user_a, "grant-1")

      preset_task =
        Task.async(fn ->
          MobileCameraPtzController.preset(preset_request, %{
            "camera_source_id" => ctx.camera_id,
            "preset_id" => "home"
          })
        end)

      wait_for_waiting_preset(session_pid)

      stop_conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.stop(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"ok" => true}} = json_response(stop_conn, 200)
      assert %{"error" => "not_ready"} = json_response(Task.await(preset_task), 409)
      refute_received {:ptz, :preset, _}
    end
  end

  describe "status ownership" do
    test "is_controlled_by_me is true only for the owning user and grant", ctx do
      conn =
        ctx
        |> build_request(@user_a, "grant-a1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)

      owner_status =
        ctx
        |> build_request(@user_a, "grant-a1")
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"is_controlled_by_me" => true}} = json_response(owner_status, 200)

      other_grant_status =
        ctx
        |> build_request(@user_a, "grant-a2")
        |> MobileCameraPtzController.show(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"controller_name" => "Alex Operator", "is_controlled_by_me" => false}} =
               json_response(other_grant_status, 200)
    end
  end

  describe "cross-user and cross-grant hijack protection" do
    test "rejects other users and same user with different grant_id on all mutation endpoints", ctx do
      # User A takes control on grant-a1
      conn =
        ctx
        |> build_request(@user_a, "grant-a1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "hold-a",
          "pan" => 25,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz_open, _, session_pid}
      assert_received {:ptz, :move, _}

      intruders = [
        {@user_b, "grant-b1"},
        {@user_a, "grant-a2"},
        {@user_a, nil}
      ]

      actions = [
        {:move, %{"camera_source_id" => ctx.camera_id, "hold_id" => "hold-x", "pan" => -25, "tilt" => 0, "zoom" => 0}},
        {:hold, %{"camera_source_id" => ctx.camera_id, "hold_id" => "hold-a"}},
        {:stop, %{"camera_source_id" => ctx.camera_id}},
        {:preset, %{"camera_source_id" => ctx.camera_id, "preset_id" => "home"}},
        {:release, %{"camera_source_id" => ctx.camera_id}}
      ]

      for {intruder, grant_id} <- intruders, {action, params} <- actions do
        conn = apply(MobileCameraPtzController, action, [build_request(ctx, intruder, grant_id), params])

        assert %{"error" => "ptz_controlled_by_other", "controller_name" => "Alex Operator"} = json_response(conn, 409)
      end

      refute_received {:ptz, _, _}
      assert MobileSession.whereis(ctx.camera_id) == session_pid

      # Original owner can still release cleanly
      ref = Process.monitor(session_pid)

      conn =
        ctx
        |> build_request(@user_a, "grant-a1")
        |> MobileCameraPtzController.release(%{"camera_source_id" => ctx.camera_id})

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_receive {:DOWN, ^ref, :process, ^session_pid, :normal}
    end
  end

  describe "session close cleanup and error mapping" do
    test "PtzSession close cleans up MobileSession so hold returns 409 session_closed and move reopens", ctx do
      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(conn, 200)
      assert_received {:ptz_open, _, session_pid}
      ref = Process.monitor(session_pid)

      send(session_pid, {:camera_ptz, ctx.camera_id, {:closed, :idle}})
      assert_receive {:DOWN, ^ref, :process, ^session_pid, :normal}
      assert MobileSession.whereis(ctx.camera_id) == nil

      hold_conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.hold(%{"camera_source_id" => ctx.camera_id, "hold_id" => "h1"})

      assert %{"error" => "session_closed"} = json_response(hold_conn, 409)

      reopen_conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h2",
          "pan" => -10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"data" => %{"ok" => true}} = json_response(reopen_conn, 200)
      assert_received {:ptz_open, _, new_pid}
      assert new_pid != session_pid
    end

    test "maps rate_limited, agent_offline, camera_retired, and in_use errors", ctx do
      # :rate_limited -> 429
      FakePtzServer.set_response(ctx.fake_server, :move, {:error, :rate_limited})

      conn =
        ctx
        |> build_request(@user_a, "grant-1")
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"error" => "rate_limited"} = json_response(conn, 429)

      # :agent_offline -> 503
      offline_target = target(ctx.camera_id, agent_id: nil)

      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: offline_target)
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"error" => "agent_offline"} = json_response(conn, 503)

      # :camera_retired -> 409
      retired_target = target(ctx.camera_id, retired_at: DateTime.utc_now())

      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: retired_target)
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => ctx.camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"error" => "camera_retired"} = json_response(conn, 409)

      # {:in_use, controller} from PtzSession.open -> 409 ptz_controlled_by_other
      in_use_camera_id = Ecto.UUID.generate()

      FakePtzSession.put_config(in_use_camera_id, %{
        test_pid: self(),
        open_result: {:error, {:in_use, %{user_id: @user_b.id, name: @user_b.display_name}}}
      })

      conn =
        ctx
        |> build_request(@user_a, "grant-1", target: target(in_use_camera_id))
        |> MobileCameraPtzController.move(%{
          "camera_source_id" => in_use_camera_id,
          "hold_id" => "h1",
          "pan" => 10,
          "tilt" => 0,
          "zoom" => 0
        })

      assert %{"error" => "ptz_controlled_by_other", "controller_name" => "Blake Operator"} = json_response(conn, 409)
      assert MobileSession.whereis(in_use_camera_id) == nil
    end
  end

  defp target(camera_id, overrides \\ []) do
    struct!(
      PtzTarget,
      Keyword.merge(
        [
          camera_source_id: camera_id,
          agent_id: "agent-example",
          plugin_assignment_id: "assignment-example",
          ptz_capabilities: @all_caps,
          retired_at: nil,
          missing_since: nil,
          device_group_ids: []
        ],
        overrides
      )
    )
  end

  defp wait_for_waiting_preset(session_pid, attempts \\ 50) do
    case :sys.get_state(session_pid) do
      %{waiting_preset: {_preset_id, _from}} ->
        :ok

      _state when attempts > 0 ->
        Process.sleep(10)
        wait_for_waiting_preset(session_pid, attempts - 1)

      _state ->
        flunk("preset was never queued")
    end
  end

  defp build_request(ctx, user, grant_id, opts \\ []) do
    target_value = Keyword.get(opts, :target, target(ctx.camera_id))
    viewable? = Keyword.get(opts, :viewable?, true)
    authorize = Keyword.get(opts, :authorize, :ok)

    deps = %{
      load_target: fn _id -> {:ok, target_value} end,
      viewable?: fn _actor, _target -> viewable? end,
      authorize: fn _actor, _target -> authorize end,
      ptz_session: FakePtzSession,
      prepare_timeout_ms: 100,
      mobile_session_opts: [supervisor: ctx.sup, ptz_session: FakePtzSession, session_opts: [test_pid: self()]]
    }

    build_conn()
    |> assign(:current_scope, Scope.for_user(user))
    |> assign(:oauth_grant_id, grant_id)
    |> put_private(:mobile_camera_ptz_deps, deps)
  end
end
