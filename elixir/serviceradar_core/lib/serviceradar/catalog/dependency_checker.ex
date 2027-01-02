defmodule ServiceRadar.Catalog.DependencyChecker do
  @moduledoc """
  Verifies Solution Pack `plugin_dependencies` against
  `ServiceRadar.Plugins.PluginPackage` and `dashboard_package_dependencies` /
  bundled `resources.dashboard_packages` against
  `ServiceRadar.Dashboards.DashboardPackage` (`2.5`, Decision 5,
  `wasm-plugin-system`, `add-solution-pack-dashboard-packages`).

  Enforces the hard capability boundary: Solution Pack installation NEVER
  auto-approves `:staged` Wasm plugin packages or `:staged` SDK browser-module
  dashboard packages. Any required dependency that is missing or awaiting
  administrator approval blocks active installation and surfaces its review path.
  """

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Dashboards.DashboardPackage
  alias ServiceRadar.Dashboards.Manifest, as: DashboardManifest
  alias ServiceRadar.Dashboards.PackageImport, as: DashboardPackageImport
  alias ServiceRadar.DeclarativeChecks.CanonicalJSON
  alias ServiceRadar.Plugins.PluginPackage

  @plugins_review_path "/settings/agents/plugins"
  @dashboard_packages_review_path "/settings/dashboards/packages"

  @type dependency_status :: %{
          package_id: String.t(),
          version_constraint: String.t(),
          required: boolean(),
          status: :satisfied | :staged_approval_required | :missing,
          matched_version: String.t() | nil,
          review_path: String.t() | nil,
          message: String.t()
        }

  @type dashboard_dependency_status :: %{
          dashboard_id: String.t(),
          version_constraint: String.t(),
          required: boolean(),
          bundled?: boolean(),
          manifest_file: String.t() | nil,
          renderer_file: String.t() | nil,
          expected_content_hash: String.t() | nil,
          expected_manifest_sha256: String.t() | nil,
          expected_manifest: map() | nil,
          route_slug: String.t() | nil,
          placement: String.t(),
          name: String.t() | nil,
          settings: map(),
          status:
            :satisfied
            | :staged_approval_required
            | :disabled_approval_required
            | :conflict
            | :missing,
          matched_package_id: String.t() | nil,
          matched_version: String.t() | nil,
          matched_settings_schema: map() | nil,
          review_path: String.t() | nil,
          message: String.t()
        }

  @doc """
  Evaluates a pack manifest's `plugin_dependencies` and dashboard package
  dependencies (both explicit `dashboard_package_dependencies` and implicit
  bundled `resources.dashboard_packages`) and returns a structured readiness
  report.

  Supports optional `:plugin_packages_loader` `(package_id -> [map()])`,
  `:dashboard_packages_loader` `(dashboard_id -> [map()])`, and
  `:bundled_dashboard_packages` (validated bundled package metadata carrying
  exact `renderer_sha256`/`content_hash` and normalized SDK manifest identity)
  in `opts`.
  """
  @spec check(map() | [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def check(manifest_or_deps, opts \\ [])

  def check(manifest, opts) when is_map(manifest) and is_list(opts) do
    plugin_deps =
      Map.get(manifest, "plugin_dependencies") || Map.get(manifest, :plugin_dependencies) || []

    plugin_deps = if is_list(plugin_deps), do: plugin_deps, else: []
    plugin_results = Enum.map(plugin_deps, &evaluate_dependency(&1, opts))
    dash_deps = collect_dashboard_dependencies(manifest, opts)
    dash_results = Enum.map(dash_deps, &evaluate_dashboard_dependency(&1, opts))

    plugin_blocking = Enum.filter(plugin_results, &(&1.required and &1.status != :satisfied))
    dash_blocking = Enum.filter(dash_results, &(&1.required and &1.status != :satisfied))

    {:ok,
     %{
       ready?: plugin_blocking == [] and dash_blocking == [],
       blocking_count: length(plugin_blocking) + length(dash_blocking),
       review_path: @plugins_review_path,
       dashboard_review_path: @dashboard_packages_review_path,
       dependencies: plugin_results,
       dashboard_dependencies: dash_results
     }}
  end

  def check(deps, opts) when is_list(deps) and is_list(opts) do
    results = Enum.map(deps, &evaluate_dependency(&1, opts))

    blocking =
      Enum.filter(results, fn res ->
        res.required and res.status != :satisfied
      end)

    {:ok,
     %{
       ready?: blocking == [],
       blocking_count: length(blocking),
       review_path: @plugins_review_path,
       dashboard_review_path: @dashboard_packages_review_path,
       dependencies: results,
       dashboard_dependencies: []
     }}
  end

  def check(_other, _opts),
    do:
      {:ok,
       %{
         ready?: true,
         blocking_count: 0,
         review_path: @plugins_review_path,
         dashboard_review_path: @dashboard_packages_review_path,
         dependencies: [],
         dashboard_dependencies: []
       }}

  @doc false
  @spec collect_dashboard_dependencies(map(), keyword()) :: [map()]
  def collect_dashboard_dependencies(manifest, opts \\ []) when is_map(manifest) do
    bundled_identities =
      index_bundled_identities(Keyword.get(opts, :bundled_dashboard_packages, []))

    explicit =
      manifest
      |> field_get(:dashboard_package_dependencies, [])
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.map(&normalize_explicit_dashboard_dep/1)

    resources = field_get(manifest, :resources, %{}) || %{}

    bundled =
      if is_map(resources) do
        resources
        |> field_get(:dashboard_packages, [])
        |> List.wrap()
        |> Enum.filter(&is_map/1)
        |> Enum.map(&normalize_bundled_dashboard_dep(&1, bundled_identities))
      else
        []
      end

    bundled ++ explicit
  end

  defp index_bundled_identities(items) when is_list(items) do
    Enum.reduce(items, %{}, fn item, acc ->
      case extract_bundle_identity(item) do
        {nil, _} ->
          acc

        {key, identity} ->
          Map.put(acc, key, identity)
      end
    end)
  end

  defp index_bundled_identities(_other), do: %{}

  defp extract_bundle_identity(item) when is_map(item) do
    manifest_struct = field_get(item, :manifest, nil)
    entry = field_get(item, :entry, nil)

    dashboard_id =
      cond do
        is_struct(manifest_struct, DashboardManifest) -> manifest_struct.id
        is_map(entry) -> field_get(entry, :dashboard_id, nil)
        true -> field_get(item, :dashboard_id, nil)
      end

    version =
      cond do
        is_struct(manifest_struct, DashboardManifest) -> manifest_struct.version
        is_map(entry) -> field_get(entry, :version, nil)
        true -> field_get(item, :version, nil)
      end

    content_hash =
      normalize_sha(
        field_get(item, :renderer_sha256, nil) ||
          field_get(item, :content_hash, nil)
      )

    normalized_manifest = field_get(item, :normalized_manifest, nil)

    manifest_sha256 =
      normalize_sha(field_get(item, :manifest_sha256, nil)) ||
        if(is_map(normalized_manifest),
          do: normalized_manifest |> Map.delete("source") |> CanonicalJSON.sha256()
        )

    key =
      if is_binary(dashboard_id) and dashboard_id != "" and is_binary(version) and version != "" do
        {dashboard_id, version}
      end

    {key,
     %{
       expected_content_hash: content_hash,
       expected_manifest: if(is_map(normalized_manifest), do: normalized_manifest),
       expected_manifest_sha256: manifest_sha256
     }}
  end

  defp extract_bundle_identity(_other), do: {nil, %{}}

  defp normalize_explicit_dashboard_dep(dep) do
    %{
      dashboard_id: to_string(field_get(dep, :dashboard_id, "")),
      version_constraint: to_string(field_get(dep, :version_constraint, ">= 0.0.0")),
      required: field_get(dep, :required, true) != false,
      bundled?: false,
      manifest_file: nil,
      renderer_file: nil,
      expected_content_hash: nil,
      expected_manifest: nil,
      expected_manifest_sha256: nil,
      route_slug: field_get(dep, :route_slug, nil),
      placement: to_string(field_get(dep, :placement, nil) || "dashboard"),
      name: field_get(dep, :name, nil),
      settings: field_get(dep, :settings, %{}) || %{}
    }
  end

  defp normalize_bundled_dashboard_dep(entry, bundled_identities) do
    dashboard_id = to_string(field_get(entry, :dashboard_id, ""))
    version = to_string(field_get(entry, :version, ""))
    {_, inline_identity} = extract_bundle_identity(entry)
    opt_identity = Map.get(bundled_identities, {dashboard_id, version}, %{})

    expected_content_hash =
      Map.get(opt_identity, :expected_content_hash) ||
        Map.get(inline_identity, :expected_content_hash)

    expected_manifest =
      Map.get(opt_identity, :expected_manifest) ||
        Map.get(inline_identity, :expected_manifest)

    expected_manifest_sha256 =
      Map.get(opt_identity, :expected_manifest_sha256) ||
        Map.get(inline_identity, :expected_manifest_sha256)

    %{
      dashboard_id: dashboard_id,
      version_constraint: "== #{version}",
      required: field_get(entry, :required, true) != false,
      bundled?: true,
      manifest_file: field_get(entry, :manifest_file, nil),
      renderer_file: field_get(entry, :renderer_file, nil),
      expected_content_hash: expected_content_hash,
      expected_manifest: expected_manifest,
      expected_manifest_sha256: expected_manifest_sha256,
      route_slug: field_get(entry, :route_slug, nil),
      placement: to_string(field_get(entry, :placement, nil) || "dashboard"),
      name: field_get(entry, :name, nil),
      settings: field_get(entry, :settings, %{}) || %{}
    }
  end

  defp evaluate_dashboard_dependency(dep, opts) when is_map(dep) do
    packages = load_dashboard_packages(dep.dashboard_id, opts)

    version_matching =
      packages
      |> Enum.filter(&version_matches?(&1, dep.version_constraint))
      |> sort_versions_desc()

    {identity_matching, conflicting} =
      if dep.bundled? do
        Enum.split_with(version_matching, &bundle_identity_matches?(&1, dep))
      else
        {version_matching, []}
      end

    satisfied =
      Enum.find(identity_matching, fn pkg ->
        normalize_dashboard_status(pkg) == :enabled and verification_status(pkg) == "verified"
      end)

    approval_needed =
      Enum.find(identity_matching, fn pkg ->
        st = normalize_dashboard_status(pkg)

        st == :staged or
          (st == :enabled and verification_status(pkg) != "verified") or
          (st == :disabled and verification_status(pkg) != "verified")
      end)

    disabled_verified =
      Enum.find(identity_matching, fn pkg ->
        normalize_dashboard_status(pkg) == :disabled and verification_status(pkg) == "verified"
      end)

    conflict_pkg = List.first(conflicting)

    base = %{
      dashboard_id: dep.dashboard_id,
      version_constraint: dep.version_constraint,
      required: dep.required,
      bundled?: dep.bundled?,
      manifest_file: dep.manifest_file,
      renderer_file: dep.renderer_file,
      expected_content_hash: dep.expected_content_hash,
      expected_manifest_sha256: dep.expected_manifest_sha256,
      expected_manifest: dep.expected_manifest,
      route_slug: dep.route_slug,
      placement: dep.placement,
      name: dep.name,
      settings: dep.settings
    }

    cond do
      not is_nil(satisfied) ->
        ver = pkg_version(satisfied)
        settings_schema = field_get(satisfied, :settings_schema, %{})

        Map.merge(base, %{
          status: :satisfied,
          matched_package_id: field_get(satisfied, :id, nil),
          matched_version: ver,
          matched_settings_schema: if(is_map(settings_schema), do: settings_schema, else: %{}),
          review_path: nil,
          message:
            "Enabled verified dashboard package #{dep.dashboard_id}@#{ver} satisfies #{dep.version_constraint}"
        })

      not is_nil(approval_needed) ->
        ver = pkg_version(approval_needed)

        Map.merge(base, %{
          status: :staged_approval_required,
          matched_package_id: field_get(approval_needed, :id, nil),
          matched_version: ver,
          matched_settings_schema: nil,
          review_path: @dashboard_packages_review_path,
          message:
            "Dashboard package #{dep.dashboard_id}@#{ver} requires administrator verification/approval at #{@dashboard_packages_review_path}"
        })

      not is_nil(disabled_verified) ->
        ver = pkg_version(disabled_verified)
        pkg_id = field_get(disabled_verified, :id, nil)

        Map.merge(base, %{
          status: :disabled_approval_required,
          matched_package_id: pkg_id,
          matched_version: ver,
          matched_settings_schema: nil,
          review_path: @dashboard_packages_review_path,
          message:
            "Dashboard package #{dep.dashboard_id}@#{ver} is disabled and requires administrator review/re-enablement at #{@dashboard_packages_review_path}"
        })

      not is_nil(conflict_pkg) ->
        ver = pkg_version(conflict_pkg)
        pkg_id = field_get(conflict_pkg, :id, nil)

        Map.merge(base, %{
          status: :conflict,
          matched_package_id: pkg_id,
          matched_version: ver,
          matched_settings_schema: nil,
          review_path: @dashboard_packages_review_path,
          message:
            "Dashboard package #{dep.dashboard_id}@#{ver} is already published with different renderer bytes or manifest than the bundled artifact; review at #{@dashboard_packages_review_path}"
        })

      true ->
        Map.merge(base, %{
          status: :missing,
          matched_package_id: nil,
          matched_version: nil,
          matched_settings_schema: nil,
          review_path: @dashboard_packages_review_path,
          message:
            "No enabled verified dashboard package #{dep.dashboard_id} matching #{dep.version_constraint}; stage and approve it at #{@dashboard_packages_review_path}"
        })
    end
  end

  defp bundle_identity_matches?(pkg, dep) do
    expected_hash = normalize_sha(dep.expected_content_hash)
    expected_manifest = dep.expected_manifest
    expected_manifest_sha = normalize_sha(dep.expected_manifest_sha256)

    has_expected_hash? = is_binary(expected_hash)
    has_expected_manifest? = is_map(expected_manifest) or is_binary(expected_manifest_sha)

    if has_expected_hash? and has_expected_manifest? do
      hash_match? = normalize_sha(field_get(pkg, :content_hash, nil)) == expected_hash
      manifest_match? = pkg_manifest_matches?(pkg, expected_manifest, expected_manifest_sha)
      hash_match? and manifest_match?
    else
      false
    end
  end

  defp pkg_manifest_matches?(pkg, expected_manifest, expected_manifest_sha) do
    pkg_manifest = field_get(pkg, :manifest, nil)
    pkg_manifest_sha = normalize_sha(field_get(pkg, :manifest_sha256, nil))

    cond do
      is_map(pkg_manifest) and is_map(expected_manifest) ->
        DashboardPackageImport.same_manifest?(pkg_manifest, expected_manifest)

      is_map(pkg_manifest) and is_binary(expected_manifest_sha) ->
        case DashboardManifest.from_map(pkg_manifest) do
          {:ok, parsed} ->
            {:ok, attrs} = DashboardPackageImport.attrs_from_manifest(parsed)

            attrs.manifest
            |> Map.delete("source")
            |> CanonicalJSON.sha256() == expected_manifest_sha

          {:error, _} ->
            false
        end

      is_binary(pkg_manifest_sha) and is_binary(expected_manifest_sha) ->
        pkg_manifest_sha == expected_manifest_sha

      true ->
        false
    end
  end

  defp normalize_sha(val) when is_binary(val) do
    trimmed = val |> String.trim() |> String.downcase()
    if trimmed == "", do: nil, else: trimmed
  end

  defp normalize_sha(_other), do: nil

  defp load_dashboard_packages(dashboard_id, opts) do
    case Keyword.get(opts, :dashboard_packages_loader) do
      loader when is_function(loader, 1) ->
        List.wrap(loader.(dashboard_id))

      _ ->
        if is_pid(Process.whereis(ServiceRadar.Repo)) do
          actor = Keyword.get(opts, :actor) || SystemActor.system(:catalog_dependency_checker)

          DashboardPackage
          |> Ash.Query.for_read(:by_dashboard_id, %{dashboard_id: dashboard_id}, actor: actor)
          |> Ash.read(actor: actor)
          |> case do
            {:ok, rows} -> rows
            _ -> []
          end
        else
          []
        end
    end
  end

  defp normalize_dashboard_status(pkg) do
    case field_get(pkg, :status, nil) do
      s when s in [:enabled, "enabled"] -> :enabled
      s when s in [:staged, "staged"] -> :staged
      s when s in [:disabled, "disabled"] -> :disabled
      s when s in [:revoked, "revoked"] -> :revoked
      _ -> :unknown
    end
  end

  defp verification_status(pkg) do
    case field_get(pkg, :verification_status, nil) do
      v when is_binary(v) -> String.downcase(v)
      _ -> nil
    end
  end

  defp field_get(map, atom_key, default) when is_map(map) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp evaluate_dependency(dep, opts) when is_map(dep) do
    pkg_id =
      to_string(
        Map.get(dep, "package_id") || Map.get(dep, :package_id) ||
          Map.get(dep, "plugin_id") || Map.get(dep, :plugin_id) || ""
      )

    constraint =
      to_string(
        Map.get(dep, "version_constraint") || Map.get(dep, :version_constraint) || ">= 0.0.0"
      )

    required? = Map.get(dep, "required", Map.get(dep, :required, true)) != false
    packages = load_packages(pkg_id, opts)

    matching =
      packages
      |> Enum.filter(&version_matches?(&1, constraint))
      |> sort_versions_desc()

    approved = Enum.find(matching, &(normalize_status(&1) == :approved))
    staged = Enum.find(matching, &(normalize_status(&1) == :staged))

    cond do
      not is_nil(approved) ->
        ver = pkg_version(approved)

        %{
          package_id: pkg_id,
          version_constraint: constraint,
          required: required?,
          status: :satisfied,
          matched_version: ver,
          review_path: nil,
          message: "Approved Wasm plugin #{pkg_id}@#{ver} satisfies #{constraint}"
        }

      not is_nil(staged) ->
        ver = pkg_version(staged)

        %{
          package_id: pkg_id,
          version_constraint: constraint,
          required: required?,
          status: :staged_approval_required,
          matched_version: ver,
          review_path: @plugins_review_path,
          message:
            "Plugin #{pkg_id}@#{ver} is staged and requires administrator capability approval at #{@plugins_review_path}"
        }

      true ->
        %{
          package_id: pkg_id,
          version_constraint: constraint,
          required: required?,
          status: :missing,
          matched_version: nil,
          review_path: @plugins_review_path,
          message:
            "No approved Wasm plugin package #{pkg_id} matching #{constraint}; stage and approve it at #{@plugins_review_path}"
        }
    end
  end

  defp load_packages(pkg_id, opts) do
    case Keyword.get(opts, :plugin_packages_loader) do
      loader when is_function(loader, 1) ->
        List.wrap(loader.(pkg_id))

      _ ->
        if is_pid(Process.whereis(ServiceRadar.Repo)) do
          actor = Keyword.get(opts, :actor) || SystemActor.system(:catalog_dependency_checker)

          PluginPackage
          |> Ash.Query.for_read(:by_plugin_id, %{plugin_id: pkg_id}, actor: actor)
          |> Ash.read(actor: actor)
          |> case do
            {:ok, rows} -> rows
            _ -> []
          end
        else
          []
        end
    end
  end

  defp version_matches?(pkg, constraint) do
    ver = pkg_version(pkg)

    with {:ok, parsed_ver} <- Version.parse(ver),
         {:ok, req} <- Version.parse_requirement(constraint) do
      Version.match?(parsed_ver, req)
    else
      _ -> false
    end
  end

  defp sort_versions_desc(pkgs) do
    Enum.sort(pkgs, fn a, b ->
      case {Version.parse(pkg_version(a)), Version.parse(pkg_version(b))} do
        {{:ok, va}, {:ok, vb}} -> Version.compare(va, vb) in [:gt, :eq]
        _ -> pkg_version(a) >= pkg_version(b)
      end
    end)
  end

  defp pkg_version(pkg) do
    to_string(Map.get(pkg, :version) || Map.get(pkg, "version") || "")
  end

  defp normalize_status(pkg) do
    case Map.get(pkg, :status) || Map.get(pkg, "status") do
      s when s in [:approved, "approved"] -> :approved
      s when s in [:staged, "staged"] -> :staged
      s when s in [:denied, "denied"] -> :denied
      s when s in [:revoked, "revoked"] -> :revoked
      _ -> :unknown
    end
  end
end
