defmodule ServiceRadar.NetworkConfig.CuePackArchive do
  @moduledoc """
  Deterministic `.srpack` archive packaging, SHA-256 manifest verification, and
  Ed25519 `UploadSignature` verification for NCM CUE vendor projection packs.
  """

  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Catalog.UploadSignature
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack

  @pack_kind "ncm_cue_pack"
  @hex64_regex ~r/\A[0-9a-f]{64}\z/

  @doc """
  Builds a deterministic `.srpack` (`tar.zst`) archive from a CUE pack file map
  (`%{"manifest.json" => map | json, "pack.cue" => binary, ...}`).
  """
  @spec build_srpack(map(), keyword()) ::
          {:ok,
           %{
             archive_bytes: binary(),
             archive_sha256: String.t(),
             manifest: map(),
             signature: map() | nil
           }}
          | {:error, term()}
  def build_srpack(raw_files, opts \\ []) when is_map(raw_files) and is_list(opts) do
    with {:ok, manifest_map, cue_files} <- prepare_build_inputs(raw_files),
         digests =
           Map.new(cue_files, fn {path, bytes} -> {path, PackManifest.sha256_hex(bytes)} end),
         manifest = Map.put(manifest_map, "files", digests),
         :ok <- validate_cue_pack_manifest(manifest, cue_files),
         manifest_json = UploadSignature.canonical_json(manifest),
         archive_map = Map.put(cue_files, "manifest.json", manifest_json),
         {:ok, tar_bytes} <- PackArchive.encode_ustar(archive_map) do
      archive_bytes =
        tar_bytes
        |> :zstd.compress(%{compressionLevel: 3})
        |> IO.iodata_to_binary()

      archive_sha256 = PackManifest.sha256_hex(archive_bytes)

      with {:ok, sig} <- maybe_sign_archive(manifest, archive_sha256, opts) do
        {:ok,
         %{
           archive_bytes: archive_bytes,
           archive_sha256: archive_sha256,
           manifest: manifest,
           signature: sig
         }}
      end
    end
  end

  @doc """
  Extracts, SHA-256 verifies, and Ed25519 signature-verifies a `.srpack` archive.
  Shared boundary used by both `import_srpack/4` and `CuePack`'s `:create` action.
  """
  @spec verify_signed_archive(binary(), map() | nil, map()) ::
          {:ok,
           %{
             manifest: map(),
             cue_files: map(),
             archive_sha256: String.t(),
             content_hash: String.t(),
             signer_key_id: String.t()
           }}
          | {:error, term()}
  def verify_signed_archive(archive_bytes, signature, trusted_keys)
      when is_binary(archive_bytes) and is_map(trusted_keys) do
    archive_sha256 = PackManifest.sha256_hex(archive_bytes)

    with {:ok, files} <- PackArchive.extract_raw(archive_bytes, verify_manifest_files: false),
         {:ok, manifest} <- extract_and_decode_manifest(files),
         cue_files = Map.delete(files, "manifest.json"),
         :ok <- validate_cue_pack_manifest(manifest, cue_files),
         :ok <- verify_manifest_digests(cue_files, manifest["files"]),
         :ok <- UploadSignature.verify(signature, manifest, archive_sha256, trusted_keys) do
      signer_key_id =
        (Map.get(signature || %{}, "key_id") || Map.get(signature || %{}, :key_id) || "")
        |> to_string()
        |> String.trim()

      {:ok,
       %{
         manifest: manifest,
         cue_files: cue_files,
         archive_sha256: archive_sha256,
         content_hash: CuePack.compute_content_hash(cue_files, manifest),
         signer_key_id: signer_key_id
       }}
    end
  end

  def verify_signed_archive(_, _, _), do: {:error, :invalid_archive_or_keys}

  @doc """
  Previews a signed `.srpack` by verifying the archive, validating the CUE
  bundle and returning pack attributes without writing to the database.

  With `install?: true`, pass an `:actor`. The `CuePack` create action verifies
  and validates the original signed archive. Set `activate?: true` to activate
  the pack after creation.
  """
  @spec import_srpack(binary(), map() | nil, map(), keyword()) ::
          {:ok, map() | CuePack.t()} | {:error, term()}
  def import_srpack(archive_bytes, signature, trusted_keys, opts \\ [])
      when is_binary(archive_bytes) and is_map(trusted_keys) and is_list(opts) do
    evaluator = Keyword.get(opts, :evaluator, &CueEvalPool.validate_pack/2)

    if Keyword.get(opts, :install?, false) do
      actor = Keyword.fetch!(opts, :actor)

      create_ctx =
        maybe_put_opt(
          %{cue_evaluator: evaluator, trusted_keys: trusted_keys},
          :cue_priv_dir,
          Keyword.get(opts, :cue_priv_dir)
        )

      create_params = %{
        archive_bytes: archive_bytes,
        upload_signature: signature,
        installed_by_actor_id: Keyword.get(opts, :actor_id),
        enabled: true,
        metadata: %{}
      }

      with {:ok, pack} <- CuePack.create(create_params, actor: actor, context: create_ctx) do
        if Keyword.get(opts, :activate?, false) do
          CuePack.activate(pack, actor: actor, context: create_ctx)
        else
          {:ok, pack}
        end
      end
    else
      with {:ok, verified} <- verify_signed_archive(archive_bytes, signature, trusted_keys),
           %{manifest: manifest, cue_files: cue_files} = verified,
           bundle = CuePack.bundle_files(cue_files, Keyword.take(opts, [:cue_priv_dir])),
           {:ok, %{"valid" => true}} <- validate_pack_bundle(evaluator, bundle, manifest) do
        {:ok,
         %{
           name: manifest["name"],
           pack_id: manifest["id"],
           version: manifest["version"],
           description: manifest["description"],
           vendor_syntax: manifest["vendor_syntax"],
           syntax_family: manifest["syntax_family"],
           egress_format: manifest["egress_format"] || "cli",
           cue_sources: cue_files,
           manifest: manifest,
           content_hash: verified.content_hash,
           signature: signature,
           signer_key_id: verified.signer_key_id,
           signature_verified: true,
           builtin: false,
           enabled: true,
           active: Keyword.get(opts, :activate?, false),
           installed_by_actor_id: Keyword.get(opts, :actor_id),
           metadata: %{"archive_sha256" => verified.archive_sha256}
         }}
      end
    end
  end

  defp maybe_put_opt(map, _key, nil), do: map
  defp maybe_put_opt(map, key, val), do: Map.put(map, key, val)

  defp prepare_build_inputs(raw_files) do
    files = Map.new(raw_files, fn {k, v} -> {to_string(k), v} end)

    with {:ok, raw_manifest} <- Map.fetch(files, "manifest.json"),
         {:ok, manifest_map} <- decode_manifest_input(raw_manifest) do
      cue_files = Map.delete(files, "manifest.json")

      if Enum.all?(cue_files, fn {path, body} ->
           allowed_cue_source_path?(path) and is_binary(body)
         end) do
        {:ok, manifest_map, cue_files}
      else
        {:error, :non_cue_or_unsafe_pack_file}
      end
    else
      :error -> {:error, :missing_manifest}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_manifest_input(map) when is_map(map),
    do: {:ok, Map.new(map, fn {k, v} -> {to_string(k), v} end)}

  defp decode_manifest_input(bin) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :invalid_manifest_json}
    end
  end

  defp decode_manifest_input(_), do: {:error, :invalid_manifest_json}

  defp maybe_sign_archive(manifest, archive_sha256, opts) do
    case {Keyword.get(opts, :signing_key), Keyword.get(opts, :key_id)} do
      {nil, _} -> {:ok, nil}
      {key, key_id} -> UploadSignature.sign(manifest, archive_sha256, key, key_id: key_id)
    end
  end

  defp extract_and_decode_manifest(files) do
    case Map.fetch(files, "manifest.json") do
      {:ok, bytes} when is_binary(bytes) ->
        case Jason.decode(bytes) do
          {:ok, map} when is_map(map) -> {:ok, map}
          _ -> {:error, :invalid_manifest_json}
        end

      _ ->
        {:error, :missing_manifest}
    end
  end

  defp validate_cue_pack_manifest(manifest, cue_files) do
    cond do
      Map.get(manifest, "pack_format_version") != 1 ->
        {:error, :unsupported_pack_format_version}

      Map.get(manifest, "pack_kind") != @pack_kind ->
        {:error, :invalid_pack_kind}

      not non_empty_string?(manifest["id"]) or not non_empty_string?(manifest["name"]) ->
        {:error, :missing_pack_identity}

      not valid_semver?(manifest["version"]) ->
        {:error, :invalid_semver}

      not CuePack.valid_vendor_syntax?(manifest["vendor_syntax"]) ->
        {:error, :unsupported_vendor_syntax}

      manifest["syntax_family"] not in CuePack.supported_syntax_families() ->
        {:error, :unsupported_syntax_family}

      (manifest["egress_format"] || "cli") not in CuePack.supported_egress_formats() ->
        {:error, :unsupported_egress_format}

      not Map.has_key?(cue_files, "pack.cue") ->
        {:error, :missing_pack_entrypoint}

      not Enum.all?(Map.keys(cue_files), &allowed_cue_source_path?/1) ->
        {:error, :non_cue_or_reserved_pack_file}

      not is_map(manifest["files"]) or map_size(manifest["files"]) == 0 ->
        {:error, :invalid_manifest_files}

      true ->
        :ok
    end
  end

  defp verify_manifest_digests(cue_files, declared_files) do
    actual_paths = cue_files |> Map.keys() |> MapSet.new()
    declared_paths = declared_files |> Map.keys() |> MapSet.new()

    cond do
      not MapSet.equal?(actual_paths, declared_paths) ->
        {:error, :manifest_file_inventory_mismatch}

      Enum.any?(declared_files, fn {path, hex} ->
        not (is_binary(hex) and Regex.match?(@hex64_regex, String.downcase(hex)) and
                 PackManifest.sha256_hex(Map.fetch!(cue_files, path)) == String.downcase(hex))
      end) ->
        {:error, :file_digest_mismatch}

      true ->
        :ok
    end
  end

  defp validate_pack_bundle(evaluator, bundle, manifest) do
    opts = [
      pack_id: manifest["id"],
      version: manifest["version"],
      vendor_syntax: manifest["vendor_syntax"],
      syntax_family: manifest["syntax_family"],
      egress_format: manifest["egress_format"] || "cli"
    ]

    case evaluator.(bundle, opts) do
      {:ok, %{"valid" => true}} = ok -> ok
      {:ok, other} -> {:error, {:cue_pack_invalid, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp allowed_cue_source_path?(path) when is_binary(path) do
    PackManifest.safe_relative_path?(path) and String.ends_with?(path, ".cue") and
      not String.starts_with?(path, "cue.mod/") and not String.starts_with?(path, "schema/")
  end

  defp allowed_cue_source_path?(_), do: false

  defp non_empty_string?(val), do: is_binary(val) and String.trim(val) != ""

  defp valid_semver?(val) when is_binary(val), do: Version.parse(val) != :error
  defp valid_semver?(_), do: false
end
