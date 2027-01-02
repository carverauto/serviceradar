defmodule ServiceRadar.NetworkConfig.CredentialResolver.Gnmi do
  @moduledoc """
  gNMI credential payload validation for `ServiceRadar.NetworkConfig.CredentialResolver`.
  """

  alias ServiceRadar.Credentials.NetworkCredentialRule

  @spec build_credentials(NetworkCredentialRule.t(), map(), pos_integer()) ::
          {:ok, map()} | {:error, term()}
  def build_credentials(rule, resolved, port) do
    payload = parse_broker_payload(Map.get(resolved, :value))
    secret_struct = Map.get(resolved, :secret)

    if Map.get(payload, "verify_tls") in [false, "false"] do
      {:error, :gnmi_unverified_tls_forbidden}
    else
      username =
        non_blank(Map.get(payload, "username")) ||
          non_blank(is_map(secret_struct) && Map.get(secret_struct, :username)) ||
          ""

      password = Map.get(payload, "password") || ""
      tls_server_name = non_blank(Map.get(payload, "tls_server_name"))
      client_cert_pem = non_blank(Map.get(payload, "client_cert_pem")) || ""
      client_key_pem = non_blank(Map.get(payload, "client_key_pem")) || ""

      ca_cert_pem =
        non_blank(Map.get(payload, "ca_cert_pem")) || non_blank(Map.get(payload, "ca_pem")) || ""

      cond do
        rule.auth_method == "username_password" and (username == "" or password == "") ->
          {:error, :missing_gnmi_credentials}

        client_cert_pem != "" != (client_key_pem != "") ->
          {:error, :missing_gnmi_client_certificate}

        rule.auth_method == "client_certificate" and
            (client_cert_pem == "" or client_key_pem == "") ->
          {:error, :missing_gnmi_client_certificate}

        true ->
          tls_mode =
            if rule.auth_method == "client_certificate" or
                 (client_cert_pem != "" and client_key_pem != ""),
               do: "mtls",
               else: "tls"

          {:ok,
           %{
             rule_id: rule.id,
             auth_method: rule.auth_method,
             username: username,
             password: password,
             private_key_pem: "",
             client_cert_pem: client_cert_pem,
             client_key_pem: client_key_pem,
             ca_cert_pem: ca_cert_pem,
             tls_mode: tls_mode,
             tls_server_name: tls_server_name,
             ssh_host_key_policy: "",
             expected_host_key: "",
             port: port
           }}
      end
    end
  end

  @spec resolve_tls_mode(term(), map()) :: {:ok, String.t()} | {:error, term()}
  def resolve_tls_mode(nil, creds), do: {:ok, Map.get(creds, :tls_mode) || "tls"}
  def resolve_tls_mode("", creds), do: {:ok, Map.get(creds, :tls_mode) || "tls"}

  def resolve_tls_mode("tls", creds) do
    has_username_password? =
      not is_nil(non_blank(Map.get(creds, :username))) and
        not is_nil(non_blank(Map.get(creds, :password)))

    if Map.get(creds, :auth_method) == "client_certificate" and not has_username_password?,
      do: {:error, :missing_gnmi_credentials},
      else: {:ok, "tls"}
  end

  def resolve_tls_mode("mtls", creds) do
    if non_blank(Map.get(creds, :client_cert_pem)) && non_blank(Map.get(creds, :client_key_pem)),
      do: {:ok, "mtls"},
      else: {:error, :missing_gnmi_client_certificate}
  end

  def resolve_tls_mode(other, _creds), do: {:error, {:invalid_gnmi_tls_mode, other}}

  @spec parse_broker_payload(term()) :: map()
  def parse_broker_payload(value) when is_binary(value) and value != "" do
    case Jason.decode(value) do
      {:ok, map} when is_map(map) -> map
      _ -> %{scalar: value}
    end
  end

  def parse_broker_payload(_), do: %{}

  @spec non_blank(term()) :: String.t() | nil
  def non_blank(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  def non_blank(_), do: nil
end
