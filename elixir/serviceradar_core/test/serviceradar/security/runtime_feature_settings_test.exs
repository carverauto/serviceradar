defmodule ServiceRadar.Security.RuntimeFeatureSettingsTest do
  use ExUnit.Case, async: false

  alias ServiceRadar.Edge.RemoteAccessSSHCACommandSigner
  alias ServiceRadar.Edge.RemoteAccessSSHCertificates
  alias ServiceRadar.Security.RuntimeFeatureSettings
  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime

  describe "bootstrap_defaults/0 and resolve/3" do
    test "returns booleans for every toggle key" do
      defaults = RuntimeFeatureSettings.bootstrap_defaults()

      for key <- RuntimeFeatureSettings.all_keys() do
        assert is_boolean(Map.fetch!(defaults, key)),
               "expected boolean bootstrap default for #{inspect(key)}"
      end
    end

    test "bootstrap_default/1 reflects existing web-ng and core env keys" do
      orig_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled)
      orig_cc = Application.get_env(:serviceradar_web_ng, :mcp_client_credentials_enabled)
      orig_ssh = Application.get_env(:serviceradar_web_ng, :remote_access_ssh_enabled)
      orig_rdp_web = Application.get_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled)
      orig_rdp_core = Application.get_env(:serviceradar_core, :remote_access_desktop_rdp_enabled)

      on_exit(fn ->
        restore_env(:serviceradar_web_ng, :mcp_enabled, orig_mcp)
        restore_env(:serviceradar_web_ng, :mcp_client_credentials_enabled, orig_cc)
        restore_env(:serviceradar_web_ng, :remote_access_ssh_enabled, orig_ssh)
        restore_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled, orig_rdp_web)
        restore_env(:serviceradar_core, :remote_access_desktop_rdp_enabled, orig_rdp_core)
      end)

      Application.put_env(:serviceradar_web_ng, :mcp_enabled, true)
      Application.put_env(:serviceradar_web_ng, :mcp_client_credentials_enabled, false)
      Application.put_env(:serviceradar_web_ng, :remote_access_ssh_enabled, true)
      Application.delete_env(:serviceradar_web_ng, :remote_access_desktop_rdp_enabled)
      Application.put_env(:serviceradar_core, :remote_access_desktop_rdp_enabled, true)

      assert RuntimeFeatureSettings.bootstrap_default(:mcp_enabled)
      refute RuntimeFeatureSettings.bootstrap_default(:mcp_client_credentials_enabled)
      assert RuntimeFeatureSettings.bootstrap_default(:remote_access_ssh_enabled)
      assert RuntimeFeatureSettings.bootstrap_default(:remote_access_desktop_rdp_enabled)
    end

    test "resolve/3 gives DB override precedence over bootstrap default and enforces availability" do
      available = %{available: true, reason: nil}
      unavailable = %{available: false, reason: "missing dependency"}

      assert %{
               db_override: nil,
               bootstrap_default: true,
               source: "bootstrap_default",
               effective_enabled: true
             } = RuntimeFeatureSettings.resolve(nil, true, available)

      assert %{
               db_override: false,
               bootstrap_default: true,
               source: "database",
               effective_enabled: false
             } = RuntimeFeatureSettings.resolve(false, true, available)

      assert %{
               db_override: true,
               bootstrap_default: false,
               source: "database",
               effective_enabled: false,
               availability: ^unavailable
             } = RuntimeFeatureSettings.resolve(true, false, unavailable)
    end
  end

  describe "normalize_group_attrs/2" do
    test "accepts booleans and nil to reset overrides" do
      assert {:ok, %{mcp_enabled: true, mcp_client_credentials_enabled: nil}} =
               RuntimeFeatureSettings.normalize_group_attrs(:mcp, %{
                 "mcp_enabled" => true,
                 "mcp_client_credentials_enabled" => nil
               })
    end

    test "rejects keys outside the group and non-boolean values" do
      assert {:error, {:invalid_toggle_key, "remote_access_ssh_enabled"}} =
               RuntimeFeatureSettings.normalize_group_attrs(:mcp, %{
                 "remote_access_ssh_enabled" => true
               })

      assert {:error, {:invalid_toggle_value, "mcp_enabled"}} =
               RuntimeFeatureSettings.normalize_group_attrs(:mcp, %{
                 "mcp_enabled" => "yes"
               })
    end
  end

  describe "availability/1" do
    test "reports SSH CA signer unavailable when no signer is configured" do
      orig_certs =
        Application.get_env(
          :serviceradar_core,
          RemoteAccessSSHCertificates
        )

      orig_signer =
        Application.get_env(
          :serviceradar_core,
          RemoteAccessSSHCACommandSigner
        )

      on_exit(fn ->
        restore_env(
          :serviceradar_core,
          RemoteAccessSSHCertificates,
          orig_certs
        )

        restore_env(
          :serviceradar_core,
          RemoteAccessSSHCACommandSigner,
          orig_signer
        )
      end)

      Application.delete_env(
        :serviceradar_core,
        RemoteAccessSSHCertificates
      )

      assert %{available: false, reason: reason} =
               RuntimeFeatureSettings.availability(:remote_access_ssh_ca_signer_enabled)

      assert is_binary(reason) and reason != ""

      Application.put_env(
        :serviceradar_core,
        RemoteAccessSSHCertificates,
        signer: RemoteAccessSSHCACommandSigner
      )

      Application.put_env(
        :serviceradar_core,
        RemoteAccessSSHCACommandSigner,
        command: "serviceradar-sshca-signer"
      )

      assert %{available: true, reason: nil} =
               RuntimeFeatureSettings.availability(:remote_access_ssh_ca_signer_enabled)
    end
  end

  describe "RuntimeFeatureSettingsRuntime cache" do
    test "applies DB overrides immediately and reverts to bootstrap defaults on nil" do
      orig_mcp = Application.get_env(:serviceradar_web_ng, :mcp_enabled)
      orig_overrides = snapshot_table(RuntimeFeatureSettingsRuntime.table())

      on_exit(fn ->
        restore_env(:serviceradar_web_ng, :mcp_enabled, orig_mcp)
        restore_table(orig_overrides)
      end)

      if is_nil(Process.whereis(RuntimeFeatureSettingsRuntime)) do
        start_supervised!(RuntimeFeatureSettingsRuntime)
      end

      Application.put_env(:serviceradar_web_ng, :mcp_enabled, false)
      RuntimeFeatureSettingsRuntime.put_record(nil)

      refute RuntimeFeatureSettingsRuntime.enabled?(:mcp_enabled)

      assert %{source: "bootstrap_default", db_override: nil} =
               RuntimeFeatureSettingsRuntime.describe(:mcp_enabled)

      RuntimeFeatureSettingsRuntime.put_record(%{mcp_enabled: true, revision: 2, updated_at: nil})
      assert RuntimeFeatureSettingsRuntime.enabled?(:mcp_enabled)

      assert %{source: "database", db_override: true, effective_enabled: true} =
               RuntimeFeatureSettingsRuntime.describe(:mcp_enabled)

      assert %{revision: 2} = RuntimeFeatureSettingsRuntime.meta()

      RuntimeFeatureSettingsRuntime.put_record(%{mcp_enabled: nil, revision: 3, updated_at: nil})
      refute RuntimeFeatureSettingsRuntime.enabled?(:mcp_enabled)

      assert %{source: "bootstrap_default", db_override: nil} =
               RuntimeFeatureSettingsRuntime.describe(:mcp_enabled)
    end

    test "availability/1 infers GeoLite2-City.mmdb beside sibling databases when city is disabled at boot" do
      orig_dbs = Application.get_env(:serviceradar_core, :geolite_databases)
      dir = Path.join(System.tmp_dir!(), "geolite-infer-#{System.unique_integer([:positive])}")
      city_path = Path.join(dir, "GeoLite2-City.mmdb")
      File.mkdir_p!(dir)

      on_exit(fn ->
        restore_env(:serviceradar_core, :geolite_databases, orig_dbs)
        File.rm_rf!(dir)
      end)

      Application.put_env(:serviceradar_core, :geolite_databases, [
        %{id: :geolite2_asn, source: Path.join(dir, "GeoLite2-ASN.mmdb")}
      ])

      assert %{available: false, reason: reason} =
               RuntimeFeatureSettings.availability(:geolite_city_enabled)

      assert reason =~ city_path

      File.write!(city_path, "stub")

      assert %{available: true, reason: nil} =
               RuntimeFeatureSettings.availability(:geolite_city_enabled)
    end
  end

  defp restore_env(app, key, nil), do: Application.delete_env(app, key)
  defp restore_env(app, key, value), do: Application.put_env(app, key, value)

  defp snapshot_table(table) do
    case :ets.whereis(table) do
      :undefined -> nil
      _tid -> :ets.tab2list(table)
    end
  end

  defp restore_table(nil), do: :ok

  defp restore_table(entries) when is_list(entries) do
    table = RuntimeFeatureSettingsRuntime.table()

    if :ets.whereis(table) != :undefined do
      :ets.delete_all_objects(table)
      :ets.insert(table, entries)
    end
  end
end
