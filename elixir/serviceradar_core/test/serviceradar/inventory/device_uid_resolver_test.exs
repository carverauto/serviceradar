defmodule ServiceRadar.Inventory.DeviceUidResolverTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DeviceUidResolver

  defmodule FakeRepo do
    def query(sql, params) do
      if pid = Process.get(:device_uid_resolver_test_pid) do
        send(pid, {:query, sql, params})
      end

      case Process.get(:device_uid_resolver_test_handler) do
        fun when is_function(fun, 2) -> fun.(sql, params)
        _ -> {:ok, %{rows: []}}
      end
    end
  end

  defmodule RaisingRepo do
    def query(_sql, _params), do: raise("repo unavailable")
  end

  setup do
    Process.put(:device_uid_resolver_test_pid, self())

    on_exit(fn ->
      Process.delete(:device_uid_resolver_test_pid)
      Process.delete(:device_uid_resolver_test_handler)
    end)

    :ok
  end

  test "returns canonical sr:, serviceradar:, blank, and synthetic IDs without querying the database" do
    for id <- [
          "sr:00000000-0000-4000-8000-000000000001",
          "serviceradar:core-1",
          "dev-1",
          "mac-notamac",
          "mac-12345",
          "ip-not-an-ip",
          "default:not-an-ip",
          ""
        ] do
      assert DeviceUidResolver.resolve(" #{id} ", repo: FakeRepo) == id
      refute_receive {:query, _, _}
    end
  end

  test "resolves mac-<hex> in multiple formats via device_identifiers and falls back to ocsf_devices.mac" do
    canonical = "sr:00000000-0000-4000-8000-000000000010"

    Process.put(:device_uid_resolver_test_handler, fn sql, params ->
      if sql =~ "FROM platform.device_identifiers" and params == ["02AABBCCDDEE"] do
        {:ok, %{rows: [[canonical]]}}
      else
        {:ok, %{rows: []}}
      end
    end)

    for raw <- [
          "mac-02aabbccddee",
          "MAC-02:AA:BB:CC:DD:EE",
          "mac-02-aa-bb-cc-dd-ee",
          "mac-02aa.bbcc.ddee"
        ] do
      assert DeviceUidResolver.resolve(raw, repo: FakeRepo) == canonical
      assert_receive {:query, sql, ["02AABBCCDDEE"]}
      assert sql =~ "FROM platform.device_identifiers"
      assert sql =~ "d.deleted_at IS NULL"
      refute_receive {:query, _, _}
    end

    # Falls back to ocsf_devices.mac when device_identifiers has no matching row
    fallback_uid = "sr:00000000-0000-4000-8000-000000000020"

    Process.put(:device_uid_resolver_test_handler, fn sql, params ->
      if sql =~ "FROM platform.ocsf_devices" and params == ["021122334455"] do
        {:ok, %{rows: [[fallback_uid]]}}
      else
        {:ok, %{rows: []}}
      end
    end)

    assert DeviceUidResolver.resolve("mac-021122334455", repo: FakeRepo) == fallback_uid
    assert_receive {:query, id_sql, ["021122334455"]}
    assert id_sql =~ "FROM platform.device_identifiers"
    assert_receive {:query, dev_sql, ["021122334455"]}
    assert dev_sql =~ "FROM platform.ocsf_devices"
    assert dev_sql =~ "d.deleted_at IS NULL"
  end

  test "resolves ip-, partition:ip, and bare IPv4/IPv6 literals via ocsf_devices.ip" do
    v4_uid = "sr:00000000-0000-4000-8000-000000000030"
    v6_uid = "sr:00000000-0000-4000-8000-000000000040"

    Process.put(:device_uid_resolver_test_handler, fn sql, params ->
      assert sql =~ "FROM platform.ocsf_devices"
      assert sql =~ "d.ip = $1"
      assert sql =~ "d.deleted_at IS NULL"

      case params do
        ["192.0.2.10"] -> {:ok, %{rows: [[v4_uid]]}}
        ["2001:db8::1"] -> {:ok, %{rows: [[v6_uid]]}}
        _ -> {:ok, %{rows: []}}
      end
    end)

    for raw <- ["ip-192.0.2.10", "IP-192.0.2.10", "default:192.0.2.10", "192.0.2.10"] do
      assert DeviceUidResolver.resolve(raw, repo: FakeRepo) == v4_uid
    end

    for raw <- ["ip-2001:db8::1", "site-a:2001:db8::1", "2001:db8::1"] do
      assert DeviceUidResolver.resolve(raw, repo: FakeRepo) == v6_uid
    end
  end

  test "falls back unchanged when no device matches, query errors, or repo raises" do
    assert DeviceUidResolver.resolve("mac-02deadbeef01", repo: FakeRepo) == "mac-02deadbeef01"
    assert_receive {:query, miss_id_sql, ["02DEADBEEF01"]}
    assert miss_id_sql =~ "FROM platform.device_identifiers"
    assert_receive {:query, miss_dev_sql, ["02DEADBEEF01"]}
    assert miss_dev_sql =~ "FROM platform.ocsf_devices"

    assert DeviceUidResolver.resolve("ip-198.51.100.99", repo: FakeRepo) == "ip-198.51.100.99"
    assert_receive {:query, miss_ip_sql, ["198.51.100.99"]}
    assert miss_ip_sql =~ "FROM platform.ocsf_devices"

    Process.put(:device_uid_resolver_test_handler, fn _sql, _params ->
      {:error, :timeout}
    end)

    assert DeviceUidResolver.resolve("mac-02deadbeef02", repo: FakeRepo) == "mac-02deadbeef02"
    # Does not issue fallback query after DB error
    assert_receive {:query, id_sql, ["02DEADBEEF02"]}
    assert id_sql =~ "FROM platform.device_identifiers"
    refute_receive {:query, _, _}

    assert DeviceUidResolver.resolve("mac-02deadbeef03", repo: RaisingRepo) == "mac-02deadbeef03"
  end
end
