defmodule ServiceRadar.Observability.OtxCredentialResolver do
  @moduledoc """
  Resolves the core AlienVault OTX API credential through the credential broker.

  Settings store a `NetworkCredentialSecret` ID, never the plaintext token. Each
  resolution goes through a persisted, audited broker grant.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Credentials.CredentialBrokerGrant
  alias ServiceRadar.Credentials.SecretBroker

  @secret_ref_prefix "credentialref:network-credential-secret:"
  @provider "alienvault-otx-core"

  @type error_reason ::
          :invalid_otx_credential_ref
          | :invalid_otx_credential
          | :empty_otx_credential
          | {:grant_issue_failed, term()}
          | {:secret_resolution_failed, term()}

  @doc "Resolves a stored credential-secret ID to the OTX API token."
  @spec resolve(term(), keyword()) :: {:ok, String.t()} | {:error, error_reason()}
  def resolve(ref, opts \\ [])

  def resolve(ref, opts) when is_binary(ref) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:otx_credential))
    grant_issuer = Keyword.get(opts, :grant_issuer, &default_grant_issuer/2)
    secret_resolver = Keyword.get(opts, :secret_resolver, &default_secret_resolver/2)

    with {:ok, secret_id} <- parse_secret_id(ref),
         {:ok, grant} <- issue_grant(grant_issuer, secret_id, actor),
         {:ok, resolved} <- resolve_secret(secret_resolver, grant, actor),
         :ok <- validate_secret(resolved) do
      present_token(Map.get(resolved, :value))
    end
  end

  def resolve(_ref, _opts), do: {:error, :invalid_otx_credential_ref}

  defp parse_secret_id(ref) do
    candidate = ref |> String.trim() |> String.replace_prefix(@secret_ref_prefix, "")

    case Ecto.UUID.cast(candidate) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_otx_credential_ref}
    end
  end

  defp issue_grant(issuer, secret_id, actor) do
    attrs = %{
      secret_id: secret_id,
      grant_type: "threat_intel_feed_credential",
      consumer_kind: :service_monitoring,
      consumer_id: "threat-intel:otx",
      purpose: "threat_intel_sync",
      target_kind: "threat_intel_feed",
      target_id: @provider,
      resolution_location: :control_plane,
      allowed_methods: ["GET"],
      allowed_hosts: ["otx.alienvault.com"],
      allowed_ports: [443],
      metadata: %{"provider" => @provider, "source" => "core-scheduled"},
      ttl_seconds: 1_800
    }

    case issuer.(attrs, actor) do
      {:ok, grant} -> {:ok, grant}
      {:error, reason} -> {:error, {:grant_issue_failed, reason}}
      other -> {:error, {:grant_issue_failed, {:invalid_result, other}}}
    end
  end

  defp resolve_secret(resolver, grant, actor) do
    case resolver.(grant, actor: actor, audit?: true) do
      {:ok, resolved} -> {:ok, resolved}
      {:error, reason} -> {:error, {:secret_resolution_failed, reason}}
      other -> {:error, {:secret_resolution_failed, {:invalid_result, other}}}
    end
  end

  defp validate_secret(%{secret: secret}) when is_map(secret) do
    provider = Map.get(secret, :provider) || Map.get(secret, "provider")
    kind = Map.get(secret, :credential_kind) || Map.get(secret, "credential_kind")

    if provider == @provider and kind in [:api_token, "api_token"] do
      :ok
    else
      {:error, :invalid_otx_credential}
    end
  end

  defp validate_secret(_resolved), do: {:error, :invalid_otx_credential}

  defp present_token(token) when is_binary(token) do
    case String.trim(token) do
      "" -> {:error, :empty_otx_credential}
      value -> {:ok, value}
    end
  end

  defp present_token(_token), do: {:error, :empty_otx_credential}

  defp default_grant_issuer(attrs, actor) do
    attrs
    |> CredentialBrokerGrant.issue_attrs()
    |> CredentialBrokerGrant.issue_grant(actor: actor)
  end

  defp default_secret_resolver(grant, opts), do: SecretBroker.resolve_with_grant(grant, opts)
end
