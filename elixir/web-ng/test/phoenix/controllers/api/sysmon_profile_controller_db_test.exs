defmodule ServiceRadarWebNGWeb.Api.SysmonProfileControllerDbTest do
  use ServiceRadarWebNGWeb.ConnCase, async: true

  import ServiceRadarWebNG.AshTestHelpers, only: [admin_user_fixture: 0, device_fixture: 1, viewer_user_fixture: 0]

  alias ServiceRadar.AgentConfig.Compilers.SysmonCompiler
  alias ServiceRadarWebNG.Auth.Guardian

  @moduletag :web_ng_shared_fixture_db
  @path "/api/admin/sysmon-profiles"

  setup do
    user = admin_user_fixture()
    %{user: user, token: grant(user, "sysmon.manage"), name: "Test host #{Ash.UUID.generate()}"}
  end

  test "a preview selects one device without a write, and profile changes reach the compiler",
       %{name: name, token: token} do
    %{uid: uid} = device_fixture(uid: "sr:" <> Ash.UUID.generate())
    %{uid: other} = device_fixture(uid: "sr:" <> Ash.UUID.generate())
    selector = %{"target_query" => ~s(in:devices uid:"#{uid}")}
    baseline = profiles(token)
    original = compiled(other)

    assert %{"data" => %{"match_count" => 1}} =
             token |> request() |> post(@path <> "/preview", selector) |> json_response(200)

    assert profiles(token) == baseline

    attrs =
      Map.merge(selector, %{
        "name" => name,
        "sample_interval" => "30s",
        "priority" => 100,
        "collect_cpu" => true,
        "collect_memory" => true,
        "collect_disk" => true,
        "collect_network" => true,
        "collect_processes" => false,
        "collect_cgroups" => true,
        "cgroup_roots" => ["/sys/fs/cgroup/system.slice"],
        "cgroup_include" => ["/system.slice/*.service"],
        "cgroup_exclude" => ["/system.slice/skip.service"],
        "cgroup_limit" => 64,
        "disk_paths" => ["/", "/volume1"],
        "thresholds" => %{"cpu_warning" => "75"}
      })

    created = post(request(token), @path, attrs)
    assert get_resp_header(created, "etag") == []
    assert %{"data" => %{"id" => id}} = json_response(created, 201)
    assert Enum.any?(profiles(token), &(&1["id"] == id))
    path = @path <> "/" <> id
    shown = get(request(token), path)
    assert get_resp_header(shown, "etag") == []
    assert %{"data" => saved} = json_response(shown, 200)
    assert Map.take(saved, Map.keys(attrs)) == attrs

    assert %{
             "enabled" => true,
             "profile_id" => ^id,
             "collect_network" => true,
             "collect_cgroups" => true,
             "cgroup_limit" => 64
           } =
             compiled(uid)

    assert compiled(other) == original

    assert %{"data" => %{"enabled" => false} = disabled} =
             token |> request() |> patch(path, %{"enabled" => false}) |> json_response(200)

    assert Map.take(disabled, Map.keys(attrs)) == attrs
    refute compiled(uid)["profile_id"] == id

    assert %{"data" => %{"enabled" => true}} =
             token |> request() |> patch(path, %{"enabled" => true}) |> json_response(200)

    assert compiled(uid)["profile_id"] == id
    assert %{"data" => %{"deleted" => true, "id" => ^id}} = token |> request() |> delete(path) |> json_response(200)
    assert get(request(token), path).status == 404
    refute compiled(uid)["profile_id"] == id
    assert compiled(other) == original
  end

  test "preview enforces numeric types and false availability for a selected host", %{token: token} do
    %{uid: uid} = device_fixture(uid: "sr:" <> Ash.UUID.generate(), type_id: 3, is_available: false)

    for {restriction, count} <- [{"type_id:3", 1}, {"type:4", 0}, {"is_available:false", 1}, {"is_available:true", 0}] do
      selector = %{"target_query" => ~s(in:devices uid:"#{uid}" #{restriction})}

      assert %{"data" => %{"match_count" => ^count}} =
               token |> request() |> post(@path <> "/preview", selector) |> json_response(200)
    end
  end

  test "rejects unsupported filters on preview, create and update without widening collection",
       %{name: name, token: token} do
    query = "in:devices hostname:example.invalid"

    %{"data" => %{"id" => id}} =
      token |> request() |> post(@path, %{"name" => name, "target_query" => query}) |> json_response(201)

    path = @path <> "/" <> id

    for invalid <- ["in:logs", "in:devices time:last_24h", "in:devices unknown_field:missing", "include_retired:true"] do
      payload = %{"target_query" => invalid}
      assert post(request(token), @path <> "/preview", payload).status == 422
      assert post(request(token), @path, Map.put(payload, "name", name <> "-bad")).status == 422
      assert patch(request(token), path, payload).status == 422
    end

    assert %{"data" => %{"target_query" => ^query}} = token |> request() |> get(path) |> json_response(200)
    refute Enum.any?(profiles(token), &(&1["name"] == name <> "-bad"))
  end

  test "a profile cannot exceed the agent process limit on create or update", %{token: token, name: name} do
    max_limit = 2_147_483_647
    too_large = %{"process_limit" => max_limit + 1}
    assert post(request(token), @path, Map.put(too_large, "name", name)).status == 422

    assert %{"data" => %{"id" => id, "process_limit" => ^max_limit}} =
             token
             |> request()
             |> post(@path, %{"name" => name, "process_limit" => max_limit})
             |> json_response(201)

    path = @path <> "/" <> id
    assert patch(request(token), path, too_large).status == 422
    assert %{"data" => %{"process_limit" => ^max_limit}} = token |> request() |> get(path) |> json_response(200)
  end

  test "unknown or mistyped input cannot silently use defaults", %{token: token, name: name} do
    for attrs <- [
          %{"collect_disks" => true},
          %{"enabled" => "true"},
          %{"process_limit" => -1},
          %{"collect_cgroups" => "true"},
          %{"cgroup_limit" => 0},
          %{"cgroup_limit" => 129},
          %{"cgroup_roots" => "/sys/fs/cgroup"},
          %{"cgroup_roots" => ["/etc/passwd"]},
          %{"cgroup_include" => ["/invalid["]},
          %{"priority" => -1},
          %{"priority" => 101},
          %{"priority" => 10_000},
          %{"thresholds" => %{"cpu_warning" => 80}},
          %{"thresholds" => %{"cpu_warning" => %{"nested" => "80"}}},
          %{"thresholds" => %{"cpu_warning" => nil}},
          %{"thresholds" => %{"" => "80"}},
          %{"disk_paths" => "/"},
          %{"sample_interval" => "invalid"},
          %{"id" => Ash.UUID.generate()}
        ] do
      assert post(request(token), @path, Map.put(attrs, "name", name)).status == 422, inspect(attrs)
    end

    %{"data" => %{"id" => id}} =
      token
      |> request()
      |> post(@path, %{"name" => name <> "-valid", "priority" => 50, "thresholds" => %{"cpu_warning" => "80"}})
      |> json_response(201)

    path = @path <> "/" <> id

    for attrs <- [
          %{"priority" => -1},
          %{"priority" => 101},
          %{"thresholds" => %{"cpu_warning" => 80}},
          %{"thresholds" => %{"cpu_warning" => %{"nested" => "80"}}}
        ] do
      assert patch(request(token), path, attrs).status == 422, inspect(attrs)
    end

    assert %{"data" => %{"priority" => 50, "thresholds" => %{"cpu_warning" => "80"}}} =
             token |> request() |> get(path) |> json_response(200)

    for attrs <- [%{}, %{"target_query" => ""}, %{"target_query" => nil}, %{"target_query" => "in:devices", "x" => 1}] do
      assert post(request(token), @path <> "/preview", attrs).status == 422
    end

    refute Enum.any?(profiles(token), &(&1["name"] == name))
  end

  test "requires both an authorized operator and the appropriate token grant", %{name: name, user: user, token: token} do
    assert get(build_conn(), @path).status == 401
    assert get(request(token), "/api/admin/gnmi-profiles").status == 403

    for denied <- [grant(user, "gnmi.manage"), grant(viewer_user_fixture(), "sysmon.manage")] do
      assert get(request(denied), @path).status == 403
      assert post(request(denied), @path, %{"name" => name}).status == 403
      assert post(request(denied), @path <> "/preview", %{"target_query" => "in:devices"}).status == 403
    end

    read = grant(user, "read")
    assert get(request(read), @path).status == 200
    assert post(request(read), @path, %{"name" => name}).status == 403
    refute Enum.any?(profiles(token), &(&1["name"] == name))
  end

  defp compiled(uid) do
    {:ok, config} = SysmonCompiler.compile("test", "test-agent", device_uid: uid)
    config
  end

  defp grant(user, scope) do
    {:ok, token, _} = Guardian.create_api_token(user, scopes: [scope])
    token
  end

  defp request(token), do: put_req_header(build_conn(), "authorization", "Bearer #{token}")
  defp profiles(token), do: token |> request() |> get(@path) |> json_response(200) |> Map.fetch!("data")
end
