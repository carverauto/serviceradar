defmodule ServiceRadar.NATS.MqttClientAuthenticator do
  @moduledoc """
  Authenticates camera MQTT clients connecting with username/password over TLS
  against the unified CNPG credential model (`platform.network_credential_secrets`).

  Only dedicated broker credentials are admitted: provider `"nats-mqtt"` with
  credential kind `:username_password`, whose `metadata` carries the `"vendor"`
  and `"site"` publish scope. Credentials for other integrations (for example
  camera management passwords) never become broker publishing credentials.

  Never reads credentials from Kubernetes Secrets, Helm values, or environment
  variables. Plaintext (non-TLS) MQTT authentication requests are refused by
  default unless `:nats_mqtt_allow_insecure_plaintext` is explicitly set to
  `true` for isolated lab environments.

  Admitted clients receive strict publish-only NATS permissions from
  `ServiceRadar.NATS.MqttClientPermissions` scoped to
  `mqtt.events.<vendor>.<site>.>` with `subscribe.deny: [">"]` and a bounded
  payload limit.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.NetworkCredentialSecret
  alias ServiceRadar.NATS.MqttClientPermissions

  require Ash.Query
  require Logger

  @mqtt_provider "nats-mqtt"
  @mqtt_credential_kind :username_password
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
      provider == ^@mqtt_provider and credential_kind == ^@mqtt_credential_kind and
        username == ^username and rotation_state != :disabled
    )
    |> Ash.read(actor: actor, page: false)
  end

  defp fetch_secret_credentials([], _actor), do: {:ok, []}

  defp fetch_secret_credentials(ids, actor) do
    NetworkCredentialSecret.list_secrets_by_ids(ids, actor: actor, load: [:secret_payload])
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
        mqtt_credential?(cred) and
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
    metadata = Map.get(cred, :metadata) || %{}
    perm_opts = maybe_put_opt([], :max_payload, Keyword.get(opts, :max_payload))

    case MqttClientPermissions.callout_permissions(
           Map.get(metadata, "vendor"),
           Map.get(metadata, "site"),
           perm_opts
         ) do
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

  defp mqtt_credential?(cred) do
    Map.get(cred, :provider) == @mqtt_provider and
      Map.get(cred, :credential_kind) == @mqtt_credential_kind
  end

  defp active_credential?(cred), do: Map.get(cred, :rotation_state) != :disabled

  defp credential_username(cred), do: Map.get(cred, :username)

  defp password_matches?(cred, candidate_password) do
    case extract_password(cred) do
      expected when is_binary(expected) and expected != "" ->
        secure_compare(expected, candidate_password)

      _ ->
        false
    end
  end

  defp extract_password(cred) do
    case decode_secret_payload(Map.get(cred, :secret_payload)) do
      %{"password" => password} -> password
      _ -> nil
    end
  end

  defp decode_secret_payload(%{} = map), do: map

  defp decode_secret_payload(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, %{} = map} -> map
      _ -> nil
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
