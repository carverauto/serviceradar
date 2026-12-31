defmodule ServiceRadarWebNGWeb.Settings.ShellCacheTest do
  @moduledoc """
  DB-free tests for Settings shell TTL caching and scoped filtering.
  """

  # async: false because the named ETS cache table, Application env TTL, and
  # SERVICERADAR_RELEASE_VERSION env var are process-global.
  use ExUnit.Case, async: false

  alias Phoenix.LiveView.Lifecycle
  alias Phoenix.LiveView.Socket
  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.SettingsShellCache, as: ShellCache
  alias ServiceRadarWebNGWeb.Settings.Catalog
  alias ServiceRadarWebNGWeb.Settings.PendingApprovals
  alias ServiceRadarWebNGWeb.Settings.ShellHook
  alias ServiceRadarWebNGWeb.Settings.StatusCards

  @moduletag :db_free

  # The DB-free lane skips application startup. Keep the ETS owner alive
  # across tests so an exiting test cannot delete the next test's entries.
  setup_all do
    ShellCache.init()
  end

  setup do
    ShellCache.clear()

    prev_ttl = Application.get_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms)
    prev_version = System.get_env("SERVICERADAR_RELEASE_VERSION")

    on_exit(fn ->
      ShellCache.clear()

      if is_nil(prev_ttl) do
        Application.delete_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms)
      else
        Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, prev_ttl)
      end

      if is_nil(prev_version) do
        System.delete_env("SERVICERADAR_RELEASE_VERSION")
      else
        System.put_env("SERVICERADAR_RELEASE_VERSION", prev_version)
      end
    end)

    :ok
  end

  test "ShellCache returns hits before expiry and misses at expiry" do
    ShellCache.put(:sample, %{ok: true}, 1_000)

    assert ShellCache.get(:sample, 999) == {:ok, %{ok: true}}
    assert ShellCache.get(:sample, 1_000) == :miss
  end

  test "StatusCards caches resolved cards until cleared and bypasses cache when TTL is 0" do
    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 30_000)
    System.put_env("SERVICERADAR_RELEASE_VERSION", "v1.0.0")

    view = Catalog.view(:plugins)
    first = StatusCards.for_view(view)
    assert Enum.map(first, & &1.title) == ["Total agents", "Online", "Add-ons", "Latest release"]
    assert Enum.find(first, &(&1.title == "Latest release")).value == "1.0.0"

    System.put_env("SERVICERADAR_RELEASE_VERSION", "v2.0.0")
    cached = StatusCards.for_view(view)
    assert Enum.find(cached, &(&1.title == "Latest release")).value == "1.0.0"

    ShellCache.clear()
    fresh = StatusCards.for_view(view)
    assert Enum.find(fresh, &(&1.title == "Latest release")).value == "2.0.0"

    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 0)
    System.put_env("SERVICERADAR_RELEASE_VERSION", "v3.0.0")
    uncached = StatusCards.for_view(view)
    assert Enum.find(uncached, &(&1.title == "Latest release")).value == "3.0.0"
  end

  test "StatusCards does not cache all-nil card lists" do
    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 30_000)

    cards = StatusCards.for_view(Catalog.view(:profile))
    assert Enum.all?(cards, &is_nil(&1.value))
    assert ShellCache.get({:status_cards, :users}) == :miss
  end

  test "StatusCards applies per-scope filtering after cache lookup" do
    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 30_000)
    expires_at = System.monotonic_time(:millisecond) + 30_000

    ShellCache.put(
      {:status_cards, :users},
      [
        %{title: "Total users", value: 10, navigate: "/settings/auth/users"},
        %{title: "API keys", value: 4, navigate: "/settings/api-credentials"}
      ],
      expires_at
    )

    restricted = %Scope{permissions: MapSet.new(["settings.auth.manage"])}
    permitted = %Scope{permissions: MapSet.new(["settings.auth.manage", "settings.api_credentials.manage"])}
    profile = Catalog.view(:profile)

    assert Enum.map(StatusCards.for_view(profile, restricted), & &1.title) == ["Total users"]
    assert Enum.map(StatusCards.for_view(profile, permitted), & &1.title) == ["Total users", "API keys"]
  end

  test "PendingApprovals serves cached counts only to authorized scopes" do
    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 30_000)
    expires_at = System.monotonic_time(:millisecond) + 30_000

    ShellCache.put({:pending_approvals, :packages}, %{addons: 5, plugins: 2}, expires_at)

    assert PendingApprovals.counts(%Scope{permissions: MapSet.new(["plugins.view"])}) == %{
             addons: 5,
             plugins: 2
           }

    assert PendingApprovals.counts(%Scope{permissions: MapSet.new(["settings.plugins.manage"])}) == %{
             addons: 5,
             plugins: 2
           }

    assert PendingApprovals.counts(%Scope{permissions: MapSet.new([])}) == %{}
    assert PendingApprovals.counts(nil) == %{}
  end

  test "ShellHook decorates badges on edge_ops views and skips non-badgeable categories" do
    Application.put_env(:serviceradar_web_ng, :settings_shell_cache_ttl_ms, 30_000)
    expires_at = System.monotonic_time(:millisecond) + 30_000
    ShellCache.put({:pending_approvals, :packages}, %{addons: 7}, expires_at)

    scope = %Scope{permissions: MapSet.new(["plugins.view", "settings.audit.view"])}

    socket = %Socket{
      transport_pid: self(),
      router: ServiceRadarWebNGWeb.Router,
      view: ServiceRadarWebNGWeb.Admin.AddonPackageLive.Index,
      endpoint: ServiceRadarWebNGWeb.Endpoint,
      assigns: %{__changed__: %{}, current_scope: scope},
      private: %{live_temp: %{}, lifecycle: %Lifecycle{}}
    }

    assert {:cont, mounted} = ShellHook.on_mount(:default, %{}, %{}, socket)
    [hook] = mounted.private.lifecycle.handle_params

    assert {:cont, edge_socket} =
             hook.function.(%{}, "http://localhost/settings/agents/addons", mounted)

    edge_views =
      edge_socket.assigns.settings_nav_tree.groups
      |> Enum.flat_map(& &1.sections)
      |> Enum.flat_map(& &1.views)

    assert Enum.find(edge_views, &(&1.id == :addons)).badge == 7

    assert {:cont, system_socket} =
             hook.function.(%{}, "http://localhost/settings/audit/events", mounted)

    system_views =
      system_socket.assigns.settings_nav_tree.groups
      |> Enum.flat_map(& &1.sections)
      |> Enum.flat_map(& &1.views)

    assert Enum.all?(system_views, &is_nil(&1.badge))
  end
end
