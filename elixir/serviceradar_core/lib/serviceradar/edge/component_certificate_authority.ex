defmodule ServiceRadar.Edge.ComponentCertificateAuthority do
  @moduledoc """
  Durable authority for managed component certificates.

  Issuance and revocation serialize on the component row. A replay can fill
  a missing subject before taking that lock. Re-enrollment advances the component
  generation, so old certificates cannot regain access. Recording a successor
  does not retire its predecessor.

  Snapshot expiry is a receiver authorization lease, not certificate expiry or
  spool retention. Receivers must refresh before `valid_until` and close affected
  sessions when policy changes or that lease expires. PubSub is only a wake-up
  hint: the database snapshot remains authoritative after restarts and missed
  notifications. These APIs record desired policy, not enforcement completion.
  """
  alias Ash.Error.Query.InvalidArgument
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Edge.ComponentCertificate
  alias ServiceRadar.Edge.InfrastructureCertificateAdoption
  alias ServiceRadar.Edge.ManagedCertificatePolicyKey
  alias ServiceRadar.Edge.ManagedComponent
  alias ServiceRadar.Edge.OutputGrants
  alias ServiceRadar.Edge.RevokedComponentCertificate

  require Ash.Query

  @topic "serviceradar:cert_revocations"
  @snapshot_seconds 30
  @component_fields [
    :component_id,
    :component_type,
    :partition_id,
    :host_agent_id,
    :server_hosts,
    :generation,
    :blocked
  ]
  @certificate_fields [
    :fingerprint,
    :issuer_fingerprint,
    :serial_number,
    :component_id,
    :generation,
    :role,
    :not_before,
    :not_after
  ]
  @revocation_fields [:component_id, :generation, :fingerprint, :revoked_at, :reason]

  @subject_lock_prefix "serviceradar:component-certificate-subject:"

  def topic, do: @topic

  def enroll_component(attrs, opts \\ []) do
    ManagedComponent
    |> Ash.Changeset.for_create(:enroll, attrs, opts)
    |> Ash.create(opts)
    |> notify()
  end

  @doc "Adopts infrastructure with explicit effective NATS permissions supplied by an authorized operator."
  def adopt_infrastructure_component(attrs, opts \\ []) do
    ManagedComponent
    |> Ash.Changeset.for_create(:adopt_infrastructure, attrs, opts)
    |> Ash.create(opts)
    |> notify()
  end

  @doc """
  Adopts one existing public infrastructure certificate.

  The caller must be allowed to adopt infrastructure. First adoption creates
  the component with its projected static NATS grant and records the
  certificate in one transaction.
  """
  def adopt_existing_certificate(attrs, opts \\ []) do
    with {:ok, component, presented} <- InfrastructureCertificateAdoption.read_adoption(attrs),
         :ok <- fill_missing_subject(component.component_id, presented.fields, opts),
         {:ok, prepared} <-
           InfrastructureCertificateAdoption.verify_adoption(component, presented) do
      adopt_prepared_certificate(prepared, opts, false)
    end
  end

  @doc """
  Adopts a certificate only while no recorded certificate carries its subject.

  Returns `{:error, :subject_held}` without creating a component or certificate
  if the subject is held when checked under its transaction lock. A revoked
  certificate still holds its subject.
  """
  def adopt_unheld_certificate(attrs, opts) do
    with {:ok, component, presented} <- InfrastructureCertificateAdoption.read_adoption(attrs),
         {:ok, prepared} <-
           InfrastructureCertificateAdoption.verify_adoption(component, presented) do
      adopt_prepared_certificate(prepared, opts, true)
    end
  end

  defp adopt_prepared_certificate(prepared, opts, unheld_only?) do
    write_opts = issuance_opts()

    changeset =
      Ash.Changeset.for_create(
        ComponentCertificate,
        :record_issuance,
        Map.put(prepared.issuance, :component_id, prepared.component.component_id),
        write_opts
      )

    if changeset.valid? do
      fn ->
        with :ok <- subject_guard(prepared.issuance.subject, unheld_only?, write_opts),
             {:ok, component} <- adoption_component(prepared, opts),
             {:ok, certificate} <- bound_issuance(component.component_id, changeset, write_opts) do
          {:ok, %{component: component, certificate: certificate}}
        end
      end
      |> transaction()
      |> notify()
    else
      Ash.create(changeset, write_opts)
    end
  end

  @doc """
  Records a successor public certificate on an adopted infrastructure component.

  Generation and the stored NATS grant stay unchanged. The predecessor stays
  authorized until that fingerprint is revoked. The PEM may contain only
  certificates. A private key is refused before any record is written.
  """
  def record_infrastructure_successor(component_id, attrs, opts \\ []) do
    with {:ok, component_id} <- InfrastructureCertificateAdoption.cast_component_id(component_id),
         {:ok, presented} <- InfrastructureCertificateAdoption.read_certificate(attrs),
         :ok <- fill_missing_subject(component_id, presented.fields, opts),
         {:ok, issuance} <- InfrastructureCertificateAdoption.verify_certificate(presented) do
      write_opts = issuance_opts()

      fn ->
        with {:ok, component} <- lock_component(component_id, opts),
             :ok <- infrastructure_successor(component),
             :ok <- adopted_certificate(component, write_opts),
             changeset = successor_changeset(component, issuance, write_opts),
             {:ok, certificate} <-
               bound_issuance(component.component_id, changeset, write_opts) do
          {:ok, %{component: component, certificate: certificate}}
        end
      end
      |> transaction()
      |> notify()
    end
  end

  @doc """
  Records the certificate that replaced a recorded infrastructure certificate.

  The chart's runtime certificate generator reissues every chart certificate
  from the same CA when the certificate layout changes, and names each replaced
  fingerprint with its replacement (`ServiceRadar.Edge.RuntimeCertificateRotation`).
  The replacement is recorded on the component that holds the replaced
  fingerprint, exactly as `record_infrastructure_successor/3` records it:
  generation and stored grant stay unchanged, and the predecessor stays
  authorized until it is revoked.

  The replaced certificate must belong to the component's current generation and
  must not be revoked, and the replacement must name the same issuer. A revoked
  or superseded certificate therefore cannot name a successor, and a certificate
  from another issuer is refused.
  """
  def record_rotated_infrastructure_successor(previous_fingerprint, attrs, opts \\ []) do
    with {:ok, fingerprint} <-
           InfrastructureCertificateAdoption.cast_fingerprint(previous_fingerprint),
         {:ok, presented} <- InfrastructureCertificateAdoption.read_certificate(attrs),
         {:ok, predecessor} <- find_certificate(fingerprint, opts),
         :ok <- fill_missing_subject(predecessor.component_id, presented.fields, opts),
         {:ok, issuance} <- InfrastructureCertificateAdoption.verify_certificate(presented) do
      fn ->
        with {:ok, component} <- lock_component(predecessor.component_id, opts),
             :ok <- infrastructure_successor(component),
             {:ok, certificate} <-
               rotated_successor(component, predecessor, issuance, opts, issuance_opts()) do
          {:ok, %{component: component, certificate: certificate}}
        end
      end
      |> transaction()
      |> notify()
    end
  end

  def set_infrastructure_permissions(component_id, expected_generation, permissions, opts \\ []) do
    fn ->
      with {:ok, component} <- lock_component(component_id, opts) do
        component
        |> Ash.Changeset.for_update(
          :set_infrastructure_permissions,
          %{expected_generation: expected_generation, permissions: permissions},
          opts
        )
        |> Ash.update(opts)
      end
    end
    |> transaction()
    |> notify()
  end

  @doc "Records an issued certificate, with mandatory expected_generation and host_agent_id binding."
  def record_issuance(component_id, metadata, opts \\ []) do
    attrs = Map.put(metadata, :component_id, component_id)

    changeset =
      Ash.Changeset.for_create(ComponentCertificate, :record_managed_issuance, attrs, opts)

    if changeset.valid? do
      fn -> bound_issuance(component_id, changeset, opts) end
      |> transaction()
      |> notify()
    else
      Ash.create(changeset, opts)
    end
  end

  def revoke_component(component_id, reason, opts \\ []) do
    fn ->
      with {:ok, component} <- lock_component(component_id, opts),
           {:ok, _decision} <- record_revocation(component, nil, reason, opts),
           :ok <- revoke_agent_grants(component) do
        component |> Ash.Changeset.for_update(:block, %{}, opts) |> Ash.update(opts)
      end
    end
    |> transaction()
    |> notify()
  end

  def revoke_certificate(fingerprint, reason, opts \\ []) do
    fn ->
      with {:ok, certificate} <- find_certificate(fingerprint, opts),
           {:ok, component} <- lock_component(certificate.component_id, opts) do
        record_revocation(
          %{component | generation: certificate.generation},
          fingerprint,
          reason,
          opts
        )
      end
    end
    |> transaction()
    |> notify()
  end

  @doc """
  Revokes one recorded fingerprint on a component.

  The component stays unblocked. Generation and the stored NATS grant stay
  unchanged. A fingerprint recorded for another component is refused.
  """
  def revoke_component_certificate(component_id, fingerprint, reason, opts \\ [])
      when is_binary(component_id) and is_binary(fingerprint) and is_binary(reason) do
    fn ->
      with {:ok, component} <- lock_component(component_id, opts),
           {:ok, certificate} <- find_certificate(fingerprint, opts),
           :ok <- certificate_owner(certificate, component.component_id),
           {:ok, decision} <-
             record_revocation(
               %{component | generation: certificate.generation},
               fingerprint,
               reason,
               opts
             ),
           :ok <- revoke_agent_grants(component) do
        {:ok, decision}
      end
    end
    |> transaction()
    |> notify()
  end

  def reenroll_component(component_id, opts \\ []) do
    fn ->
      with {:ok, component} <- lock_component(component_id, opts),
           {:ok, _decision} <-
             record_revocation(component, nil, "superseded_by_reenrollment", opts) do
        component |> Ash.Changeset.for_update(:reenroll, %{}, opts) |> Ash.update(opts)
      end
    end
    |> transaction()
    |> notify()
  end

  @doc "Returns current, bounded-lived authorization state for trusted enforcement replicas."
  def snapshot do
    opts = [actor: SystemActor.system(:component_certificate_authority)]
    now = DateTime.utc_now()

    transaction(fn ->
      with {:ok, components} <- read_snapshot_components(ManagedComponent, opts),
           {:ok, components} <- Ash.load(components, :collector, opts),
           {:ok, certificates} <-
             ComponentCertificate
             |> Ash.Query.filter(not_after > ^now and generation == component.generation)
             |> Ash.Query.sort(:fingerprint)
             |> Ash.read(opts),
           fingerprints = Enum.map(certificates, & &1.fingerprint),
           {:ok, revocations} <-
             read_snapshot_revocations(RevokedComponentCertificate, fingerprints, opts) do
        payload = authorization_payload(components, certificates, revocations, now)
        allowed = allowed_fingerprints(payload)

        payload =
          payload
          |> Map.put(:allowed_fingerprints, allowed)
          |> Map.put(
            :nats_permissions,
            ServiceRadar.Edge.ManagedComponentNatsPermissions.snapshot(
              components,
              certificates,
              allowed
            )
          )

        digest =
          :sha256
          |> :crypto.hash(:erlang.term_to_binary(payload, [:deterministic]))
          |> Base.encode16(case: :lower)

        {:ok, Map.put(payload, :digest, digest)}
      end
    end)
  end

  def authorized_fingerprints([]), do: {:ok, MapSet.new()}

  def authorized_fingerprints(fingerprints) when is_list(fingerprints) do
    opts = [actor: SystemActor.system(:component_certificate_authority)]

    transaction(fn ->
      with {:ok, certificates} <-
             ComponentCertificate
             |> Ash.Query.filter(fingerprint in ^fingerprints)
             |> Ash.read(opts),
           ids = Enum.map(certificates, & &1.component_id),
           {:ok, components} <-
             ManagedComponent
             |> Ash.Query.filter(component_id in ^ids)
             |> read_snapshot_components(opts),
           {:ok, revocations} <-
             RevokedComponentCertificate
             |> Ash.Query.filter(component_id in ^ids)
             |> read_snapshot_revocations(fingerprints, opts) do
        payload = authorization_payload(components, certificates, revocations, DateTime.utc_now())
        {:ok, MapSet.new(allowed_fingerprints(payload))}
      end
    end)
  end

  defp read_snapshot_components(query, opts) do
    query
    |> Ash.Query.sort(:component_id)
    |> Ash.Query.lock("FOR SHARE")
    |> Ash.read(opts)
  end

  defp read_snapshot_revocations(query, fingerprints, opts) do
    query
    |> Ash.Query.filter(
      generation == component.generation and (is_nil(fingerprint) or fingerprint in ^fingerprints)
    )
    |> Ash.Query.sort([:component_id, :fingerprint])
    |> Ash.read(opts)
  end

  defp authorization_payload(components, certificates, revocations, now) do
    %{
      version: 1,
      generated_at: now,
      valid_until: DateTime.shift(now, second: @snapshot_seconds),
      components: Enum.map(components, &Map.take(&1, @component_fields)),
      certificates: Enum.map(certificates, &Map.take(&1, @certificate_fields)),
      revocations: Enum.map(revocations, &Map.take(&1, @revocation_fields))
    }
  end

  defp allowed_fingerprints(%{generated_at: now} = payload) do
    for certificate <- payload.certificates,
        authorize(payload, certificate.component_id, certificate.fingerprint, now) == :ok do
      certificate.fingerprint
    end
  end

  @doc "Public deployment key to pin during an authorized component enrollment."
  def policy_public_key do
    with {:ok, key} <- ensure_policy_key(), do: {:ok, key.public_key}
  end

  @doc "Signs authenticated receiver policy, including service-specific NATS permissions."
  def sign_snapshot, do: sign_policy(true)

  @doc "Signs public transport policy without deployment-specific NATS subjects."
  def sign_public_snapshot, do: sign_policy(false)

  defp sign_policy(include_permissions?) do
    opts = [actor: SystemActor.system(:component_certificate_authority)]

    with {:ok, snapshot} <- snapshot(),
         {:ok, key} <- ensure_policy_key(),
         {:ok, key} <- Ash.load(key, :seed, opts),
         {:ok, <<_::256>> = seed} <- Base.decode64(key.seed),
         {:ok, <<_::256>> = public_key} <- Base.decode64(key.public_key),
         {^public_key, _private} <- :crypto.generate_key(:eddsa, :ed25519, seed),
         {:ok, payload} <-
           snapshot
           |> Map.take(
             [:version, :generated_at, :valid_until, :allowed_fingerprints] ++
               if(include_permissions?, do: [:nats_permissions], else: [])
           )
           |> Jason.encode() do
      signature =
        :crypto.sign(:eddsa, :none, ["serviceradar.certificate-policy.v1", <<0>>, payload], [
          seed,
          :ed25519
        ])

      {:ok, %{payload: Base.encode64(payload), signature: Base.encode64(signature)}}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_policy_signing_key}
    end
  end

  defp ensure_policy_key do
    opts = [actor: SystemActor.system(:component_certificate_authority)]

    case Ash.read_one(ManagedCertificatePolicyKey, opts) do
      {:ok, nil} ->
        seed = :crypto.strong_rand_bytes(32)
        {public_key, _private} = :crypto.generate_key(:eddsa, :ed25519, seed)
        attrs = %{public_key: Base.encode64(public_key), seed: Base.encode64(seed)}

        with {:ok, _} <-
               ManagedCertificatePolicyKey
               |> Ash.Changeset.for_create(:configure, attrs, opts)
               |> Ash.create(opts) do
          # Re-read the persisted winner after an insert-only concurrent bootstrap.
          Ash.read_one(ManagedCertificatePolicyKey, opts)
        end

      result ->
        result
    end
  end

  @doc "Evaluates a managed peer against a fresh authority snapshot after normal TLS verification."
  def authorize(snapshot, component_id, fingerprint, now \\ DateTime.utc_now())

  def authorize(
        %{
          version: 1,
          generated_at: %DateTime{} = generated,
          valid_until: %DateTime{} = until,
          components: components,
          certificates: certificates,
          revocations: revocations
        },
        component_id,
        fingerprint,
        %DateTime{} = now
      )
      when is_list(components) and is_list(certificates) and is_list(revocations) do
    with :ok <- fresh(generated, until, now),
         %{} = component <-
           Enum.find(components, &(&1.component_id == component_id)) ||
             {:error, :unknown_component},
         true <- not component.blocked || {:error, :component_revoked},
         %{} = certificate <-
           Enum.find(
             certificates,
             &(&1.fingerprint == fingerprint and &1.component_id == component_id)
           ) ||
             {:error, :unknown_certificate},
         true <- certificate.generation == component.generation || {:error, :stale_generation},
         :ok <- certificate_validity(certificate, now),
         true <-
           not Enum.any?(revocations, &revoked?(&1, component, fingerprint)) ||
             {:error, :certificate_revoked} do
      :ok
    else
      {:error, _} = error -> error
    end
  end

  def authorize(_snapshot, _component_id, _fingerprint, _now), do: {:error, :invalid_snapshot}

  defp fresh(generated, until, now) do
    if DateTime.compare(now, generated) != :lt and DateTime.before?(now, until) and
         DateTime.diff(until, generated, :microsecond) in 1..(@snapshot_seconds * 1_000_000) do
      :ok
    else
      {:error, :stale_snapshot}
    end
  end

  defp certificate_validity(certificate, now) do
    if DateTime.compare(now, certificate.not_before) != :lt and
         DateTime.before?(now, certificate.not_after),
       do: :ok,
       else: {:error, :certificate_not_valid}
  end

  defp revoked?(entry, component, fingerprint) do
    entry.component_id == component.component_id and entry.generation == component.generation and
      (is_nil(entry.fingerprint) or entry.fingerprint == fingerprint)
  end

  # Every write that records a certificate with a subject takes that subject's
  # lock for the rest of its transaction, so `adopt_unheld_certificate/2` can
  # decide "no recorded certificate carries this subject" and write without
  # another writer recording one in between. The lock is transaction-scoped:
  # the repository is reached through a transaction pooler, where a session
  # lock would outlive the caller.
  defp lock_subject(nil), do: :ok

  defp lock_subject(subject) when is_binary(subject) do
    case ServiceRadar.Repo.query(
           "SELECT pg_advisory_xact_lock(hashtextextended($1, 0))",
           [@subject_lock_prefix <> subject]
         ) do
      {:ok, _result} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp subject_guard(_subject, false, _opts), do: :ok

  defp subject_guard(subject, true, opts) do
    with :ok <- lock_subject(subject), do: unheld(subject, opts)
  end

  defp unheld(subject, opts) do
    case ComponentCertificate
         |> Ash.Query.filter(subject == ^subject)
         |> Ash.exists(opts) do
      {:ok, false} -> :ok
      {:ok, true} -> {:error, :subject_held}
      error -> error
    end
  end

  defp create_or_reuse_certificate(changeset, opts) do
    with :ok <- lock_subject(Ash.Changeset.get_attribute(changeset, :subject)) do
      create_or_reuse_locked(changeset, opts)
    end
  end

  defp create_or_reuse_locked(changeset, opts) do
    case find_certificate(Ash.Changeset.get_attribute(changeset, :fingerprint), opts) do
      {:error, :unknown_certificate} ->
        Ash.create(changeset, opts)

      {:ok, certificate} ->
        if same_certificate?(certificate, changeset) do
          reuse_certificate(certificate, opts)
        else
          {:error, :certificate_metadata_conflict}
        end

      error ->
        error
    end
  end

  defp same_certificate?(certificate, changeset) do
    Enum.all?(@certificate_fields, fn field ->
      expected = Ash.Changeset.get_attribute(changeset, field)
      stored = Map.fetch!(certificate, field)

      if field in [:not_before, :not_after],
        do: DateTime.compare(stored, expected) == :eq,
        else: stored == expected
    end)
  end

  defp reuse_certificate(certificate, opts) do
    with :ok <- unrevoked(certificate, opts), do: {:ok, certificate}
  end

  defp fill_missing_subject(component_id, fields, opts) do
    actor = Ash.Actions.Helpers.apply_scope_to_opts(opts)[:actor]

    # A denied certificate read can succeed with an empty result.
    if Ash.can?({ManagedComponent, :adopt_infrastructure}, actor, maybe_is: false) do
      types = ManagedComponent.infrastructure_types()

      query =
        Ash.Query.filter(
          ComponentCertificate,
          fingerprint == ^fields.fingerprint and component_id == ^component_id and
            is_nil(subject) and is_nil(component.host_agent_id) and
            component.component_type in ^types
        )

      case Ash.bulk_update(query, :fill_subject, %{subject: fields.subject},
             actor: issuance_opts()[:actor],
             strategy: [:atomic],
             return_errors?: true
           ) do
        %Ash.BulkResult{status: :success} -> :ok
        %Ash.BulkResult{errors: errors} -> {:error, Ash.Error.to_error_class(errors)}
      end
    else
      {:error, :forbidden}
    end
  end

  defp issuance_opts, do: [actor: SystemActor.system(:infrastructure_certificate_adoption)]

  defp adoption_component(%{component: attrs, issuance: issuance}, opts) do
    component_id = attrs.component_id

    case find_certificate(issuance.fingerprint, opts) do
      {:error, :unknown_certificate} ->
        ManagedComponent
        |> Ash.Changeset.for_create(:adopt_infrastructure, attrs, opts)
        |> Ash.create(opts)

      {:ok, %{component_id: ^component_id}} ->
        lock_component(component_id, opts)

      {:ok, _} ->
        {:error, :certificate_metadata_conflict}

      error ->
        error
    end
  end

  defp infrastructure_successor(%{blocked: true}), do: {:error, :issuance_binding_unavailable}

  defp infrastructure_successor(%{component_type: type} = component) do
    cond do
      not ManagedComponent.infrastructure_type?(type) ->
        {:error, :not_infrastructure}

      is_binary(component.host_agent_id) ->
        {:error, :issuance_binding_unavailable}

      true ->
        :ok
    end
  end

  defp adopted_certificate(component, opts) do
    query =
      ComponentCertificate
      |> Ash.Query.filter(component_id == ^component.component_id)
      |> Ash.Query.limit(1)

    case Ash.read_one(query, opts) do
      {:ok, %ComponentCertificate{}} -> :ok
      {:ok, nil} -> {:error, :unknown_certificate}
      error -> error
    end
  end

  # A replacement already recorded on this component at its current generation
  # stays recorded after its predecessor is revoked, so repeating the rotation
  # returns it.
  defp rotated_successor(component, predecessor, issuance, opts, issuance_opts) do
    case find_certificate(issuance.fingerprint, issuance_opts) do
      {:ok, %{component_id: component_id} = certificate}
      when component_id == component.component_id ->
        if certificate.generation == component.generation,
          do: reuse_certificate(certificate, issuance_opts),
          else: {:error, :stale_generation}

      {:ok, _other_component} ->
        {:error, :certificate_metadata_conflict}

      {:error, :unknown_certificate} ->
        with :ok <- current_predecessor(component, predecessor, issuance, opts) do
          changeset = successor_changeset(component, issuance, issuance_opts)
          bound_issuance(component.component_id, changeset, issuance_opts)
        end

      error ->
        error
    end
  end

  defp current_predecessor(component, predecessor, issuance, opts) do
    cond do
      predecessor.generation != component.generation ->
        {:error, :stale_generation}

      predecessor.issuer_fingerprint != issuance.issuer_fingerprint ->
        {:error, :untrusted_issuer}

      true ->
        unrevoked(predecessor, opts)
    end
  end

  defp unrevoked(certificate, opts) do
    query =
      RevokedComponentCertificate
      |> Ash.Query.filter(
        component_id == ^certificate.component_id and generation == ^certificate.generation and
          (is_nil(fingerprint) or fingerprint == ^certificate.fingerprint)
      )
      |> Ash.Query.limit(1)

    case Ash.read_one(query, opts) do
      {:ok, nil} -> :ok
      {:ok, _} -> {:error, :certificate_revoked}
      error -> error
    end
  end

  defp successor_changeset(component, issuance, opts) do
    metadata =
      issuance
      |> Map.put(:component_id, component.component_id)
      |> Map.put(:expected_generation, component.generation)
      |> Map.put(:host_agent_id, nil)

    Ash.Changeset.for_create(ComponentCertificate, :record_issuance, metadata, opts)
  end

  defp bound_issuance(component_id, changeset, opts) do
    with {:ok, component} <- lock_component(component_id, opts),
         false <- component.blocked,
         true <-
           component.generation == Ash.Changeset.get_argument(changeset, :expected_generation),
         true <- component.host_agent_id == Ash.Changeset.get_argument(changeset, :host_agent_id) do
      create_or_reuse_certificate(changeset, opts)
    else
      result when is_boolean(result) -> {:error, :issuance_binding_unavailable}
      error -> error
    end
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

  # An agent's standing edge output grants end with its certificate: revoking them moves their
  # epochs, so the gateway fences the records signed before. A certificate retired because its
  # successor was observed (`revoke_certificate/3` from the renewal lifecycle) is a renewal,
  # not a revocation of the agent, and keeps them.
  defp revoke_agent_grants(%ManagedComponent{component_type: "agent", component_id: agent_id}) do
    with {:ok, _revoked} <- OutputGrants.revoke_agent(agent_id, :certificate_revoked), do: :ok
  end

  defp revoke_agent_grants(_component), do: :ok

  defp certificate_owner(%{component_id: component_id}, component_id), do: :ok
  defp certificate_owner(_certificate, _component_id), do: {:error, :unknown_certificate}

  defp find_certificate(fingerprint, opts) do
    case ComponentCertificate
         |> Ash.Query.filter(fingerprint == ^fingerprint)
         |> Ash.read_one(opts) do
      {:ok, %ComponentCertificate{} = certificate} -> {:ok, certificate}
      {:ok, nil} -> {:error, :unknown_certificate}
      error -> error
    end
  end

  defp record_revocation(component, fingerprint, reason, opts) do
    query =
      Ash.Query.filter(
        RevokedComponentCertificate,
        component_id == ^component.component_id and generation == ^component.generation
      )

    query =
      if is_nil(fingerprint),
        do: Ash.Query.filter(query, is_nil(fingerprint)),
        else: Ash.Query.filter(query, fingerprint == ^fingerprint)

    case Ash.read_one(query, opts) do
      {:ok, nil} ->
        RevokedComponentCertificate
        |> Ash.Changeset.for_create(
          :revoke,
          %{
            component_id: component.component_id,
            generation: component.generation,
            fingerprint: fingerprint,
            reason: reason
          },
          opts
        )
        |> Ash.create(opts)

      result ->
        result
    end
  end

  defp notify({:ok, _} = result) do
    if Process.whereis(ServiceRadar.PubSub),
      do: Phoenix.PubSub.broadcast(ServiceRadar.PubSub, @topic, :certificate_policy_changed)

    result
  end

  defp notify(error), do: error

  defp transaction(fun) do
    [ManagedComponent, ComponentCertificate, RevokedComponentCertificate]
    |> Ash.transact(fn ->
      case fun.() do
        {:error, reason} when is_atom(reason) ->
          {:error,
           InvalidArgument.exception(
             field: :component_certificate,
             value: reason,
             message: "certificate operation refused"
           )}

        result ->
          result
      end
    end)
    |> case do
      {:ok, result} ->
        result

      {:error, %InvalidArgument{field: :component_certificate, value: reason}} ->
        {:error, reason}

      {:error,
       %Ash.Error.Invalid{
         errors: [%InvalidArgument{field: :component_certificate, value: reason}]
       }} ->
        {:error, reason}

      error ->
        error
    end
  end
end
