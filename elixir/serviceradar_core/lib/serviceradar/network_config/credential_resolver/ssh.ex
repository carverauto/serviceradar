defmodule ServiceRadar.NetworkConfig.CredentialResolver.Ssh do
  @moduledoc """
  SSH/Telnet credential payload extraction for `ServiceRadar.NetworkConfig.CredentialResolver`.
  """

  alias ServiceRadar.Credentials.NetworkCredentialRule
  alias ServiceRadar.NetworkConfig.CredentialResolver.Gnmi

  @spec build_credentials(NetworkCredentialRule.t(), map(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def build_credentials(rule, resolved, port) do
    payload = Gnmi.parse_broker_payload(Map.get(resolved, :value))
    secret_struct = Map.get(resolved, :secret)

    username =
      Gnmi.non_blank(Map.get(payload, "username")) ||
        Gnmi.non_blank(is_map(secret_struct) && Map.get(secret_struct, :username)) ||
        ""

    password =
      if rule.auth_method == "username_password" do
        Map.get(payload, "password") || Map.get(payload, :scalar) || ""
      else
        ""
      end

    private_key_pem =
      if rule.auth_method == "ssh_private_key" do
        Map.get(payload, "private_key") ||
          Map.get(payload, "private_key_pem") ||
          Map.get(payload, :scalar) ||
          ""
      else
        ""
      end

    enable_password =
      case Map.get(payload, "enable_password") do
        val when is_binary(val) -> val
        _ -> ""
      end

    cond do
      username == "" ->
        {:error, :missing_credential_username}

      rule.auth_method == "username_password" and password == "" ->
        {:error, :missing_credential_password}

      rule.auth_method == "ssh_private_key" and private_key_pem == "" ->
        {:error, :missing_credential_private_key}

      true ->
        {:ok,
         %{
           rule_id: rule.id,
           username: username,
           password: password,
           private_key_pem: private_key_pem,
           enable_password: enable_password,
           ssh_host_key_policy: to_string(rule.ssh_host_key_policy || :known_hosts),
           expected_host_key: get_in(rule.metadata || %{}, ["expected_host_key"]) || "",
           port: port
         }}
    end
  end
end
