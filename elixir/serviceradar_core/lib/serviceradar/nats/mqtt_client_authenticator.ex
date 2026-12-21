defmodule ServiceRadar.NATS.MqttClientAuthenticator do
  @moduledoc """
  Authenticates camera MQTT clients connecting with username/password over TLS
  against the unified CNPG credential model (`platform.network_credential_secrets`).

  Never reads credentials from Kubernetes Secrets, Helm values, or environment
  variables. Plaintext (non-TLS) MQTT authentication requests are refused by
  default unless `:nats_mqtt_allow_insecure_plaintext` is explicitly set to
  `true` for isolated lab environments.

  Admitted clients receive strict publish-only NATS permissions from
  `ServiceRadar.NATS.MqttClientPermissions` scoped to
  `mqtt.events.<vendor>.<site>.>` (or `mqtt.events.<vendor>.<site>.<device>.>`)
  with `subscribe.deny: [">"]` and a bounded payload limit.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NATS.MqttClientPermissions

  require Ash.Query
  require Logger

  @mqtt_providers ["mqtt", "nats-mqtt", "axis-camera"]
  @default_grant_ttl_seconds 43_200

  @type auth_decision :: {:allow, map()} | {:deny, String.t()}

  @doc """
  Authorizes a decoded MQTT username/password authorization request.

  ## Options

  - `:credential_loader` - `(username -> {:ok, [credential]} | {:error, term()})`
    override for deterministic unit tests; defaults to querying CNPG
    `NetworkCredentialSecret`.
  - `:allow_insecure_plaintext` - boolean override (default from
    `Application.get_env(:serviceradar, :nats_mqtt_allow_insecure_plaintext, false)`).
  - `:max_payload` - optional per-client payload ceiling override in bytes.
  - `:now` - unix timestamp override for deterministic grant expiry tests.
  """
  @spec authorize(map(), keyword()) :: auth_decision()
  def authorize(request, opts \\ [])

  def authorize(
        %{
          auth_method: :mqtt_credentials,
          mqtt_client_id: mqtt_client_id,
          username: username,
          password: password
        } =
          request,
        opts
      )
      when is_binary(mqtt_client_id) and mqtt_client_id != "" and is_binary(username) and
             username != "" and
             is_binary(password) and password != "" do
    allow_insecure =
      Keyword.get_lazy(opts, :allow_insecure_plaintext, fn ->
        Application.get_env(:serviceradar, :nats_mqtt_allow_insecure_plaintext, false) == true
      end)

    if tls_admitted?(request, allow_insecure) do
      verify_credentials(username, password, opts)
    else
      {:deny, "mqtt tls required"}
    end
  end

  def authorize(_request, _opts), do: {:deny, "invalid mqtt authorization request"}

  @doc """
  Loads candidate MQTT credentials for `username` from CNPG
  `NetworkCredentialSecret` (decrypted via AshCloak).
  """
  @spec load_cnpg_credentials(String.t()) :: {:ok, [map()]} | {:error, term()}
  def load_cnpg_credentials(username) when is_binary(username) do
    actor = SystemActor.system(:nats_mqtt_authenticator)

    with {:ok, public_rows} <- query_public_credentials(username, actor) do
      ids = Enum.map(public_rows, & &1.id)
      fetch_secret_credentials(ids, actor)
    end
  rescue
    error ->
      Logger.warning("Failed to load MQTT credentials from CNPG: #{Exception.message(error)}")
      {:error, :credential_store_unavailable}
  end

  defp query_public_credentials(username, actor) do
    NetworkCredentialSecret
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(
      provider in ^@mqtt_providers and username == ^username and rotation_state != :disabled
    )
    |> Ash.read(actor: actor, page: false)
  end

  defp fetch_secret_credentials([], _actor), do: {:ok, []}

  defp fetch_secret_credentials(ids, actor) do
    NetworkCredentialSecret.list_secrets_by_ids(ids, actor: actor)
  end

  defp verify_credentials(username, password, opts) do
    loader = Keyword.get(opts, :credential_loader, &load_cnpg_credentials/1)

    case loader.(username) do
      {:ok, credentials} when is_list(credentials) ->
        evaluate_candidates(credentials, username, password, opts)

      {:error, _reason} ->
        {:deny, "mqtt credential store unavailable"}
    end
  end

  defp evaluate_candidates(credentials, username, password, opts) do
    match =
      Enum.find(credentials, fn cred ->
        active_credential?(cred) and
          credential_username(cred) == username and
          password_matches?(cred, password)
      end)

    case match do
      nil ->
        {:deny, "mqtt credentials rejected"}

      cred ->
        build_grant(cred, opts)
    end
  end

  defp build_grant(cred, opts) do
    vendor = credential_scope_field(cred, {:vendor, "vendor", :mqtt_vendor, "mqtt_vendor"})
    site = credential_scope_field(cred, {:site, "site", :mqtt_site, "mqtt_site"})

    device_id =
      credential_scope_field(cred, {:device_id, "device_id", :mqtt_device_id, "mqtt_device_id"})

    perm_opts =
      []
      |> maybe_put_opt(:device_id, device_id)
      |> maybe_put_opt(:max_payload, Keyword.get(opts, :max_payload))

    case MqttClientPermissions.callout_permissions(vendor, site, perm_opts) do
      {:ok, permissions} ->
        now = Keyword.get(opts, :now, System.system_time(:second))

        ttl =
          Application.get_env(
            :serviceradar,
            :nats_certificate_grant_ttl_seconds,
            @default_grant_ttl_seconds
          )

        {:allow, Map.put(permissions, :expires_at, now + ttl)}

      {:error, reason} ->
        {:deny, "mqtt client scope rejected: #{reason}"}
    end
  end

  defp tls_admitted?(%{tls_version: version}, _allow_insecure)
       when is_binary(version) and version != "", do: true

  defp tls_admitted?(_request, true), do: true
  defp tls_admitted?(_request, _allow_insecure), do: false

  defp active_credential?(cred) when is_map(cred) do
    state = Map.get(cred, :rotation_state) || Map.get(cred, "rotation_state")
    state not in [:disabled, "disabled"]
  end

  defp active_credential?(_), do: false

  defp credential_username(cred) when is_map(cred) do
    Map.get(cred, :username) || Map.get(cred, "username")
  end

  defp password_matches?(cred, candidate_password) do
    case extract_password(cred) do
      expected when is_binary(expected) and expected != "" ->
        secure_compare(expected, candidate_password)

      _ ->
        false
    end
  end

  defp extract_password(cred) do
    payload =
      decode_secret_payload(Map.get(cred, :secret_payload) || Map.get(cred, "secret_payload"))

    case payload do
      %{} = map ->
        map["password"] || map["mqtt_password"] || map[:password] || map[:mqtt_password]

      value when is_binary(value) ->
        value

      _ ->
        nil
    end
  end

  defp credential_scope_field(cred, {atom_key, str_key, mqtt_atom_key, mqtt_str_key}) do
    metadata = Map.get(cred, :metadata) || Map.get(cred, "metadata") || %{}

    payload =
      decode_secret_payload(Map.get(cred, :secret_payload) || Map.get(cred, "secret_payload"))

    lookup_scope(metadata, mqtt_str_key, str_key, mqtt_atom_key, atom_key) ||
      lookup_scope(payload, mqtt_str_key, str_key, mqtt_atom_key, atom_key) ||
      Map.get(cred, str_key) ||
      Map.get(cred, atom_key)
  end

  defp lookup_scope(%{} = map, mqtt_str_key, str_key, mqtt_atom_key, atom_key) do
    Map.get(map, mqtt_str_key) ||
      Map.get(map, str_key) ||
      Map.get(map, mqtt_atom_key) ||
      Map.get(map, atom_key)
  end

  defp lookup_scope(_other, _mqtt_str_key, _str_key, _mqtt_atom_key, _atom_key), do: nil

  defp decode_secret_payload(%{} = map), do: map

  defp decode_secret_payload(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, %{} = map} -> map
      _ -> binary
    end
  end

  defp decode_secret_payload(_), do: nil

  defp secure_compare(a, b) when is_binary(a) and is_binary(b) do
    :crypto.hash_equals(:crypto.hash(:sha256, a), :crypto.hash(:sha256, b))
  end

  defp maybe_put_opt(opts, _key, nil), do: opts
  defp maybe_put_opt(opts, _key, ""), do: opts
  defp maybe_put_opt(opts, key, value), do: Keyword.put(opts, key, value)
end
