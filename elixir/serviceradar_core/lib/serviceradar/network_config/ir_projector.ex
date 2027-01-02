defmodule ServiceRadar.NetworkConfig.IrProjector do
  @moduledoc """
  Projects verbatim `NetworkConfig.Revision` configurations into canonical,
  secret-redacted `#DeviceConfig` IR snapshots (`platform.ncm_device_ir_snapshots`)
  via `Downparser.parse_to_ast/3` and `CueEvalPool`, with content-hash +
  `includes_implicit_defaults` skip caching, policy evaluation, lattice diffing,
  and egress rendering.
  """

  alias Ash.Error.Invalid
  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Catalog.UploadSignature
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack
  alias ServiceRadar.NetworkConfig.DeviceIrSnapshot
  alias ServiceRadar.NetworkConfig.Downparser
  alias ServiceRadar.NetworkConfig.IrProjector.GnmiEnvelope
  alias ServiceRadar.NetworkConfig.IrProjector.Support
  alias ServiceRadar.NetworkConfig.Revision

  @doc "Infers the canonical `ConfigNode` syntax family for a vendor + config body."
  @spec infer_syntax_family(String.t(), String.t()) :: String.t()
  defdelegate infer_syntax_family(vendor_syntax, body \\ ""), to: Support

  @doc "Computes deterministic SHA-256 hash over a canonical `#DeviceConfig` IR map."
  @spec ir_hash(map()) :: String.t()
  def ir_hash(ir) when is_map(ir) do
    :sha256
    |> :crypto.hash(UploadSignature.canonical_json(ir))
    |> Base.encode16(case: :lower)
  end

  @doc """
  Projects a `Revision` into `DeviceIrSnapshot` using the active `CuePack`.
  Skips AST parsing and CUE evaluation if a matching snapshot already exists for
  `(revision.id, pack.id, pack.version)` with identical `content_hash` and
  monotonic `includes_implicit_defaults`.
  """
  @spec project_revision(Revision.t(), keyword()) ::
          {:ok, :projected, DeviceIrSnapshot.t()}
          | {:ok, :skipped_cached, DeviceIrSnapshot.t()}
          | {:ok, :no_active_pack}
          | {:error, term()}
  def project_revision(%Revision{} = revision, opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ir_projector))

    syntax_family =
      Keyword.get_lazy(opts, :syntax_family, fn ->
        infer_revision_syntax_family(revision)
      end)

    pack_loader = Keyword.get(opts, :pack_loader, &fetch_active_pack(&1, &2, actor))

    snapshot_lookup =
      Keyword.get(opts, :snapshot_lookup, &fetch_existing_snapshot(&1, &2, &3, actor))

    snapshot_writer =
      Keyword.get(opts, :snapshot_writer, &DeviceIrSnapshot.upsert_snapshot(&1, actor: actor))

    ast_parser = Keyword.get(opts, :ast_parser, &Downparser.parse_to_ast/3)
    evaluator = Keyword.get(opts, :evaluator, &CueEvalPool.project_ast/4)
    policy_evaluator = Keyword.get(opts, :policy_evaluator, &CueEvalPool.evaluate_policy/4)

    case resolve_pack_and_parse_mode(pack_loader, revision, syntax_family) do
      {:ok, %CuePack{} = pack, parse_mode} ->
        includes_defaults? = revision.includes_implicit_defaults == true

        case snapshot_lookup.(revision.id, pack.id, pack.version) do
          {:ok, %DeviceIrSnapshot{} = existing}
          when existing.content_hash == revision.content_hash and
                 (existing.includes_implicit_defaults == true or not includes_defaults?) ->
            {:ok, :skipped_cached, existing}

          {:ok, _stale_or_nil} ->
            run_projection(
              revision,
              pack,
              parse_mode,
              includes_defaults?,
              ast_parser,
              evaluator,
              policy_evaluator,
              snapshot_writer,
              opts
            )

          {:error, reason} ->
            {:error, reason}
        end

      {:ok, :no_active_pack} ->
        {:ok, :no_active_pack}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Renders desired IR through the active `CuePack` into a Chasm `template_snapshot`."
  @spec render_script_snapshot(map(), String.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def render_script_snapshot(ir_intent, vendor, timeout_seconds, opts \\ [])
      when is_map(ir_intent) and is_binary(vendor) do
    desired_ir = Map.get(ir_intent, "desired_ir")
    raw_observed = Map.get(ir_intent, "observed_ir")
    renderer = Keyword.get(opts, :ir_renderer, &render_egress/3)
    actor = Keyword.get(opts, :actor, SystemActor.system(:ir_projector))

    cond do
      not is_map(desired_ir) ->
        {:error, :missing_desired_ir}

      not is_nil(raw_observed) and not is_map(raw_observed) ->
        {:error, :invalid_observed_ir}

      true ->
        observed_ir = raw_observed || %{}

        syntax_family =
          Map.get(ir_intent, "syntax_family") ||
            get_in(desired_ir, ["metadata", "syntax_family"]) ||
            get_in(observed_ir, ["metadata", "syntax_family"]) ||
            infer_syntax_family(vendor, "")

        case renderer.(
               desired_ir,
               observed_ir,
               Keyword.merge(opts,
                 actor: actor,
                 vendor_syntax: vendor,
                 syntax_family: syntax_family
               )
             ) do
          {:ok, %{target_format: "cli", commands: [_ | _] = commands}} ->
            {:ok,
             %{
               "name" => Map.get(ir_intent, "name", "cue-ir-egress"),
               "cli_template" => Enum.join(commands, "\n"),
               "variables" => [],
               "vendor_syntaxes" => [vendor],
               "timeout_seconds" => timeout_seconds
             }}

          {:ok, %{target_format: other}} ->
            {:error, {:unsupported_egress_format, other}}

          {:ok, %{commands: []}} ->
            {:error, :empty_rendered_commands}

          {:error, _} = err ->
            err
        end
    end
  end

  @doc "Renders desired IR through the active `CuePack` for `(vendor_syntax, syntax_family)`."
  @spec render_egress(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def render_egress(desired_ir, observed_ir \\ %{}, opts \\ [])
      when is_map(desired_ir) and is_map(observed_ir) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ir_projector))
    vendor = Keyword.fetch!(opts, :vendor_syntax)

    family =
      Keyword.get_lazy(opts, :syntax_family, fn ->
        get_in(desired_ir, ["metadata", "syntax_family"]) ||
          get_in(observed_ir, ["metadata", "syntax_family"]) ||
          infer_syntax_family(vendor, "")
      end)

    pack_loader = Keyword.get(opts, :pack_loader, &fetch_active_pack(&1, &2, actor))
    renderer = Keyword.get(opts, :renderer, &CueEvalPool.render_egress/4)

    observed =
      if map_size(observed_ir) == 0 do
        %{
          "schema_version" => "1",
          "metadata" => %{
            "vendor_syntax" => vendor,
            "syntax_family" => family,
            "includes_implicit_defaults" => false
          }
        }
      else
        observed_ir
      end

    with :ok <- Support.validate_render_request(vendor, family, desired_ir, observed_ir),
         {:ok, %CuePack{} = pack} <- pack_loader.(vendor, family),
         bundle = CuePack.bundle_files(pack.cue_sources, Keyword.take(opts, [:cue_priv_dir])),
         {:ok, result} <-
           renderer.(
             bundle,
             desired_ir,
             observed,
             Keyword.put_new(opts, :target_format, pack.egress_format)
           ) do
      {:ok,
       %{
         target_format: Map.get(result, "target_format", pack.egress_format),
         payload_text: Map.get(result, "payload_text", ""),
         payload_json: Map.get(result, "payload_json"),
         commands: Map.get(result, "commands", [])
       }}
    else
      {:ok, :no_active_pack} -> {:error, {:no_active_cue_pack, vendor, family}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Evaluates the active pack's `constraints` against the IR and capture context.

  Built-in packs return hygiene findings and an empty `cve_evaluations` list.
  The evaluator does not turn top-level `cve_rules` definitions into verdicts.
  """
  @spec evaluate_policy(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def evaluate_policy(ir, opts \\ []) when is_map(ir) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ir_projector))
    vendor = Keyword.get(opts, :vendor_syntax) || get_in(ir, ["metadata", "vendor_syntax"])

    family =
      Keyword.get(opts, :syntax_family) || get_in(ir, ["metadata", "syntax_family"]) ||
        infer_syntax_family(vendor || "", "")

    pack_loader = Keyword.get(opts, :pack_loader, &fetch_active_pack(&1, &2, actor))
    evaluator = Keyword.get(opts, :policy_evaluator, &CueEvalPool.evaluate_policy/4)

    case pack_loader.(vendor, family) do
      {:ok, %CuePack{} = pack} ->
        bundle = CuePack.bundle_files(pack.cue_sources, Keyword.take(opts, [:cue_priv_dir]))

        context =
          policy_context(
            Keyword.get(opts, :includes_implicit_defaults, false),
            Keyword.get(opts, :config_kind),
            Keyword.get(opts, :scope_paths)
          )

        evaluator.(bundle, ir, context, opts)

      {:ok, :no_active_pack} ->
        {:error, {:no_active_cue_pack, vendor, family}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Checks CUE unification and compares observed IR with partial desired intent.

  A successful result includes the pack's `external_dependencies` list, which
  may be empty. Missing, invalid, or undecodable dependency output fails the
  evaluation even if the pack passed installation checks.

  Omitted map fields are unchanged. The diff compares `entries` and `rules` by
  position, even when each item has a unique name, so reordering is visible.
  For other lists, a shared unique string key (`name`, `username`, or `host`)
  limits comparison to the requested items by key. Positional comparisons
  include removals at the end of the list.
  """
  @spec unify_diff(map(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def unify_diff(observed_ir, desired_ir, opts \\ [])
      when is_map(observed_ir) and is_map(desired_ir) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:ir_projector))

    vendor =
      Keyword.get(opts, :vendor_syntax) || get_in(desired_ir, ["metadata", "vendor_syntax"])

    family =
      Keyword.get(opts, :syntax_family) || get_in(desired_ir, ["metadata", "syntax_family"]) ||
        infer_syntax_family(vendor || "", "")

    pack_loader = Keyword.get(opts, :pack_loader, &fetch_active_pack(&1, &2, actor))
    unifier = Keyword.get(opts, :unifier, &CueEvalPool.unify_diff/4)

    case pack_loader.(vendor, family) do
      {:ok, %CuePack{} = pack} ->
        bundle = CuePack.bundle_files(pack.cue_sources, Keyword.take(opts, [:cue_priv_dir]))
        unifier.(bundle, observed_ir, desired_ir, opts)

      {:ok, :no_active_pack} ->
        {:error, {:no_active_cue_pack, vendor, family}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp infer_revision_syntax_family(%Revision{config_format: fmt})
       when fmt in ["yang_json_ietf", "yang_json"],
       do: "json_ietf"

  defp infer_revision_syntax_family(%Revision{config_format: fmt})
       when fmt in ["yang_xml", "xml"], do: "xml"

  defp infer_revision_syntax_family(%Revision{vendor_syntax: vendor, body: body}) do
    infer_syntax_family(vendor || "", body || "")
  end

  defp resolve_pack_and_parse_mode(pack_loader, %Revision{} = revision, "json_ietf") do
    vendor = normalize_vendor_name(revision.vendor_syntax)

    direct_result =
      if vendor in ["", "unknown", "openconfig"] do
        {:ok, :no_active_pack}
      else
        pack_loader.(vendor, "json_ietf")
      end

    case direct_result do
      {:ok, %CuePack{} = pack} ->
        {:ok, pack, :openconfig_json}

      {:ok, :no_active_pack} ->
        if Support.openconfig_gnmi_revision?(revision) do
          case pack_loader.("openconfig_gnmi", "json_ietf") do
            {:ok, %CuePack{} = pack} -> {:ok, pack, :openconfig_json}
            other -> other
          end
        else
          {:ok, :no_active_pack}
        end

      other ->
        other
    end
  end

  defp resolve_pack_and_parse_mode(
         pack_loader,
         %Revision{vendor_syntax: "juniper_junos"},
         "brace"
       ) do
    case pack_loader.("juniper_junos", "brace") do
      {:ok, %CuePack{} = pack} ->
        {:ok, pack, {:direct, "brace"}}

      {:ok, :no_active_pack} ->
        case pack_loader.("juniper_junos", "set") do
          {:ok, %CuePack{} = set_pack} -> {:ok, set_pack, :junos_brace_to_set}
          other -> other
        end

      other ->
        other
    end
  end

  defp resolve_pack_and_parse_mode(pack_loader, %Revision{vendor_syntax: vendor}, syntax_family) do
    case pack_loader.(vendor, syntax_family) do
      {:ok, %CuePack{} = pack} -> {:ok, pack, {:direct, syntax_family}}
      other -> other
    end
  end

  defp normalize_vendor_name(vendor) when is_binary(vendor),
    do: vendor |> String.trim() |> String.downcase()

  defp normalize_vendor_name(_), do: ""

  defp parse_ast_for_mode(ast_parser, body, {:direct, family}), do: ast_parser.(body, family, [])

  defp parse_ast_for_mode(ast_parser, body, :openconfig_json) do
    with {:ok, prepared} <- Support.prepare_openconfig_json_body(body) do
      ast_parser.(prepared, "json_ietf", [])
    end
  end

  defp parse_ast_for_mode(ast_parser, body, :junos_brace_to_set) do
    with {:ok, brace_ast} <- ast_parser.(body, "brace", []) do
      Support.junos_brace_ast_to_set_ast(brace_ast)
    end
  end

  defp run_projection(
         revision,
         pack,
         parse_mode,
         includes_defaults?,
         ast_parser,
         evaluator,
         policy_evaluator,
         snapshot_writer,
         opts
       ) do
    bundle = CuePack.bundle_files(pack.cue_sources, Keyword.take(opts, [:cue_priv_dir]))
    snapshot_family = pack.syntax_family
    snapshot_vendor = pack.vendor_syntax

    context = %{
      "device_uid" => revision.device_uid,
      "vendor_syntax" => snapshot_vendor,
      "config_kind" => to_string(revision.config_kind),
      "includes_implicit_defaults" => includes_defaults?
    }

    with {:ok, ast} <- parse_ast_for_mode(ast_parser, revision.body, parse_mode),
         {:ok, projected} <- evaluator.(bundle, ast, context, opts),
         raw_unmodeled = Map.get(projected, "unmodeled_stanzas", []),
         scrubbed_unmodeled = DeviceIrSnapshot.scrub_unmodeled_stanzas(raw_unmodeled),
         raw_ir = Map.get(projected, "ir", %{}),
         ir =
           if(Map.has_key?(raw_ir, "unmodeled_stanzas"),
             do: Map.put(raw_ir, "unmodeled_stanzas", scrubbed_unmodeled),
             else: raw_ir
           ),
         :ok <- DeviceIrSnapshot.validate_redacted_ir(ir),
         :ok <- DeviceIrSnapshot.validate_redacted_unmodeled_stanzas(scrubbed_unmodeled),
         {:ok, findings} <-
           merge_policy_findings(
             Map.get(projected, "findings", []),
             bundle,
             ir,
             policy_context(
               includes_defaults?,
               revision.config_kind,
               revision_scope_paths(revision)
             ),
             policy_evaluator,
             opts
           ),
         attrs = %{
           device_uid: revision.device_uid,
           revision_id: revision.id,
           cue_pack_id: pack.id,
           cue_pack_version: pack.version,
           config_kind: revision.config_kind,
           vendor_syntax: snapshot_vendor,
           syntax_family: snapshot_family,
           content_hash: revision.content_hash,
           ir_hash: ir_hash(ir),
           includes_implicit_defaults: includes_defaults?,
           ir_json: ir,
           unmodeled_stanzas: scrubbed_unmodeled,
           external_dependencies: Map.get(projected, "external_dependencies", []),
           hygiene_findings: findings,
           projected_at: DateTime.utc_now()
         },
         {:ok, snapshot} <- snapshot_writer.(attrs) do
      {:ok, :projected, snapshot}
    end
  end

  defp merge_policy_findings(initial_findings, bundle, ir, policy_ctx, policy_evaluator, opts) do
    case policy_evaluator.(bundle, ir, policy_ctx, opts) do
      {:ok, %{"findings" => policy_findings}} when is_list(policy_findings) ->
        {:ok, Enum.uniq(initial_findings ++ policy_findings)}

      {:ok, _} ->
        {:ok, initial_findings}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp policy_context(includes_defaults?, config_kind, scope_paths) do
    base = %{"includes_implicit_defaults" => includes_defaults? == true}

    base =
      if is_nil(config_kind) do
        base
      else
        Map.put(base, "config_kind", to_string(config_kind))
      end

    normalized_scopes = extract_scope_path_strings(scope_paths)

    if normalized_scopes == [] do
      base
    else
      Map.put(base, "scope_paths", normalized_scopes)
    end
  end

  defp revision_scope_paths(%Revision{scope_paths: scopes, body: body}) do
    case extract_scope_path_strings(scopes) do
      [] -> GnmiEnvelope.envelope_requested_paths(body)
      list -> list
    end
  end

  defp extract_scope_path_strings(scopes) when is_list(scopes) do
    Enum.flat_map(scopes, fn
      %{"path" => p} when is_binary(p) and p != "" -> [p]
      %{path: p} when is_binary(p) and p != "" -> [p]
      p when is_binary(p) and p != "" -> [p]
      _ -> []
    end)
  end

  defp extract_scope_path_strings(_), do: []

  defp fetch_active_pack(vendor_syntax, syntax_family, actor) do
    case CuePack.active_for_vendor(vendor_syntax, syntax_family, actor: actor) do
      {:ok, %CuePack{} = pack} -> {:ok, pack}
      {:error, %NotFound{}} -> {:ok, :no_active_pack}
      {:error, %Invalid{errors: [%NotFound{}]}} -> {:ok, :no_active_pack}
      {:error, reason} -> {:error, reason}
    end
  end

  defp fetch_existing_snapshot(revision_id, pack_id, pack_version, actor) do
    case DeviceIrSnapshot.by_revision_and_pack(revision_id, pack_id, pack_version, actor: actor) do
      {:ok, %DeviceIrSnapshot{} = snap} -> {:ok, snap}
      {:error, %NotFound{}} -> {:ok, nil}
      {:error, %Invalid{errors: [%NotFound{}]}} -> {:ok, nil}
      {:error, reason} -> {:error, reason}
    end
  end
end
