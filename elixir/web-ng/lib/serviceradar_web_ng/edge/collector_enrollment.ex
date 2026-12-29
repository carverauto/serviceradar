defmodule ServiceRadarWebNG.Edge.CollectorEnrollment do
  @moduledoc """
  Issue enrollment credentials and redeem the signed token for collector files.

  Management callers supply the authenticated actor to Ash. Downloads use
  the package-bound token and consume it only after preparing the requested
  representation, including any required certificate material.
  """

  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator
  alias ServiceRadarWebNG.Edge.CollectorBundleGenerator.Configuration
  alias ServiceRadarWebNG.Edge.EnrollmentToken

  require Ash.Query

  def issue(attrs, actor, base_url) do
    secret = EnrollmentToken.generate_secret()
    config_filename = if attrs.collector_type == :bmp, do: "", else: Configuration.filename(attrs)

    with {:ok, {_token, token_hash, ^secret}} <-
           EnrollmentToken.generate("pending", secret: secret, base_url: base_url, config_filename: config_filename),
         {:ok, package} <-
           CollectorPackage
           |> Ash.Changeset.for_create(
             :create,
             Map.merge(attrs, %{token_hash: token_hash, token_expires_at: EnrollmentToken.expiry_datetime()})
           )
           |> Ash.create(actor: actor),
         {:ok, {token, ^token_hash, ^secret}} <-
           EnrollmentToken.generate(package.id,
             secret: secret,
             base_url: base_url,
             config_filename: config_filename
           ) do
      {:ok, package, token}
    end
  end

  def parse_preflight_headers(host_certs, skip_overwrite) do
    with {:ok, certs} <- parse_host_certs_header(host_certs),
         {:ok, skip?} <- parse_skip_overwrite_header(skip_overwrite) do
      {:ok, [host_certs: certs, skip_overwrite: skip?]}
    end
  end

  def redeem(package_id, token, source_ip, format, opts \\ []) when format in [:files, :tarball] do
    with {:ok, package} <- get_package(package_id),
         :ok <- validate_package_ready(package),
         :ok <- validate_download_token(package, token),
         {:ok, creds} <- get_nats_creds(package),
         {:ok, key} <- get_tls_key(package),
         :ok <- validate_client_preflight(package, key, opts),
         {:ok, content} <- prepare(format, package, creds, key),
         {:ok, downloaded} <- mark_downloaded(package, source_ip) do
      {:ok, downloaded, content}
    end
  end

  defp parse_host_certs_header(nil), do: {:ok, nil}
  defp parse_host_certs_header(""), do: {:ok, nil}
  defp parse_host_certs_header("complete"), do: {:ok, :complete}
  defp parse_host_certs_header("partial"), do: {:ok, :partial}
  defp parse_host_certs_header("absent"), do: {:ok, :absent}
  defp parse_host_certs_header(_), do: {:error, :invalid_preflight_header}

  defp parse_skip_overwrite_header(nil), do: {:ok, false}
  defp parse_skip_overwrite_header(""), do: {:ok, false}
  defp parse_skip_overwrite_header("true"), do: {:ok, true}
  defp parse_skip_overwrite_header("false"), do: {:ok, false}
  defp parse_skip_overwrite_header(_), do: {:error, :invalid_preflight_header}

  defp validate_client_preflight(%{collector_type: type}, _key, _opts) when type in [:falcosidekick, :bmp, :gnmi], do: :ok

  defp validate_client_preflight(_package, key, opts) do
    host_certs = Keyword.get(opts, :host_certs)
    skip_overwrite = Keyword.get(opts, :skip_overwrite, false)

    cond do
      is_nil(host_certs) -> :ok
      is_nil(key) and host_certs != :complete -> {:error, :host_certs_required}
      not is_nil(key) and skip_overwrite and host_certs != :absent -> {:error, :certs_exist}
      true -> :ok
    end
  end

  defp prepare(:tarball, package, creds, key) do
    collector_bundle_generator().create_tarball(package, creds, key, [])
  end

  defp prepare(:files, package, creds, key) do
    with {:ok, entries} <- collector_bundle_generator().bundle_files(package, creds, key, []) do
      files = Map.new(entries)
      name = Configuration.filename(package)

      {config, script} =
        if package.collector_type == :falcosidekick, do: {name, "deploy.sh"}, else: {"config/#{name}", "update.sh"}

      with {:ok, configuration} <- Map.fetch(files, config),
           {:ok, installer} <- Map.fetch(files, script),
           true <- Enum.all?(files, fn {_, content} -> is_binary(content) and String.valid?(content) end) do
        {:ok,
         %{
           files: files,
           nats_creds_file: creds,
           collector_config: configuration,
           collector_config_filename: name,
           install_script: installer
         }}
      else
        _ -> {:error, :invalid_bundle_files}
      end
    end
  end

  # The cloak-encrypted bundle secrets are `decrypt_by_default([])`, so they
  # must be explicitly loaded here; otherwise every download fails with
  # `:nats_creds_invalid` even for a fully provisioned package.
  defp get_package(package_id) do
    case CollectorPackage
         |> Ash.Query.for_read(:read)
         |> Ash.Query.filter(id == ^package_id)
         |> Ash.Query.load(edge_site: :nats_leaf_server)
         |> Ash.Query.load([:nats_creds_ciphertext, :tls_key_pem_ciphertext])
         |> Ash.read_one(actor: nil, authorize?: false) do
      {:ok, nil} -> {:error, :not_found}
      {:ok, package} -> {:ok, package}
      {:error, error} -> {:error, error}
    end
  end

  defp validate_package_ready(package) do
    if package.status == :ready do
      :ok
    else
      {:error, :not_ready}
    end
  end

  defp validate_download_token(package, token) do
    cond do
      is_nil(package.download_token_hash) ->
        {:error, :invalid_token}

      DateTime.after?(DateTime.utc_now(), package.download_token_expires_at) ->
        {:error, :token_expired}

      true ->
        verify_download_token(package, token)
    end
  end

  defp verify_download_token(package, token) do
    token = String.trim(to_string(token || ""))

    if token == "" do
      {:error, :invalid_token}
    else
      verify_enrollment_token(package, token)
    end
  end

  defp verify_enrollment_token(package, token) do
    with {:ok, decoded} <- EnrollmentToken.decode(token),
         :ok <- verify_package_match(decoded.package_id, package.id),
         :ok <- verify_token_not_expired(decoded.expires_at),
         :ok <- verify_token_secret(decoded.secret, package.download_token_hash) do
      :ok
    else
      {:error, :token_expired} -> {:error, :token_expired}
      {:error, _reason} -> {:error, :invalid_token}
    end
  end

  defp verify_package_match(package_id, package_id), do: :ok
  defp verify_package_match(_decoded_id, _package_id), do: {:error, :invalid_token}

  defp verify_token_not_expired(expires_at) do
    if EnrollmentToken.expired?(expires_at), do: {:error, :token_expired}, else: :ok
  end

  defp verify_token_secret(secret, hash) do
    if EnrollmentToken.verify_secret(secret, hash), do: :ok, else: {:error, :invalid_token}
  end

  defp get_nats_creds(package) do
    # AshCloak exposes the decrypted credential as a calculation. Loading it
    # returns the plaintext; the encrypted column is encrypted_nats_creds_ciphertext.
    case cloak_plaintext(package.nats_creds_ciphertext) do
      {:ok, creds} when creds != "" -> {:ok, creds}
      {:ok, _} -> {:error, :nats_creds_empty}
      :missing -> {:error, :nats_creds_not_found}
      :invalid -> {:error, :nats_creds_invalid}
    end
  end

  defp get_tls_key(%{tls_cert_pem: nil, ca_chain_pem: nil}), do: {:ok, nil}

  defp get_tls_key(package) do
    if is_nil(package.tls_cert_pem) or is_nil(package.ca_chain_pem) do
      {:error, :tls_cert_not_found}
    else
      case cloak_plaintext(package.tls_key_pem_ciphertext) do
        {:ok, key} when key != "" -> {:ok, key}
        {:ok, _} -> {:error, :tls_key_empty}
        :missing -> {:error, :tls_key_not_found}
        :invalid -> {:error, :tls_key_invalid}
      end
    end
  end

  defp cloak_plaintext(nil), do: :missing
  defp cloak_plaintext(%Ash.NotLoaded{}), do: :missing
  defp cloak_plaintext(value) when is_binary(value), do: {:ok, value}
  defp cloak_plaintext(_value), do: :invalid

  defp mark_downloaded(package, source_ip) do
    package
    |> Ash.Changeset.new()
    |> Ash.Changeset.set_argument(:downloaded_by_ip, source_ip)
    |> Ash.Changeset.for_update(:download, %{})
    |> Ash.update(actor: nil, authorize?: false)
  end

  defp collector_bundle_generator do
    Application.get_env(
      :serviceradar_web_ng,
      :collector_bundle_generator,
      CollectorBundleGenerator
    )
  end
end
