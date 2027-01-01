defmodule ServiceRadar.Edge.CollectorAttestation do
  @moduledoc """
  Attested enrollment and mTLS renewal contract for unified collectors.

  Handles:
  - Kubernetes projected ServiceAccount token enrollment (`"kubernetes"` mode)
  - Docker Compose scoped bootstrap token enrollment (`"token"` mode)
  - mTLS certificate renewal bound to an existing `CollectorInstance`
  - Strict PKCS#10 CSR verification and short-lived PKIX leaf signing
  """

  alias Ash.Error.Query.InvalidArgument
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.CollectorInstance
  alias ServiceRadar.Edge.CollectorPackage
  alias ServiceRadar.Edge.ComponentCertificate
  alias ServiceRadar.Edge.ComponentCertificateAuthority, as: Authority
  alias ServiceRadar.Edge.KubernetesTokenReviewer
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.ManagedComponentRegistration
  alias ServiceRadar.Edge.PubSub
  alias ServiceRadar.Edge.RevokedComponentCertificate

  require Ash.Query

  @default_ttl_hours 24
  @min_ttl_hours 1
  @max_ttl_hours 168

  @oid_rsa_encryption {1, 2, 840, 113_549, 1, 1, 1}
  @oid_ec_public_key {1, 2, 840, 10_045, 2, 1}
  @oid_ed25519 {1, 3, 101, 112}
  @oid_secp256r1 {1, 2, 840, 10_045, 3, 1, 7}
  @oid_secp384r1 {1, 3, 132, 0, 34}
  @oid_secp521r1 {1, 3, 132, 0, 35}
  @allowed_ec_curves [@oid_secp256r1, @oid_secp384r1, @oid_secp521r1]
  @min_rsa_modulus_bits 2048

  @oid_common_name {2, 5, 4, 3}
  @oid_org_unit {2, 5, 4, 11}
  @oid_organization {2, 5, 4, 10}
  @oid_basic_constraints {2, 5, 29, 19}
  @oid_key_usage {2, 5, 29, 15}
  @oid_ext_key_usage {2, 5, 29, 37}
  @oid_subject_alt_name {2, 5, 29, 17}
  @oid_server_auth {1, 3, 6, 1, 5, 5, 7, 3, 1}
  @oid_client_auth {1, 3, 6, 1, 5, 5, 7, 3, 2}
  @oid_subject_key_id {2, 5, 29, 14}
  @oid_authority_key_id {2, 5, 29, 35}
  @oid_sha256_with_rsa {1, 2, 840, 113_549, 1, 1, 11}
  @oid_ecdsa_with_sha256 {1, 2, 840, 10_045, 4, 3, 2}

  @private_key_types [
    :RSAPrivateKey,
    :DSAPrivateKey,
    :ECPrivateKey,
    :PrivateKeyInfo,
    :EncryptedPrivateKeyInfo
  ]

  @type enroll_result :: %{
          collector_id: Ecto.UUID.t(),
          component_id: String.t(),
          instance_id: String.t(),
          generation: pos_integer(),
          certificate_pem: String.t(),
          ca_chain_pem: String.t(),
          expires_at: DateTime.t()
        }

  @type renew_result :: %{
          certificate_pem: String.t(),
          ca_chain_pem: String.t(),
          expires_at: DateTime.t(),
          generation: pos_integer()
        }

  @doc """
  Enrolls one collector instance using workload attestation (`"kubernetes"` or `"token"`).

  Expected `params` keys (string keys matching the JSON API):
  `"mode"`, `"collector_type"`, `"token"`, `"csr_pem"`, `"instance_id"`,
  `"workload_name"`, `"namespace"`, `"node_name"`, `"pod_ip"`, `"host_ip"`,
  `"image_digest"`, and optional `"ttl_hours"`.
  """
  @spec enroll_attested(map(), keyword()) :: {:ok, enroll_result()} | {:error, term()}
  def enroll_attested(params, opts \\ [])

  def enroll_attested(params, opts) when is_map(params) do
    actor = SystemActor.system(:collector_attestation)
    write_opts = [actor: actor]
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with {:ok, attested} <- verify_attestation(params, now, opts),
         {:ok, instance_id} <- require_param(params, "instance_id", :invalid_instance_id),
         {:ok, workload_name} <- require_param(params, "workload_name", :invalid_workload_name),
         {:ok, csr_pem} <- require_param(params, "csr_pem", :invalid_csr),
         {:ok, csr_info} <- verify_csr(csr_pem),
         ttl_hours = clamp_ttl_hours(params["ttl_hours"]),
         {:ok, bound} <- bind_logical_collector(attested, instance_id, params, write_opts),
         {:ok, signed} <-
           sign_verified_csr(
             csr_info,
             %{
               collector_type: attested.collector_type,
               deployment_mode: attested.deployment_mode,
               instance_id: instance_id,
               namespace: attested.namespace,
               ttl_hours: ttl_hours,
               now: now
             },
             opts
           ),
         {:ok, result} <-
           persist_enrollment(
             bound,
             signed,
             %{
               instance_id: instance_id,
               workload_name: workload_name,
               namespace: optional_string(params["namespace"]) || attested.namespace,
               node_name: optional_string(params["node_name"]),
               pod_ip: optional_ip(params["pod_ip"]),
               host_ip: optional_ip(params["host_ip"]),
               image_digest: optional_string(params["image_digest"]),
               now: now
             },
             write_opts
           ) do
      notify_policy_changed()
      {:ok, result}
    end
  end

  def enroll_attested(_, _), do: {:error, :invalid_request}

  @doc """
  Renews an active collector instance certificate in the same issuance generation.

  `presented_cert_fingerprint` must be the lowercase SHA-256 hex digest of the
  mTLS client certificate authenticated by the HTTP edge.
  """
  @spec renew_instance(map(), String.t(), keyword()) :: {:ok, renew_result()} | {:error, term()}
  def renew_instance(params, presented_cert_fingerprint, opts \\ [])

  def renew_instance(params, presented_cert_fingerprint, opts)
      when is_map(params) and is_binary(presented_cert_fingerprint) do
    actor = SystemActor.system(:collector_attestation)
    write_opts = [actor: actor]
    now = Keyword.get(opts, :now, DateTime.utc_now())
    fingerprint = String.downcase(String.trim(presented_cert_fingerprint))

    with :ok <- validate_fingerprint(fingerprint),
         {:ok, csr_pem} <- require_param(params, "csr_pem", :invalid_csr),
         {:ok, csr_info} <- verify_csr(csr_pem),
         ttl_hours = clamp_ttl_hours(params["ttl_hours"]),
         {:ok, context} <- load_renewal_context(fingerprint, now, write_opts),
         :ok <- maybe_reverify_token(params, context, opts),
         {:ok, signed} <-
           sign_verified_csr(
             csr_info,
             %{
               collector_type: context.package.collector_type,
               deployment_mode: context.package.deployment_mode,
               instance_id: context.instance.instance_id,
               namespace:
                 get_in(context.package.metadata || %{}, ["namespace"]) ||
                   context.instance.namespace,
               ttl_hours: ttl_hours,
               now: now
             },
             opts
           ),
         {:ok, result} <-
           persist_renewal(
             context,
             signed,
             %{
               workload_name: optional_string(params["workload_name"]),
               node_name: optional_string(params["node_name"]),
               pod_ip: optional_ip(params["pod_ip"]),
               host_ip: optional_ip(params["host_ip"]),
               image_digest: optional_string(params["image_digest"]),
               now: now
             },
             write_opts
           ) do
      notify_policy_changed()
      {:ok, result}
    end
  end

  def renew_instance(_, _, _), do: {:error, :invalid_request}

  @doc "Clamps requested certificate TTL in hours to `#{@min_ttl_hours}..#{@max_ttl_hours}` (default #{@default_ttl_hours})."
  @spec clamp_ttl_hours(term()) :: pos_integer()
  def clamp_ttl_hours(value) when is_integer(value) do
    value |> max(@min_ttl_hours) |> min(@max_ttl_hours)
  end

  def clamp_ttl_hours(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} -> clamp_ttl_hours(parsed)
      _ -> @default_ttl_hours
    end
  end

  def clamp_ttl_hours(_), do: @default_ttl_hours

  @doc "Derives a deterministic, PKIX-safe `component_id` from a `workload_identity`."
  @spec component_id_for(String.t()) :: String.t()
  def component_id_for(workload_identity) when is_binary(workload_identity) do
    hash8 =
      :sha256
      |> :crypto.hash(workload_identity)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 8)

    slug =
      workload_identity
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 48)
      |> String.trim_trailing("-")

    "col-#{slug}-#{hash8}"
  end

  @doc "Verifies a scoped Docker Compose bootstrap token in constant time."
  @spec verify_bootstrap_token(String.t(), atom(), keyword()) ::
          {:ok, map()} | {:error, :invalid_token | :unauthorized_token | :token_expired}
  def verify_bootstrap_token(token, collector_type, opts \\ [])

  def verify_bootstrap_token(token, collector_type, opts)
      when is_binary(token) and is_atom(collector_type) do
    trimmed = String.trim(token)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    if trimmed == "" do
      {:error, :invalid_token}
    else
      configured =
        Keyword.get(opts, :bootstrap_tokens) ||
          Application.get_env(:serviceradar, :collector_bootstrap_tokens, [])

      presented_digest = sha256_hex(trimmed)

      match_bootstrap_entry(configured, presented_digest, collector_type, now)
    end
  end

  def verify_bootstrap_token(_, _, _), do: {:error, :invalid_token}

  @doc """
  Parses and verifies a PKCS#10 PEM CSR (proving private-key possession and
  enforcing minimum key strength). Rejects private keys immediately.
  """
  @spec verify_csr(String.t()) :: {:ok, map()} | {:error, atom()}
  def verify_csr(csr_pem) when is_binary(csr_pem) do
    cond do
      String.contains?(csr_pem, "PRIVATE KEY") ->
        {:error, :private_key}

      not String.valid?(csr_pem) ->
        {:error, :invalid_csr}

      true ->
        case :public_key.pem_decode(csr_pem) do
          [{:CertificationRequest, der, :not_encrypted}] ->
            verify_csr_der(der)

          entries when is_list(entries) ->
            if Enum.any?(entries, fn {type, _, _} -> type in @private_key_types end),
              do: {:error, :private_key},
              else: {:error, :invalid_csr}

          _ ->
            {:error, :invalid_csr}
        end
    end
  rescue
    _ -> {:error, :invalid_csr}
  end

  def verify_csr(_), do: {:error, :invalid_csr}

  @doc false
  def sign_csr_with_ca(csr_info, cert_spec, ca_cert_pem, ca_key_pem) do
    with {:ok, ca_cert_der} <- decode_single_cert_pem(ca_cert_pem),
         {:ok, ca_private_key} <- decode_single_key_pem(ca_key_pem) do
      sign_csr_der_with_ca(csr_info, cert_spec, ca_cert_der, ca_cert_pem, ca_private_key)
    end
  end

  # Attestation verification

  defp verify_attestation(params, now, opts) do
    mode = params["mode"]
    collector_type = params["collector_type"]
    token = params["token"]

    case mode do
      "kubernetes" ->
        with {:ok, verified} <- KubernetesTokenReviewer.verify(token, collector_type, opts),
             component_type when is_binary(component_type) <-
               ManagedComponentRegistration.service_for(verified.collector_type) do
          {:ok,
           %{
             deployment_mode: :kubernetes,
             attestation_mode: :kubernetes_sa,
             collector_type: verified.collector_type,
             component_type: component_type,
             namespace: verified.namespace,
             service_account: verified.service_account,
             workload_identity: verified.workload_identity,
             site: verified.namespace
           }}
        else
          nil -> {:error, :unsupported_collector_type}
          error -> error
        end

      "token" ->
        with {:ok, type_atom} <- KubernetesTokenReviewer.parse_collector_type(collector_type),
             {:ok, entry} <-
               verify_bootstrap_token(token, type_atom, Keyword.put(opts, :now, now)),
             component_type when is_binary(component_type) <-
               ManagedComponentRegistration.service_for(type_atom) do
          project = entry.project
          service = entry.service

          {:ok,
           %{
             deployment_mode: :docker_compose,
             attestation_mode: :bootstrap_token,
             collector_type: type_atom,
             component_type: component_type,
             namespace: entry.namespace || project,
             service_account: nil,
             workload_identity: "compose:#{project}:#{service}:#{type_atom}",
             site: project
           }}
        else
          nil -> {:error, :unsupported_collector_type}
          error -> error
        end

      _ ->
        {:error, :unsupported_attestation_mode}
    end
  end

  defp match_bootstrap_entry(entries, presented_digest, collector_type, now)
       when is_list(entries) do
    Enum.find_value(entries, {:error, :unauthorized_token}, fn entry ->
      expected_digest = bootstrap_entry_digest(entry)
      entry_type = entry_collector_type(entry)

      with true <- is_binary(expected_digest) and byte_size(expected_digest) == 64,
           true <- :crypto.hash_equals(expected_digest, presented_digest),
           true <- is_nil(entry_type) or entry_type == collector_type do
        if bootstrap_expired?(entry, now) do
          {:error, :token_expired}
        else
          {:ok,
           %{
             project: fetch_entry_string(entry, "project", :project) || "default",
             service:
               fetch_entry_string(entry, "service", :service) || Atom.to_string(collector_type),
             namespace: fetch_entry_string(entry, "namespace", :namespace)
           }}
        end
      else
        _ -> nil
      end
    end)
  end

  defp match_bootstrap_entry(entries, presented_digest, collector_type, now)
       when is_map(entries) do
    list =
      Enum.map(entries, fn {token_or_hash, meta} when is_map(meta) ->
        if Map.has_key?(meta, "token_sha256") or Map.has_key?(meta, :token_sha256) or
             Map.has_key?(meta, "token") or Map.has_key?(meta, :token) do
          meta
        else
          Map.put(meta, "token", token_or_hash)
        end
      end)

    match_bootstrap_entry(list, presented_digest, collector_type, now)
  end

  defp match_bootstrap_entry(_, _, _, _), do: {:error, :unauthorized_token}

  defp bootstrap_entry_digest(entry) when is_map(entry) do
    cond do
      is_binary(entry["token_sha256"]) -> String.downcase(String.trim(entry["token_sha256"]))
      is_binary(entry[:token_sha256]) -> String.downcase(String.trim(entry[:token_sha256]))
      is_binary(entry["token"]) -> sha256_hex(String.trim(entry["token"]))
      is_binary(entry[:token]) -> sha256_hex(String.trim(entry[:token]))
      true -> nil
    end
  end

  defp bootstrap_entry_digest(_), do: nil

  defp entry_collector_type(entry) do
    raw = Map.get(entry, "collector_type") || Map.get(entry, :collector_type)

    if is_nil(raw) do
      nil
    else
      case KubernetesTokenReviewer.parse_collector_type(raw) do
        {:ok, atom} -> atom
        {:error, _} -> :invalid
      end
    end
  end

  defp bootstrap_expired?(entry, now) do
    case Map.get(entry, "expires_at") || Map.get(entry, :expires_at) do
      %DateTime{} = expires_at ->
        DateTime.compare(now, expires_at) != :lt

      iso when is_binary(iso) ->
        case DateTime.from_iso8601(iso) do
          {:ok, expires_at, _offset} -> DateTime.compare(now, expires_at) != :lt
          _ -> true
        end

      nil ->
        false

      _ ->
        true
    end
  end

  defp fetch_entry_string(map, str_key, atom_key) do
    case Map.get(map, str_key) || Map.get(map, atom_key) do
      value when is_binary(value) ->
        trimmed = String.trim(value)
        if trimmed == "", do: nil, else: trimmed

      _ ->
        nil
    end
  end

  # Binding and persistence

  defp bind_logical_collector(attested, instance_id, params, write_opts) do
    component_id = component_id_for(attested.workload_identity)
    partition_id = optional_string(params["namespace"]) || attested.namespace || "default"
    hostname = optional_string(params["workload_name"])

    transaction([CollectorPackage, ManagedComponent, CollectorInstance], fn ->
      with {:ok, package} <- upsert_package(attested, hostname, params, write_opts),
           :ok <- ensure_package_not_revoked(package),
           {:ok, component} <-
             find_or_enroll_component(package, component_id, attested, partition_id, write_opts),
           :ok <- ensure_component_not_blocked(component),
           {:ok, existing_instance} <- find_instance(package.id, instance_id, write_opts),
           :ok <- ensure_instance_not_revoked(existing_instance) do
        {:ok, %{package: package, component: component, existing_instance: existing_instance}}
      end
    end)
  end

  defp upsert_package(attested, hostname, params, write_opts) do
    metadata =
      %{"workload_identity" => attested.workload_identity}
      |> maybe_put("namespace", attested.namespace)
      |> maybe_put("service_account", attested.service_account)
      |> maybe_put("pool_id", optional_string(params["pool_id"]))

    attrs = %{
      collector_type: attested.collector_type,
      site: attested.site || "default",
      hostname: hostname,
      deployment_mode: attested.deployment_mode,
      attestation_mode: attested.attestation_mode,
      workload_identity: attested.workload_identity,
      metadata: metadata
    }

    CollectorPackage
    |> Ash.Changeset.for_create(:create_attested, attrs, write_opts)
    |> Ash.create(write_opts)
  end

  defp ensure_package_not_revoked(%CollectorPackage{status: :revoked}),
    do: {:error, :collector_revoked}

  defp ensure_package_not_revoked(%CollectorPackage{}), do: :ok

  defp find_or_enroll_component(package, component_id, attested, partition_id, write_opts) do
    case ManagedComponent
         |> Ash.Query.filter(component_id == ^component_id)
         |> Ash.Query.lock(:for_update)
         |> Ash.read_one(write_opts) do
      {:ok, %ManagedComponent{} = component} ->
        {:ok, component}

      {:ok, nil} ->
        attrs = %{
          component_id: component_id,
          component_type: attested.component_type,
          partition_id: partition_id,
          host_agent_id: nil,
          collector_id: package.id,
          attestation_mode: attested.attestation_mode
        }

        ManagedComponent
        |> Ash.Changeset.for_create(:enroll, attrs, write_opts)
        |> Ash.create(write_opts)

      error ->
        error
    end
  end

  defp ensure_component_not_blocked(%ManagedComponent{blocked: true}),
    do: {:error, :collector_revoked}

  defp ensure_component_not_blocked(%ManagedComponent{}), do: :ok

  defp find_instance(package_id, instance_id, write_opts) do
    CollectorInstance
    |> Ash.Query.filter(collector_package_id == ^package_id and instance_id == ^instance_id)
    |> Ash.read_one(write_opts)
  end

  defp ensure_instance_not_revoked(%CollectorInstance{status: :revoked}),
    do: {:error, :instance_revoked}

  defp ensure_instance_not_revoked(_), do: :ok

  defp persist_enrollment(bound, signed, meta, write_opts) do
    %{package: package, component: component} = bound

    transaction([ManagedComponent, ComponentCertificate, CollectorInstance], fn ->
      with {:ok, locked_component} <- lock_component(component.component_id, write_opts),
           :ok <- ensure_component_not_blocked(locked_component),
           true <-
             locked_component.generation == component.generation || {:error, :stale_generation},
           {:ok, current_instance} <- find_instance(package.id, meta.instance_id, write_opts),
           :ok <- ensure_instance_not_revoked(current_instance),
           {:ok, _cert_record} <-
             record_certificate(locked_component, signed, meta.instance_id, write_opts),
           {:ok, instance} <-
             upsert_instance(
               current_instance,
               package,
               locked_component,
               signed,
               meta,
               write_opts
             ) do
        PubSub.broadcast_collector_instances_observed(%{
          collector_id: package.id,
          component_id: locked_component.component_id,
          instance_id: instance.instance_id,
          event: :enrolled
        })

        {:ok,
         %{
           collector_id: package.id,
           component_id: locked_component.component_id,
           instance_id: instance.instance_id,
           generation: locked_component.generation,
           certificate_pem: signed.certificate_pem,
           ca_chain_pem: signed.ca_chain_pem,
           expires_at: signed.not_after
         }}
      end
    end)
  end

  defp upsert_instance(nil, package, component, signed, meta, write_opts) do
    attrs = %{
      collector_package_id: package.id,
      component_id: component.component_id,
      instance_id: meta.instance_id,
      workload_name: meta.workload_name,
      namespace: meta.namespace,
      node_name: meta.node_name,
      pod_ip: meta.pod_ip,
      host_ip: meta.host_ip,
      image_digest: meta.image_digest,
      generation: component.generation,
      current_certificate_fingerprint: signed.fingerprint,
      certificate_expires_at: signed.not_after,
      last_enrolled_at: meta.now
    }

    CollectorInstance
    |> Ash.Changeset.for_create(:enroll, attrs, write_opts)
    |> Ash.create(write_opts)
  end

  defp upsert_instance(
         %CollectorInstance{} = instance,
         _package,
         component,
         signed,
         meta,
         write_opts
       ) do
    attrs = %{
      workload_name: meta.workload_name,
      namespace: meta.namespace,
      node_name: meta.node_name,
      pod_ip: meta.pod_ip,
      host_ip: meta.host_ip,
      image_digest: meta.image_digest,
      generation: component.generation,
      current_certificate_fingerprint: signed.fingerprint,
      certificate_expires_at: signed.not_after,
      last_enrolled_at: meta.now
    }

    instance
    |> Ash.Changeset.for_update(:record_enrollment, attrs, write_opts)
    |> Ash.update(write_opts)
  end

  defp load_renewal_context(fingerprint, now, write_opts) do
    with {:ok, %ComponentCertificate{} = cert} <- find_certificate(fingerprint, write_opts),
         :ok <- ensure_cert_unexpired(cert, now),
         {:ok, %ManagedComponent{} = component} <- find_component(cert.component_id, write_opts),
         :ok <- ensure_component_not_blocked(component),
         true <- cert.generation == component.generation || {:error, :stale_generation},
         :ok <- ensure_cert_not_revoked(component, fingerprint, write_opts),
         {:ok, %CollectorPackage{} = package} <- find_package_for_component(component, write_opts),
         :ok <- ensure_package_not_revoked(package),
         {:ok, %CollectorInstance{} = instance} <-
           find_instance_for_renewal(package.id, cert, write_opts),
         :ok <- ensure_instance_not_revoked(instance) do
      {:ok, %{certificate: cert, component: component, package: package, instance: instance}}
    end
  end

  defp maybe_reverify_token(params, %{component: component, package: package}, opts) do
    case optional_string(params["token"]) do
      nil ->
        :ok

      token when component.attestation_mode == :kubernetes_sa ->
        case KubernetesTokenReviewer.verify(token, package.collector_type, opts) do
          {:ok, %{workload_identity: identity}} when identity == package.workload_identity ->
            :ok

          {:ok, _} ->
            {:error, :unauthorized_service_account}

          error ->
            error
        end

      _ ->
        :ok
    end
  end

  defp persist_renewal(context, signed, meta, write_opts) do
    %{component: component, package: package, instance: instance, certificate: old_cert} = context

    transaction([ManagedComponent, ComponentCertificate, CollectorInstance], fn ->
      with {:ok, locked_component} <- lock_component(component.component_id, write_opts),
           :ok <- ensure_component_not_blocked(locked_component),
           true <-
             locked_component.generation == component.generation || {:error, :stale_generation},
           :ok <- ensure_cert_not_revoked(locked_component, old_cert.fingerprint, write_opts),
           {:ok, current_instance} <-
             find_instance(package.id, instance.instance_id, write_opts),
           :ok <- ensure_instance_not_revoked(current_instance),
           {:ok, _cert_record} <-
             record_certificate(locked_component, signed, instance.instance_id, write_opts),
           attrs =
             %{
               generation: locked_component.generation,
               current_certificate_fingerprint: signed.fingerprint,
               certificate_expires_at: signed.not_after,
               last_renewed_at: meta.now
             }
             |> maybe_put(:workload_name, meta.workload_name)
             |> maybe_put(:node_name, meta.node_name)
             |> maybe_put(:pod_ip, meta.pod_ip)
             |> maybe_put(:host_ip, meta.host_ip)
             |> maybe_put(:image_digest, meta.image_digest),
           {:ok, _updated_instance} <-
             current_instance
             |> Ash.Changeset.for_update(:record_renewal, attrs, write_opts)
             |> Ash.update(write_opts) do
        {:ok,
         %{
           certificate_pem: signed.certificate_pem,
           ca_chain_pem: signed.ca_chain_pem,
           expires_at: signed.not_after,
           generation: locked_component.generation
         }}
      end
    end)
  end

  defp record_certificate(component, signed, instance_id, write_opts) do
    metadata = %{
      fingerprint: signed.fingerprint,
      issuer_fingerprint: signed.issuer_fingerprint,
      serial_number: signed.serial_number,
      component_id: component.component_id,
      instance_id: instance_id,
      role: "client",
      not_before: signed.not_before,
      not_after: signed.not_after,
      subject: signed.subject,
      expected_generation: component.generation,
      host_agent_id: component.host_agent_id
    }

    ComponentCertificate
    |> Ash.Changeset.for_create(:record_issuance, metadata, write_opts)
    |> Ash.create(write_opts)
  end

  defp lock_component(component_id, opts) do
    case ManagedComponent
         |> Ash.Query.filter(component_id == ^component_id)
         |> Ash.Query.lock(:for_update)
         |> Ash.read_one(opts) do
      {:ok, %ManagedComponent{} = component} -> {:ok, component}
      {:ok, nil} -> {:error, :unknown_component}
      error -> error
    end
  end

  defp find_component(component_id, opts) do
    case ManagedComponent
         |> Ash.Query.filter(component_id == ^component_id)
         |> Ash.read_one(opts) do
      {:ok, %ManagedComponent{} = component} -> {:ok, component}
      {:ok, nil} -> {:error, :unknown_component}
      error -> error
    end
  end

  defp find_certificate(fingerprint, opts) do
    case ComponentCertificate
         |> Ash.Query.filter(fingerprint == ^fingerprint)
         |> Ash.read_one(opts) do
      {:ok, %ComponentCertificate{} = certificate} -> {:ok, certificate}
      {:ok, nil} -> {:error, :unknown_certificate}
      error -> error
    end
  end

  defp find_package_for_component(%ManagedComponent{collector_id: nil}, _opts),
    do: {:error, :collector_not_found}

  defp find_package_for_component(%ManagedComponent{collector_id: collector_id}, opts) do
    case CollectorPackage
         |> Ash.Query.filter(id == ^collector_id)
         |> Ash.read_one(opts) do
      {:ok, %CollectorPackage{} = package} -> {:ok, package}
      {:ok, nil} -> {:error, :collector_not_found}
      error -> error
    end
  end

  defp find_instance_for_renewal(package_id, %ComponentCertificate{instance_id: inst_id}, opts)
       when is_binary(inst_id) and inst_id != "" do
    case find_instance(package_id, inst_id, opts) do
      {:ok, %CollectorInstance{} = instance} -> {:ok, instance}
      {:ok, nil} -> {:error, :instance_not_found}
      error -> error
    end
  end

  defp find_instance_for_renewal(package_id, %ComponentCertificate{fingerprint: fp}, opts) do
    case CollectorInstance
         |> Ash.Query.filter(
           collector_package_id == ^package_id and current_certificate_fingerprint == ^fp
         )
         |> Ash.read_one(opts) do
      {:ok, %CollectorInstance{} = instance} -> {:ok, instance}
      {:ok, nil} -> {:error, :instance_not_found}
      error -> error
    end
  end

  defp ensure_cert_unexpired(%ComponentCertificate{not_after: not_after}, now) do
    if DateTime.before?(now, not_after), do: :ok, else: {:error, :certificate_expired}
  end

  defp ensure_cert_not_revoked(component, fingerprint, opts) do
    case RevokedComponentCertificate
         |> Ash.Query.filter(
           component_id == ^component.component_id and
             generation == ^component.generation and
             (is_nil(fingerprint) or fingerprint == ^fingerprint)
         )
         |> Ash.Query.limit(1)
         |> Ash.read_one(opts) do
      {:ok, nil} -> :ok
      {:ok, _} -> {:error, :certificate_revoked}
      error -> error
    end
  end

  # CSR verification and PKIX signing

  defp sign_verified_csr(csr_info, spec, opts) do
    case opts[:csr_signer] do
      signer when is_function(signer, 2) ->
        normalize_signer_result(signer.(csr_info, spec))

      nil ->
        with {:ok, ca_cert_pem, ca_key_pem} <- load_ca_files(opts) do
          sign_csr_with_ca(csr_info, spec, ca_cert_pem, ca_key_pem)
        end
    end
  end

  defp normalize_signer_result({:ok, signed}) when is_map(signed), do: {:ok, signed}
  defp normalize_signer_result({:error, _} = error), do: error
  defp normalize_signer_result(_), do: {:error, :signing_failed}

  defp load_ca_files(opts) do
    cert_dir = System.get_env("GATEWAY_CERT_DIR", "/etc/serviceradar/certs")

    ca_cert_path =
      opts[:ca_cert_file] ||
        Application.get_env(:serviceradar, :collector_ca_cert_file) ||
        System.get_env("COLLECTOR_CA_CERT_FILE") ||
        System.get_env("GATEWAY_CA_CERT_FILE") ||
        Path.join(cert_dir, "root.pem")

    ca_key_path =
      opts[:ca_key_file] ||
        Application.get_env(:serviceradar, :collector_ca_key_file) ||
        System.get_env("COLLECTOR_CA_KEY_FILE") ||
        System.get_env("GATEWAY_CA_KEY_FILE") ||
        Path.join(cert_dir, "root-key.pem")

    with {:ok, cert_pem} <- File.read(ca_cert_path),
         {:ok, key_pem} <- File.read(ca_key_path) do
      {:ok, cert_pem, key_pem}
    else
      _ -> {:error, :ca_not_available}
    end
  end

  defp verify_csr_der(csr_der) do
    with {:CertificationRequest, cert_req_info, sig_algo, signature} <-
           :public_key.der_decode(:CertificationRequest, csr_der),
         {:CertificationRequestInfo, _version, _subject, subject_pk_info, _attrs} <- cert_req_info,
         {:ok, key_type, pub_key} <- extract_csr_public_key(subject_pk_info),
         :ok <- verify_csr_signature(cert_req_info, sig_algo, signature, key_type, pub_key) do
      {:ok,
       %{
         csr_der: csr_der,
         key_type: key_type,
         public_key: pub_key,
         subject_pk_info: subject_pk_info
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_csr}
    end
  rescue
    _ -> {:error, :invalid_csr}
  end

  defp extract_csr_public_key(
         {:CertificationRequestInfo_subjectPKInfo,
          {:CertificationRequestInfo_subjectPKInfo_algorithm, @oid_rsa_encryption, _params},
          pk_der}
       )
       when is_binary(pk_der) do
    case :public_key.der_decode(:RSAPublicKey, pk_der) do
      {:RSAPublicKey, modulus, exp} = rsa_pub
      when is_integer(modulus) and is_integer(exp) and exp >= 3 and rem(exp, 2) == 1 ->
        if rsa_modulus_bits(modulus) >= @min_rsa_modulus_bits,
          do: {:ok, :rsa, rsa_pub},
          else: {:error, :weak_public_key}

      _ ->
        {:error, :invalid_csr}
    end
  end

  defp extract_csr_public_key(
         {:CertificationRequestInfo_subjectPKInfo,
          {:CertificationRequestInfo_subjectPKInfo_algorithm, @oid_ec_public_key,
           {:asn1_OPENTYPE, curve_der}}, pk_der}
       )
       when is_binary(curve_der) and is_binary(pk_der) do
    case :public_key.der_decode(:EcpkParameters, curve_der) do
      {:namedCurve, curve_oid} when curve_oid in @allowed_ec_curves and byte_size(pk_der) >= 33 ->
        {:ok, :ecdsa, {{:ECPoint, pk_der}, {:namedCurve, curve_oid}}}

      _ ->
        {:error, :weak_public_key}
    end
  end

  defp extract_csr_public_key(
         {:CertificationRequestInfo_subjectPKInfo,
          {:CertificationRequestInfo_subjectPKInfo_algorithm, @oid_ed25519, _params}, pk_der}
       )
       when is_binary(pk_der) do
    if byte_size(pk_der) == 32,
      do: {:ok, :eddsa, {:ed_pub, :ed25519, pk_der}},
      else: {:error, :weak_public_key}
  end

  defp extract_csr_public_key(_), do: {:error, :unsupported_public_key}

  defp rsa_modulus_bits(modulus) when is_integer(modulus) and modulus > 0 do
    <<first, rest::binary>> = :binary.encode_unsigned(modulus)
    leading_bits(first, 0) + bit_size(rest)
  end

  defp leading_bits(0, acc), do: acc
  defp leading_bits(byte, acc), do: leading_bits(Bitwise.bsr(byte, 1), acc + 1)

  defp verify_csr_signature(
         cert_req_info,
         {:CertificationRequest_signatureAlgorithm, sig_oid, _params},
         signature,
         key_type,
         pub_key
       ) do
    with {:ok, sig_bytes} <- normalize_sig(signature),
         {:ok, digest} <- csr_digest(sig_oid, key_type) do
      info_der = :public_key.der_encode(:CertificationRequestInfo, cert_req_info)

      if :public_key.verify(info_der, digest, sig_bytes, pub_key),
        do: :ok,
        else: {:error, :invalid_csr_signature}
    end
  end

  defp verify_csr_signature(_, _, _, _, _), do: {:error, :invalid_csr_signature}

  defp normalize_sig(sig) when is_binary(sig) and byte_size(sig) > 0, do: {:ok, sig}
  defp normalize_sig({0, sig}) when is_binary(sig) and byte_size(sig) > 0, do: {:ok, sig}
  defp normalize_sig(_), do: {:error, :invalid_csr_signature}

  defp csr_digest(@oid_ed25519, :eddsa), do: {:ok, :none}

  defp csr_digest(sig_oid, key_type) do
    case :public_key.pkix_sign_types(sig_oid) do
      {digest, ^key_type} when digest in [:sha256, :sha384, :sha512] -> {:ok, digest}
      _ -> {:error, :invalid_csr_signature}
    end
  end

  defp sign_csr_der_with_ca(csr_info, spec, ca_cert_der, ca_cert_pem, ca_private_key) do
    {:OTPCertificate, ca_tbs, _, _} = :public_key.pkix_decode_cert(ca_cert_der, :otp)
    issuer = elem(ca_tbs, 6)

    short_id =
      :sha256
      |> :crypto.hash(spec.instance_id)
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    cn = "collector.#{spec.collector_type}.#{short_id}"
    ou = if spec.deployment_mode == :docker_compose, do: "DockerCompose", else: "Kubernetes"
    subject_str = "CN=#{cn},OU=#{ou},O=ServiceRadar"

    subject =
      {:rdnSequence,
       [
         [{:AttributeTypeAndValue, @oid_common_name, {:utf8String, cn}}],
         [{:AttributeTypeAndValue, @oid_org_unit, {:utf8String, ou}}],
         [{:AttributeTypeAndValue, @oid_organization, {:utf8String, "ServiceRadar"}}]
       ]}

    not_before = DateTime.truncate(spec.now, :second)
    not_after = DateTime.shift(not_before, hour: spec.ttl_hours)

    serial = random_serial()
    sig_alg = signing_algorithm(ca_private_key)
    leaf_spki = convert_csr_spki_to_otp(csr_info.subject_pk_info)
    ski = :crypto.hash(:sha, spki_key_bytes(leaf_spki))
    aki = :crypto.hash(:sha, spki_key_bytes(elem(ca_tbs, 7)))

    extensions =
      [
        {:Extension, @oid_basic_constraints, true, {:BasicConstraints, false, :asn1_NOVALUE}},
        {:Extension, @oid_key_usage, true, [:digitalSignature, :keyEncipherment]}
      ] ++
        usage_and_san_extensions(spec) ++
        [
          {:Extension, @oid_subject_key_id, false, ski},
          {:Extension, @oid_authority_key_id, false,
           {:AuthorityKeyIdentifier, aki, :asn1_NOVALUE, :asn1_NOVALUE}}
        ]

    tbs =
      {:OTPTBSCertificate, :v3, serial, sig_alg, issuer,
       {:Validity, format_asn1_time(not_before), format_asn1_time(not_after)}, subject, leaf_spki,
       :asn1_NOVALUE, :asn1_NOVALUE, extensions}

    leaf_der = :public_key.pkix_sign(tbs, ca_private_key)
    leaf_pem = :public_key.pem_encode([{:Certificate, leaf_der, :not_encrypted}])

    {:ok,
     %{
       certificate_pem: leaf_pem,
       ca_chain_pem: ca_cert_pem,
       fingerprint: sha256_hex(leaf_der),
       issuer_fingerprint: sha256_hex(ca_cert_der),
       serial_number: serial |> Integer.to_string(16) |> String.downcase(),
       not_before: not_before,
       not_after: not_after,
       subject: subject_str
     }}
  rescue
    _ -> {:error, :signing_failed}
  end

  defp spki_key_bytes({:OTPSubjectPublicKeyInfo, _alg, key}) when is_binary(key), do: key

  defp spki_key_bytes({:OTPSubjectPublicKeyInfo, _alg, {:ECPoint, bytes}}) when is_binary(bytes),
    do: bytes

  defp spki_key_bytes({:OTPSubjectPublicKeyInfo, _alg, {:RSAPublicKey, _, _} = key}),
    do: :public_key.der_encode(:RSAPublicKey, key)

  defp spki_key_bytes({:OTPSubjectPublicKeyInfo, _alg, key}), do: :erlang.term_to_binary(key)

  defp convert_csr_spki_to_otp(
         {:CertificationRequestInfo_subjectPKInfo,
          {:CertificationRequestInfo_subjectPKInfo_algorithm, oid, params}, pk_bytes}
       ) do
    normalized_params =
      case params do
        {:asn1_OPENTYPE, der} when is_binary(der) ->
          :public_key.der_decode(:EcpkParameters, der)

        other ->
          other
      end

    public_key =
      case oid do
        @oid_rsa_encryption -> :public_key.der_decode(:RSAPublicKey, pk_bytes)
        @oid_ec_public_key -> {:ECPoint, pk_bytes}
        @oid_ed25519 -> {:ECPoint, pk_bytes}
      end

    {:OTPSubjectPublicKeyInfo, {:PublicKeyAlgorithm, oid, normalized_params}, public_key}
  end

  defp signing_algorithm({:RSAPrivateKey, _, _, _, _, _, _, _, _, _, _}),
    do: {:SignatureAlgorithm, @oid_sha256_with_rsa, {:asn1_OPENTYPE, <<5, 0>>}}

  defp signing_algorithm({:ECPrivateKey, _, _, _, _, _}),
    do: {:SignatureAlgorithm, @oid_ecdsa_with_sha256, :asn1_NOVALUE}

  defp signing_algorithm({:ed_pri, :ed25519, _, _}),
    do: {:SignatureAlgorithm, @oid_ed25519, :asn1_NOVALUE}

  defp usage_and_san_extensions(%{
         collector_type: :log_collector,
         deployment_mode: :kubernetes,
         namespace: namespace
       })
       when is_binary(namespace) do
    ns = String.trim(namespace)

    if Regex.match?(~r/\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/, ns) do
      dns_names = [
        "serviceradar-log-collector",
        "log-collector",
        "log-collector.serviceradar",
        "serviceradar-log-collector.#{ns}.svc.cluster.local",
        "serviceradar-log-collector-tcp.#{ns}.svc.cluster.local",
        "serviceradar-otlp.#{ns}.svc.cluster.local",
        "localhost"
      ]

      sans =
        Enum.map(dns_names, &{:dNSName, String.to_charlist(&1)}) ++
          [{:iPAddress, <<127, 0, 0, 1>>}]

      [
        {:Extension, @oid_ext_key_usage, false, [@oid_client_auth, @oid_server_auth]},
        {:Extension, @oid_subject_alt_name, false, sans}
      ]
    else
      [{:Extension, @oid_ext_key_usage, false, [@oid_client_auth]}]
    end
  end

  defp usage_and_san_extensions(_spec),
    do: [{:Extension, @oid_ext_key_usage, false, [@oid_client_auth]}]

  defp random_serial do
    <<_top::2, rest::126>> = :crypto.strong_rand_bytes(16)
    Bitwise.bor(Bitwise.bsl(1, 126), rest)
  end

  defp format_asn1_time(%DateTime{} = dt) do
    year = dt.year
    pad = fn n -> n |> Integer.to_string() |> String.pad_leading(2, "0") end

    stamp =
      "#{pad.(dt.month)}#{pad.(dt.day)}#{pad.(dt.hour)}#{pad.(dt.minute)}#{pad.(dt.second)}Z"

    if year >= 1950 and year < 2050 do
      {:utcTime, String.to_charlist(pad.(rem(year, 100)) <> stamp)}
    else
      {:generalTime, String.to_charlist(Integer.to_string(year) <> stamp)}
    end
  end

  defp decode_single_cert_pem(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [{:Certificate, der, :not_encrypted} | _] -> {:ok, der}
      _ -> {:error, :ca_not_available}
    end
  end

  defp decode_single_key_pem(pem) when is_binary(pem) do
    case :public_key.pem_decode(pem) do
      [entry | _] -> {:ok, :public_key.pem_entry_decode(entry)}
      _ -> {:error, :ca_not_available}
    end
  end

  # Helpers

  defp require_param(params, key, error) do
    case optional_string(params[key]) do
      nil -> {:error, error}
      value -> {:ok, value}
    end
  end

  defp optional_string(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp optional_string(_), do: nil

  defp optional_ip(value) when is_binary(value) do
    trimmed = String.trim(value)

    case :inet.parse_strict_address(String.to_charlist(trimmed)) do
      {:ok, addr} -> addr |> :inet.ntoa() |> to_string()
      {:error, _} -> nil
    end
  end

  defp optional_ip(_), do: nil

  defp validate_fingerprint(fp) do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, fp), do: :ok, else: {:error, :invalid_fingerprint}
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp sha256_hex(data), do: :sha256 |> :crypto.hash(data) |> Base.encode16(case: :lower)

  defp notify_policy_changed do
    case Process.whereis(ServiceRadar.PubSub) do
      nil ->
        :ok

      _pid ->
        Phoenix.PubSub.broadcast(
          ServiceRadar.PubSub,
          Authority.topic(),
          :certificate_policy_changed
        )
    end
  end

  defp transaction(resources, fun) do
    resources
    |> Ash.transact(fn ->
      case fun.() do
        {:error, reason} when is_atom(reason) ->
          {:error,
           InvalidArgument.exception(
             field: :collector_attestation,
             value: reason,
             message: "collector attestation refused"
           )}

        result ->
          result
      end
    end)
    |> case do
      {:ok, result} ->
        result

      {:error, %InvalidArgument{field: :collector_attestation, value: reason}} ->
        {:error, reason}

      {:error,
       %Ash.Error.Invalid{
         errors: [%InvalidArgument{field: :collector_attestation, value: reason}]
       }} ->
        {:error, reason}

      error ->
        error
    end
  end
end
