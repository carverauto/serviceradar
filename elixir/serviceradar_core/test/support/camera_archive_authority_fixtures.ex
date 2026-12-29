defmodule ServiceRadar.Test.CameraArchiveAuthorityFixtures do
  @moduledoc false

  import ExUnit.Assertions
  import ServiceRadar.Test.CameraArchiveFixtures, only: [archive_installation: 0, digest: 1]

  alias ServiceRadar.Camera.ArchiveAuthorities
  alias ServiceRadar.Camera.ArchiveAuthorityConfig
  alias ServiceRadar.Camera.ArchiveUploads
  alias ServiceRadar.Repo
  alias ServiceRadar.Test.CameraRelayFixtures, as: Fixtures

  @installation archive_installation()

  def verified_object(ctx, role, manifest_budget \\ 30_000) do
    {principal, context} =
      case role do
        :init -> install_init(ctx)
        :media -> install_media(ctx)
        :manifest -> install_manifest(ctx, manifest_budget)
      end

    bytes =
      case role do
        :init ->
          "i"

        :media ->
          ctx.media_bytes

        :manifest ->
          assert {:ok, %{bytes: bytes}} = ArchiveUploads.prepare_manifest(ctx.lease, ctx.opts)
          bytes
      end

    {:ok, dispatch} =
      case role do
        :manifest -> ArchiveUploads.prepare_manifest_dispatch(ctx.lease, 30_000, ctx.opts)
        _ -> ArchiveUploads.prepare_dispatch(ctx.lease, role, :put_object, 30_000, ctx.opts)
      end

    assert {:ok, grant} =
             ArchiveUploads.authorize(role, ctx.lease, dispatch.id, principal, context, ctx.opts)

    assert grant["object_sha256"] == digest(bytes) and grant["byte_length"] == byte_size(bytes)

    verification = %{
      "schema_version" => 1,
      "put_request_sha256" => digest("synthetic signed #{role} request"),
      "etag" => ~s("synthetic-#{role}-etag"),
      "version_id" =>
        Map.get(Map.get(ctx, :object_versions, %{}), role, "synthetic-#{role}-version"),
      "byte_length" => byte_size(bytes),
      "object_sha256" => digest(bytes),
      "encryption" => "AES256"
    }

    assert {:ok, _} = ArchiveUploads.observe_unknown(ctx.lease, dispatch.id, ctx.opts)

    assert {:ok, _} =
             ArchiveUploads.observe_response(
               ctx.lease,
               dispatch.id,
               Map.reject(
                 %{
                   "status" => 200,
                   "etag" => verification["etag"],
                   "version_id" => verification["version_id"]
                 },
                 fn {_key, value} -> is_nil(value) end
               ),
               ctx.opts
             )

    assert {:ok, verified} =
             ArchiveUploads.observe_verification(
               role,
               ctx.lease,
               dispatch.id,
               principal,
               context,
               verification,
               ctx.opts
             )

    %{dispatch: verified, principal: principal, context: context, verification: verification}
  end

  def install_manifest(ctx, max_operation_ms \\ 30_000) do
    {principal, desired, challenge, context} =
      init_documents(ctx, "1", fn desired ->
        desired
        |> Map.put("operation", "manifest_put_verified_v1")
        |> Map.put("limits", %{
          "max_manifest_bytes" => 2_097_152,
          "max_operation_ms" => max_operation_ms,
          "max_in_flight" => 1
        })
      end)

    assert {:ok, _} = ArchiveAuthorities.challenge(:manifest, principal, challenge, ctx.opts)

    assert {:ok, %{"state" => "applied"}} =
             ArchiveAuthorities.apply(
               :manifest,
               @installation,
               %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]},
               ctx.opts
             )

    {principal, context}
  end

  def install_media(ctx) do
    {principal, desired, challenge, context} =
      init_documents(ctx, "1", fn desired ->
        desired
        |> Map.put("operation", "media_put_verified_v1")
        |> Map.put("limits", %{
          "max_media_bytes" => 16_777_216,
          "max_operation_ms" => 30_000,
          "max_in_flight" => 1
        })
      end)

    assert {:ok, _} = ArchiveAuthorities.challenge(:media, principal, challenge, ctx.opts)

    assert {:ok, %{"state" => "applied"}} =
             ArchiveAuthorities.apply(
               :media,
               @installation,
               %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]},
               ctx.opts
             )

    {principal, context}
  end

  def database_ms do
    %{rows: [[now]]} =
      Repo.query!("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")

    now
  end

  def init_documents(ctx, revision \\ "1", transform \\ &Function.identity/1) do
    principal =
      Map.merge(@installation, %{
        storage_service_id: "storage-worker-example",
        credential_reference: "storage-key-example",
        credential_generation: 1
      })

    now = database_ms()

    checks =
      ~w(intended_operations anonymous_access_denied foreign_environment_access_denied recorder_privilege_boundary reader_privilege_boundary private_acl_policy endpoint_tls_redirect_boundary browser_cors put_aes256_attestation multipart_aes256_attestation put_missing_aes256_denied put_noncompliant_aes256_denied multipart_missing_aes256_denied multipart_noncompliant_aes256_denied atomic_put_no_overwrite atomic_completion_no_overwrite integrity_object_identity conditional_ranges multipart_recovery)

    desired = %{
      "schema_version" => 1,
      "revision" => revision,
      "binding_id" => ctx.binding.id,
      "local_storage_id" => ctx.block.storage_id,
      "operation" => "init_put_verified_v1",
      "protection_mode" => "sse_s3_aes256",
      "limits" => %{
        "max_init_bytes" => 1_048_576,
        "max_operation_ms" => 5000,
        "max_in_flight" => 1
      },
      "qualification_report" => %{
        "schema_version" => 1,
        "binding_id" => ctx.binding.id,
        "destination" => Fixtures.archive_destination(ctx.binding.provisioning_ref),
        "provider_resource_id" => "region-example/bucket-example",
        "endpoint_type" => "endpoint-class-example",
        "credential" => %{
          "reference" => principal.credential_reference,
          "generation" => 1,
          "storage_service_id" => principal.storage_service_id
        },
        "policy_revision" => "policy-example",
        "operation_mode" => "mediated_immutable_archive_v1",
        "issued_at_ms" => now - 1_000,
        "expires_at_ms" => now + 60_000,
        "result_ref" => "report-example",
        "checks" => Map.new(checks, &{&1, "passed"})
      }
    }

    desired = transform.(desired)
    {challenge, context} = challenge_for(principal, desired)
    {principal, desired, challenge, context}
  end

  def challenge_for(principal, desired) do
    assert {:ok, kind} = ArchiveAuthorityConfig.kind(desired)
    assert {:ok, parsed} = ArchiveAuthorityConfig.parse(kind, principal, desired)
    boot = Ecto.UUID.generate()
    nonce = digest(Ecto.UUID.generate())

    {%{
       "schema_version" => 1,
       "revision" => desired["revision"],
       "binding_id" => desired["binding_id"],
       "desired_sha256" => parsed.desired_sha256,
       "storage_boot_id" => boot,
       "nonce" => nonce
     },
     %{
       desired_sha256: parsed.desired_sha256,
       storage_boot_id: boot,
       nonce: digest("grant:" <> nonce)
     }}
  end

  def install_init(ctx, revision \\ "1", transform \\ &Function.identity/1) do
    {principal, desired, challenge, context} = init_documents(ctx, revision, transform)
    assert {:ok, _} = ArchiveAuthorities.challenge(:init, principal, challenge, ctx.opts)

    assert {:ok, %{"state" => "applied"}} =
             ArchiveAuthorities.apply(
               :init,
               @installation,
               %{"schema_version" => 1, "desired" => desired, "nonce" => challenge["nonce"]},
               ctx.opts
             )

    {principal, context}
  end

  def revoke_document(ctx, revision),
    do: %{"schema_version" => 1, "binding_id" => ctx.binding.id, "revision" => revision}
end
