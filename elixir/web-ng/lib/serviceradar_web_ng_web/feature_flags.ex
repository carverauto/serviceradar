defmodule ServiceRadarWebNGWeb.FeatureFlags do
  @moduledoc """
  Runtime feature flags for web-ng UI capabilities.

  Operator-toggleable flags read live from
  `ServiceRadar.Security.RuntimeFeatureSettingsRuntime` (CNPG overrides cached in
  ETS with PubSub + `:nodeup` invalidation, falling back to Helm/env bootstrap
  defaults when a DB override is `NULL`).
  """

  alias ServiceRadar.Security.RuntimeFeatureSettingsRuntime

  @spec god_view_enabled?() :: boolean()
  def god_view_enabled? do
    Application.get_env(:serviceradar_web_ng, :god_view_enabled, false) == true
  end

  @spec mcp_enabled?() :: boolean()
  def mcp_enabled?, do: RuntimeFeatureSettingsRuntime.enabled?(:mcp_enabled)

  @spec mcp_client_credentials_enabled?() :: boolean()
  def mcp_client_credentials_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:mcp_client_credentials_enabled)
  end

  @spec remote_access_ssh_enabled?() :: boolean()
  def remote_access_ssh_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_ssh_enabled)
  end

  @spec remote_access_desktop_rdp_enabled?() :: boolean()
  def remote_access_desktop_rdp_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_desktop_rdp_enabled)
  end

  @spec remote_access_app_enabled?() :: boolean()
  def remote_access_app_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_app_enabled)
  end

  @spec remote_access_tcp_enabled?() :: boolean()
  def remote_access_tcp_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_tcp_enabled)
  end

  @spec remote_access_browser_key_remember_enabled?() :: boolean()
  def remote_access_browser_key_remember_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_browser_key_remember_enabled)
  end

  @spec remote_access_ssh_ca_signer_enabled?() :: boolean()
  def remote_access_ssh_ca_signer_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_ssh_ca_signer_enabled)
  end

  @spec remote_access_ssh_host_key_skip_verify_enabled?() :: boolean()
  def remote_access_ssh_host_key_skip_verify_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_ssh_host_key_skip_verify_enabled)
  end

  @spec remote_access_target_host_override_enabled?() :: boolean()
  def remote_access_target_host_override_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_target_host_override_enabled)
  end

  @spec remote_access_target_port_override_enabled?() :: boolean()
  def remote_access_target_port_override_enabled? do
    RuntimeFeatureSettingsRuntime.enabled?(:remote_access_target_port_override_enabled)
  end
end
