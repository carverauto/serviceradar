defmodule ServiceRadarWebNGWeb.UserAuth.Claims do
  @moduledoc false
  import Plug.Conn

  alias ServiceRadarWebNG.Accounts.Scope
  alias ServiceRadarWebNG.OAuth.IdP

  @identity_claims_key "identity_claims"
  @sensitive_identity_claim_keys ~w[
    access_token
    assertion
    client_secret
    credential
    id_token
    password
    passphrase
    private_key
    refresh_token
    secret
    token
  ]

  def create_scope(nil, _opts), do: Scope.for_user(nil)

  def create_scope(user, %Plug.Conn{} = conn) do
    create_scope(user, identity_claims: get_session_identity_claims(conn))
  end

  def create_scope(user, opts) do
    permissions = ServiceRadar.Identity.RBAC.permissions_for_user(user)
    Scope.for_user(user, permissions: permissions, identity_claims: Keyword.get(opts, :identity_claims, %{}))
  end

  def put_identity_claims_session(conn, params) do
    case params_identity_claims(params) do
      claims when map_size(claims) > 0 -> put_session(conn, @identity_claims_key, claims)
      _ -> delete_session(conn, @identity_claims_key)
    end
  end

  def params_identity_claims(params) when is_map(params) do
    params
    |> Map.get("identity_claims", Map.get(params, :identity_claims, %{}))
    |> normalize_identity_claims()
  end

  def params_identity_claims(_params), do: %{}

  def put_mcp_idp_refresh_session(conn, params) do
    IdP.put_login_token(conn, Map.get(params, "mcp_idp_refresh", Map.get(params, :mcp_idp_refresh)))
  end

  def get_session_identity_claims(conn) do
    conn
    |> get_session(@identity_claims_key)
    |> normalize_identity_claims()
  end

  def normalize_identity_claims(claims) when is_map(claims) do
    claims
    |> Enum.reject(fn {key, _value} -> sensitive_identity_claim_key?(key) end)
    |> Map.new(fn {key, value} -> {to_string(key), normalize_identity_claim_value(value)} end)
  end

  def normalize_identity_claims(_claims), do: %{}

  defp normalize_identity_claim_value(value) when is_map(value), do: normalize_identity_claims(value)

  defp normalize_identity_claim_value(value) when is_list(value) do
    value
    |> Enum.take(100)
    |> Enum.map(&normalize_identity_claim_value/1)
  end

  defp normalize_identity_claim_value(value) when is_binary(value), do: String.slice(value, 0, 1_000)
  defp normalize_identity_claim_value(value) when is_boolean(value), do: value
  defp normalize_identity_claim_value(value) when is_integer(value), do: value
  defp normalize_identity_claim_value(value) when is_float(value), do: value
  defp normalize_identity_claim_value(value) when is_atom(value), do: Atom.to_string(value)
  defp normalize_identity_claim_value(_value), do: nil

  defp sensitive_identity_claim_key?(key) do
    key =
      key
      |> to_string()
      |> String.downcase()

    Enum.any?(@sensitive_identity_claim_keys, &String.contains?(key, &1))
  end
end
