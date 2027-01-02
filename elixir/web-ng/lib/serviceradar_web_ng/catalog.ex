defmodule ServiceRadarWebNG.Catalog do
  @moduledoc """
  Web-facing context operations for Solution Packs, Signed Release Catalogs, and
  Two-Way Private GitOps Synchronization (`4.1`-`4.5`).

  Wraps `ServiceRadar.Catalog`, `Reconciler`, `DependencyChecker`, `PackArchive`,
  `PackExporter`, `ReleaseCatalogClient`, `GitOpsTreeClient`, and
  `CatalogSyncWorker` with authenticated `ServiceRadarWebNG.Accounts.Scope`
  propagation and JSON-ready map serialization.
  """

  use Boundary,
    top_level?: true,
    deps: [ServiceRadar, ServiceRadarWebNG, ServiceRadarWebNG.Dashboards],
    exports: :all

  alias ServiceRadar.Catalog, as: CoreCatalog
  alias ServiceRadar.Catalog.CatalogRepository
  alias ServiceRadar.Catalog.CatalogSyncWorker
  alias ServiceRadar.Catalog.GitOpsTreeClient
  alias ServiceRadar.Catalog.InstalledSolutionPack
  alias ServiceRadar.Catalog.PackArchive
  alias ServiceRadar.Catalog.PackExporter
  alias ServiceRadar.Catalog.PackManifest
  alias ServiceRadar.Catalog.ReleaseCatalogClient
  alias ServiceRadar.Catalog.SvgSanitizer
  alias ServiceRadar.DeclarativeChecks.CanonicalJSON
  alias ServiceRadar.Events.AuditWriter
  alias ServiceRadar.Identity.RBAC, as: CoreRBAC
  alias ServiceRadarWebNG.Dashboards.Packages, as: DashboardPackages
  alias ServiceRadarWebNG.DeclarativeChecks

  require Logger

  @public_developer_portal_url "https://developer.serviceradar.cloud/packs"
  @install_permission "catalog.packs.install"
  @publish_dashboard_permission "dashboards.packages.publish"

  @categories [
    "Storage & NVR",
    "Network & WAN",
    "Synthetic HTTP",
    "Security & Posture",
    "Infrastructure"
  ]

  @spec categories() :: [String.t()]
  def categories, do: @categories

  @spec developer_portal_url() :: String.t()
  def developer_portal_url, do: @public_developer_portal_url

  @doc """
  Lists all Solution Packs available to the gallery, merging shipped offline
  built-in packs, installed packs, and remote catalog repository sync summaries.
  """
  @spec list_packs(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_packs(opts \\ []) when is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, builtins} <- CoreCatalog.list_builtin_packs(),
         {:ok, installed} <- safe_list_installed(c_opts),
         {:ok, repos} <- safe_list_repositories(c_opts) do
      installed_by_id = Map.new(installed, &{&1.pack_id, &1})
      repo_updates = extract_repo_updates(repos)

      builtin_cards =
        Enum.map(builtins, fn validated ->
          pack_id = validated.manifest["id"]
          inst = Map.get(installed_by_id, pack_id)
          remote_update = Map.get(repo_updates, pack_id)
          serialize_validated_pack(validated, inst, remote_update, source_type: "builtin")
        end)

      builtin_ids = MapSet.new(builtin_cards, & &1["id"])

      extra_installed_cards =
        installed
        |> Enum.reject(&MapSet.member?(builtin_ids, &1.pack_id))
        |> Enum.map(fn inst ->
          remote_update = Map.get(repo_updates, inst.pack_id)
          serialize_installed_only_pack(inst, remote_update)
        end)

      packs =
        Enum.sort_by(builtin_cards ++ extra_installed_cards, fn p ->
          {not p["installed"], String.downcase(p["name"] || "")}
        end)

      {:ok, packs}
    end
  end

  @doc """
  Fetches a single Solution Pack by `pack_id` or `slug`, including its full
  manifest, sanitized README, assets, check documents, rules, dashboards, and
  installed state if present.
  """
  @spec get_pack(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found | term()}
  def get_pack(id_or_slug, opts \\ []) when is_binary(id_or_slug) and is_list(opts) do
    c_opts = core_opts(opts)
    installed = safe_get_installed(id_or_slug, c_opts)

    case CoreCatalog.get_builtin_pack(id_or_slug) do
      {:ok, validated} ->
        {:ok, serialize_validated_pack(validated, installed, nil, source_type: "builtin", detail?: true)}

      {:error, :not_found} ->
        case installed do
          %InstalledSolutionPack{} = inst ->
            {:ok, serialize_installed_only_pack(inst, nil, detail?: true)}

          nil ->
            {:error, :not_found}
        end

      {:error, _reason} = error ->
        error
    end
  end

  @doc """
  Lists `InstalledSolutionPack` records serialized for UI/API consumption.
  """
  @spec list_installed_packs(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_installed_packs(opts \\ []) when is_list(opts) do
    case CoreCatalog.list_installed_packs(core_opts(opts)) do
      {:ok, packs} -> {:ok, Enum.map(packs, &serialize_installed_record/1)}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Validates a `.srpack`/`.zip` binary or file map via `ServiceRadar.Catalog.validate_pack/2`.
  """
  @spec validate_pack(binary() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def validate_pack(pack_or_bytes, opts \\ []) do
    CoreCatalog.validate_pack(pack_or_bytes, Keyword.put_new(core_opts(opts), :skip_srql_nif?, true))
  end

  @doc """
  Checks Wasm `plugin_dependencies` and SDK `dashboard_package_dependencies` /
  bundled `resources.dashboard_packages` readiness via
  `ServiceRadar.Catalog.check_dependencies/2`.
  """
  @spec check_dependencies(map() | [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def check_dependencies(manifest_or_deps, opts \\ []) do
    CoreCatalog.check_dependencies(manifest_or_deps, core_opts(opts))
  end

  @doc """
  Stages bundled SDK dashboard packages declared in a Solution Pack's
  `resources.dashboard_packages` into `platform.dashboard_packages` and NATS
  JetStream Object Store.

  Strictly enforces BOTH `"catalog.packs.install"` and
  `"dashboards.packages.publish"`, executes Object Store writes outside any DB
  transaction, NEVER enables a route (`enable_route: false`), emits a redacted
  OCSF audit event, and returns the refreshed dependency report.
  """
  @spec stage_dashboard_packages(String.t() | map() | binary(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def stage_dashboard_packages(slug_or_pack, opts \\ []) when is_list(opts) do
    scope = Keyword.get(opts, :scope)
    publisher = Keyword.get(opts, :package_publisher, &DashboardPackages.publish/3)
    audit_writer = Keyword.get(opts, :audit_writer, AuditWriter)
    expected_slug = Keyword.get(opts, :expected_slug)
    dep_opts = Keyword.drop(opts, [:package_publisher, :audit_writer, :expected_slug])

    c_opts =
      dep_opts
      |> core_opts()
      |> Keyword.put_new(:skip_srql_nif?, true)

    with :ok <- authorize_stage_dashboard_packages(scope),
         {:ok, pack_input} <- resolve_pack_input(slug_or_pack, c_opts),
         {:ok, validated} <- CoreCatalog.validate_pack(pack_input, c_opts),
         :ok <- verify_expected_pack_slug(validated.manifest, expected_slug) do
      case stage_bundled_dashboard_entries(validated, scope, publisher) do
        {:ok, staged} ->
          :ok =
            emit_stage_audit_event(
              audit_writer,
              scope,
              validated.manifest,
              Enum.filter(staged, &audited_stage_mutation?/1)
            )

          check_opts = Keyword.put(dep_opts, :bundled_dashboard_packages, validated.dashboard_packages)

          with {:ok, dep_report} <- check_dependencies(validated.manifest, check_opts) do
            {:ok,
             %{
               pack_id: validated.manifest["id"],
               pack_version: validated.manifest["version"],
               staged: staged,
               dependency_report: dep_report
             }}
          end

        {:error, reason, partial_staged} ->
          :ok =
            emit_stage_audit_event(
              audit_writer,
              scope,
              validated.manifest,
              Enum.filter(partial_staged, &audited_stage_mutation?/1)
            )

          {:error, reason}
      end
    end
  end

  @doc """
  Computes a dry-run installation or upgrade preview for a pack slug, file map,
  validated pack, or `.srpack` binary.
  """
  @spec preview_install(String.t() | map() | binary(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def preview_install(pack_ref, params \\ %{}, opts \\ []) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)

    with {:ok, pack_input} <- resolve_pack_input(pack_ref, c_opts) do
      CoreCatalog.preview_install(pack_input, params, c_opts)
    end
  end

  @doc """
  Atomically installs or upgrades a Solution Pack via `ServiceRadar.Catalog.Reconciler`.
  """
  @spec install_pack(String.t() | map() | binary(), map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def install_pack(pack_ref, params \\ %{}, opts \\ []) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)

    with {:ok, pack_input} <- resolve_pack_input(pack_ref, c_opts),
         {:ok, result} <- CoreCatalog.install_pack(pack_input, params, c_opts) do
      case result do
        %{installed_pack: %InstalledSolutionPack{} = installed} ->
          {:ok, %{result | installed_pack: serialize_installed_record(installed)}}

        _ ->
          {:ok, result}
      end
    end
  end

  @doc """
  Exports a built-in or installed pack by `id_or_slug` as `:srpack` (`tar.zst` bytes)
  or `:json` (pretty-printed canonical bundle JSON).
  """
  @spec export_pack(String.t(), :srpack | :json, keyword()) ::
          {:ok, binary(), String.t()} | {:error, term()}
  def export_pack(id_or_slug, format \\ :srpack, opts \\ [])
      when is_binary(id_or_slug) and format in [:srpack, :json] and is_list(opts) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)

    with {:ok, validated} <- resolve_validated_pack(id_or_slug, c_opts) do
      slug = validated.manifest["slug"] || id_or_slug

      case format do
        :srpack ->
          with {:ok, archive_bytes} <- PackArchive.build(validated.files, c_opts) do
            {:ok, archive_bytes, "#{slug}.srpack"}
          end

        :json ->
          bundle = %{
            "pack_format_version" => 1,
            "manifest" => validated.manifest,
            "files" => validated.files
          }

          {:ok, CanonicalJSON.encode_pretty(bundle), "#{slug}.srpack.json"}
      end
    end
  end

  @doc """
  Exports a custom pack specification (live checks, rules, dashboards) into a
  secret-free `.srpack` archive or file tree JSON via `ServiceRadar.Catalog`.
  """
  @spec export_custom_pack(map(), :srpack | :json, keyword()) ::
          {:ok, binary(), String.t()} | {:error, term()}
  def export_custom_pack(spec, format \\ :srpack, opts \\ [])
      when is_map(spec) and format in [:srpack, :json] and is_list(opts) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)
    slug = Map.get(spec, "slug") || Map.get(spec, :slug) || "custom-pack"

    case format do
      :srpack ->
        with {:ok, bytes} <- CoreCatalog.export_pack_archive(spec, c_opts) do
          {:ok, bytes, "#{slug}.srpack"}
        end

      :json ->
        with {:ok, file_map} <- CoreCatalog.export_pack_tree(spec, c_opts) do
          {:ok, CanonicalJSON.encode_pretty(%{"pack_format_version" => 1, "files" => file_map}), "#{slug}.srpack.json"}
        end
    end
  end

  @doc """
  Lists configured `CatalogRepository` rows serialized for UI/API.
  """
  @spec list_repositories(keyword()) :: {:ok, [map()]} | {:error, term()}
  def list_repositories(opts \\ []) when is_list(opts) do
    case CoreCatalog.list_repositories(core_opts(opts)) do
      {:ok, repos} -> {:ok, Enum.map(repos, &serialize_repository/1)}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Fetches a single `CatalogRepository` by ID.
  """
  @spec get_repository(String.t(), keyword()) :: {:ok, map()} | {:error, :not_found | term()}
  def get_repository(id, opts \\ []) when is_binary(id) and is_list(opts) do
    case CoreCatalog.get_repository(id, core_opts(opts)) do
      {:ok, repo} -> {:ok, serialize_repository(repo)}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Creates a `CatalogRepository` (`:release_catalog` or `:gitops_tree`).
  """
  @spec create_repository(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_repository(attrs, opts \\ []) when is_map(attrs) and is_list(opts) do
    case CoreCatalog.create_repository(normalize_repo_attrs(attrs), core_opts(opts)) do
      {:ok, repo} -> {:ok, serialize_repository(repo)}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Updates a non-built-in `CatalogRepository`.
  """
  @spec update_repository(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def update_repository(id, attrs, opts \\ []) when is_binary(id) and is_map(attrs) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(id, c_opts),
         {:ok, updated} <- CoreCatalog.update_repository(repo, normalize_repo_attrs(attrs), c_opts) do
      {:ok, serialize_repository(updated)}
    end
  end

  @doc """
  Enables or disables a `CatalogRepository` (including the seeded built-in row).
  """
  @spec set_repository_enabled(String.t(), boolean(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def set_repository_enabled(id, enabled?, opts \\ []) when is_binary(id) and is_boolean(enabled?) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(id, c_opts) do
      result =
        if enabled? do
          CoreCatalog.enable_repository(repo, c_opts)
        else
          CoreCatalog.disable_repository(repo, c_opts)
        end

      case result do
        {:ok, updated} -> {:ok, serialize_repository(updated)}
        {:error, _reason} = error -> error
      end
    end
  end

  @doc """
  Deletes a non-built-in `CatalogRepository`.
  """
  @spec delete_repository(String.t(), keyword()) :: :ok | {:error, term()}
  def delete_repository(id, opts \\ []) when is_binary(id) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(id, c_opts) do
      CoreCatalog.delete_repository(repo, c_opts)
    end
  end

  @doc """
  Tests connectivity to a `CatalogRepository` without mutating CNPG.
  """
  @spec test_repository(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def test_repository(id, opts \\ []) when is_binary(id) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(id, c_opts) do
      case repo.mode do
        :release_catalog ->
          with {:ok, index_data} <- ReleaseCatalogClient.fetch_index(repo, c_opts) do
            {:ok,
             %{
               "mode" => "release_catalog",
               "release_tag" => index_data.release_tag,
               "pack_count" => length(index_data.entries),
               "index_url" => index_data.index_url
             }}
          end

        :gitops_tree ->
          with {:ok, listing} <- GitOpsTreeClient.list_remote_packs(repo, c_opts) do
            {:ok,
             %{
               "mode" => "gitops_tree",
               "branch" => repo.branch,
               "commit_sha" => listing.commit_sha,
               "pack_count" => length(listing.packs),
               "packs" => listing.packs
             }}
          end
      end
    end
  end

  @doc """
  Triggers an immediate isolated sync of a single `CatalogRepository`.
  """
  @spec sync_repository(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def sync_repository(id, opts \\ []) when is_binary(id) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(id, c_opts),
         {:ok, installed} <- safe_list_installed(c_opts) do
      installed_by_id = Map.new(installed, &{&1.pack_id, &1})

      case CatalogSyncWorker.sync_one_isolated(repo, installed_by_id, c_opts) do
        %{status: :ok, summary: summary} -> {:ok, summary}
        %{status: :error, error: err} -> {:error, err}
      end
    end
  end

  @doc """
  Pushes a Solution Pack (or export spec) to a `:gitops_tree` `CatalogRepository`.
  """
  @spec push_to_gitops(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def push_to_gitops(repo_id, pack_or_spec, opts \\ [])
      when is_binary(repo_id) and is_map(pack_or_spec) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(repo_id, c_opts) do
      CoreCatalog.push_to_gitops(repo, pack_or_spec, c_opts)
    end
  end

  @doc """
  Lists remote Solution Packs on a `:gitops_tree` repository branch.
  """
  @spec list_gitops_remote_packs(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list_gitops_remote_packs(repo_id, opts \\ []) when is_binary(repo_id) and is_list(opts) do
    c_opts = core_opts(opts)

    with {:ok, repo} <- CoreCatalog.get_repository(repo_id, c_opts) do
      GitOpsTreeClient.list_remote_packs(repo, c_opts)
    end
  end

  @doc """
  Previews or applies a GitOps pull promotion (`dev -> staging -> prod`) from a
  `:gitops_tree` repository.
  """
  @spec pull_from_gitops(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def pull_from_gitops(repo_id, slug, opts \\ []) when is_binary(repo_id) and is_binary(slug) and is_list(opts) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)
    dry_run? = Keyword.get(opts, :dry_run, true) == true

    with {:ok, repo} <- CoreCatalog.get_repository(repo_id, c_opts) do
      if dry_run? do
        GitOpsTreeClient.preview_pull(repo, slug, c_opts)
      else
        GitOpsTreeClient.apply_pull(repo, slug, c_opts)
      end
    end
  end

  @doc """
  Lists reusable `NetworkCredentialSecret` and `NetworkCredentialRule` options
  for binding `credential_slots` and repository PAT credentials.
  """
  @spec list_credential_options(keyword()) :: %{secrets: [map()], rules: [map()]}
  def list_credential_options(opts \\ []) when is_list(opts) do
    DeclarativeChecks.list_credential_options(opts)
  end

  @doc """
  Lists exportable checks, alert rules, and authored dashboards for the
  Export / Push to GitOps flow.
  """
  @spec list_exportable_resources(keyword()) :: map()
  def list_exportable_resources(opts \\ []) when is_list(opts) do
    checks =
      case DeclarativeChecks.list_checks(opts) do
        {:ok, list} -> list
        _ -> []
      end

    %{
      "checks" => checks,
      "rules" => [],
      "dashboards" => []
    }
  end

  @doc """
  Builds a secret-free export spec map from a built-in/installed pack or
  selected resources for `PackExporter` / `GitOpsTreeClient.push_pack/3`.
  """
  @spec build_push_payload(String.t() | nil, map(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def build_push_payload(pack_slug, spec_overrides, opts \\ []) when is_map(spec_overrides) do
    c_opts = Keyword.put_new(core_opts(opts), :skip_srql_nif?, true)

    cond do
      is_binary(pack_slug) and String.trim(pack_slug) != "" ->
        with {:ok, validated} <- resolve_validated_pack(pack_slug, c_opts) do
          {:ok, validated.files}
        end

      is_map(spec_overrides["files"]) and map_size(spec_overrides["files"]) > 0 ->
        {:ok, spec_overrides["files"]}

      true ->
        PackExporter.export_tree(spec_overrides, c_opts)
    end
  end

  ## Private helpers

  defp core_opts(opts) do
    Enum.reject(opts, fn {_k, v} -> is_nil(v) end)
  end

  defp safe_list_installed(c_opts) do
    if is_pid(Process.whereis(ServiceRadar.Repo)) do
      case CoreCatalog.list_installed_packs(c_opts) do
        {:ok, list} -> {:ok, list}
        {:error, _} -> {:ok, []}
      end
    else
      {:ok, []}
    end
  end

  defp safe_get_installed(id_or_slug, c_opts) do
    if is_pid(Process.whereis(ServiceRadar.Repo)) do
      case CoreCatalog.get_installed_pack(id_or_slug, c_opts) do
        {:ok, inst} -> inst
        _ -> nil
      end
    end
  end

  defp safe_list_repositories(c_opts) do
    if is_pid(Process.whereis(ServiceRadar.Repo)) do
      case CoreCatalog.list_repositories(c_opts) do
        {:ok, list} -> {:ok, list}
        {:error, _} -> {:ok, []}
      end
    else
      {:ok, []}
    end
  end

  defp extract_repo_updates(repos) do
    Enum.reduce(repos, %{}, fn repo, acc ->
      updates =
        repo.last_sync_summary
        |> Map.get("updates_available", [])
        |> List.wrap()

      Enum.reduce(updates, acc, fn item, inner ->
        pack_id = item["pack_id"]
        avail = item["available_version"]

        if is_binary(pack_id) and is_binary(avail) do
          Map.put(inner, pack_id, %{
            "available_version" => avail,
            "repository_id" => to_string(repo.id),
            "repository_name" => repo.name
          })
        else
          inner
        end
      end)
    end)
  end

  defp serialize_validated_pack(validated, installed, remote_update, opts) do
    manifest = validated.manifest
    resources = manifest["resources"] || %{}
    checks = List.wrap(resources["checks"])
    rules = List.wrap(resources["rules"])
    dashboards = List.wrap(resources["dashboards"])
    dashboard_packages = List.wrap(resources["dashboard_packages"])
    detail? = Keyword.get(opts, :detail?, false)
    source_type = Keyword.get(opts, :source_type, "builtin")

    sanitized_icon =
      case SvgSanitizer.sanitize_icon(manifest["icon"]) do
        {:ok, uri} -> uri
        _ -> nil
      end

    installed_version = installed && installed.pack_version
    available_version = (remote_update && remote_update["available_version"]) || manifest["version"]

    update_available? =
      not is_nil(installed_version) and newer_semver?(available_version, installed_version)

    base = %{
      "id" => manifest["id"],
      "slug" => manifest["slug"],
      "name" => manifest["name"],
      "version" => manifest["version"],
      "author" => manifest["author"],
      "license" => manifest["license"],
      "description" => manifest["description"],
      "min_serviceradar_version" => manifest["min_serviceradar_version"],
      "categories" => List.wrap(manifest["categories"]),
      "icon" => sanitized_icon,
      "source_type" => if(installed, do: to_string(installed.source_type), else: source_type),
      "installed" => not is_nil(installed),
      "installed_version" => installed_version,
      "available_version" => available_version,
      "update_available" => update_available?,
      "counts" => %{
        "checks" => length(checks),
        "rules" => length(rules),
        "dashboards" => length(dashboards),
        "dashboard_packages" => length(dashboard_packages)
      },
      "config" => List.wrap(manifest["config"]),
      "credential_slots" => List.wrap(manifest["credential_slots"]),
      "plugin_dependencies" => List.wrap(manifest["plugin_dependencies"]),
      "dashboard_package_dependencies" => List.wrap(manifest["dashboard_package_dependencies"]),
      "bundled_dashboard_packages" =>
        summarize_bundled_dashboard_packages(
          dashboard_packages,
          Map.get(validated, :dashboard_packages, [])
        )
    }

    if detail? do
      readme =
        case SvgSanitizer.sanitize_markdown(Map.get(validated.files, "README.md", "")) do
          {:ok, clean} -> clean
          _ -> ""
        end

      svg_assets =
        validated.files
        |> Enum.filter(fn {path, _} ->
          String.starts_with?(path, "assets/") and String.ends_with?(path, ".svg")
        end)
        |> Enum.sort_by(&elem(&1, 0))
        |> Enum.flat_map(fn {path, content} ->
          case SvgSanitizer.sanitize_icon(content) do
            {:ok, data_uri} -> [%{"path" => path, "data_uri" => data_uri}]
            _ -> []
          end
        end)

      Map.merge(base, %{
        "manifest" => manifest,
        "readme" => readme,
        "assets" => svg_assets,
        "checks" =>
          Enum.map(
            validated.checks,
            &%{
              "slug" => &1.entry["slug"],
              "file" => &1.entry["file"],
              "document" => &1.raw
            }
          ),
        "rules" =>
          Enum.map(
            validated.rules,
            &%{
              "name" => &1.entry["name"],
              "kind" => &1.entry["kind"],
              "install_state" => &1.entry["install_state"] || "enabled",
              "file" => &1.entry["file"],
              "document" => &1.raw
            }
          ),
        "dashboards" =>
          Enum.map(
            validated.dashboards,
            &%{
              "slug" => &1.entry["slug"],
              "file" => &1.entry["file"],
              "document" => &1.raw
            }
          ),
        "installed_record" => installed && serialize_installed_record(installed)
      })
    else
      base
    end
  end

  defp serialize_installed_only_pack(%InstalledSolutionPack{} = inst, remote_update, opts \\ []) do
    manifest = inst.manifest_snapshot || %{}
    resources = manifest["resources"] || %{}
    detail? = Keyword.get(opts, :detail?, false)
    available_version = (remote_update && remote_update["available_version"]) || inst.pack_version

    sanitized_icon =
      case SvgSanitizer.sanitize_icon(inst.icon || manifest["icon"]) do
        {:ok, uri} -> uri
        _ -> nil
      end

    dashboard_packages = List.wrap(resources["dashboard_packages"])

    base = %{
      "id" => inst.pack_id,
      "slug" => inst.slug,
      "name" => inst.name,
      "version" => inst.pack_version,
      "author" => manifest["author"] || "Custom",
      "license" => manifest["license"],
      "description" => inst.description || manifest["description"],
      "min_serviceradar_version" => manifest["min_serviceradar_version"],
      "categories" => List.wrap(inst.categories),
      "icon" => sanitized_icon,
      "source_type" => to_string(inst.source_type),
      "installed" => true,
      "installed_version" => inst.pack_version,
      "available_version" => available_version,
      "update_available" => newer_semver?(available_version, inst.pack_version),
      "counts" => %{
        "checks" => length(List.wrap(resources["checks"])),
        "rules" => length(List.wrap(resources["rules"])),
        "dashboards" => length(List.wrap(resources["dashboards"])),
        "dashboard_packages" => length(dashboard_packages)
      },
      "config" => List.wrap(manifest["config"]),
      "credential_slots" => List.wrap(manifest["credential_slots"]),
      "plugin_dependencies" => List.wrap(manifest["plugin_dependencies"]),
      "dashboard_package_dependencies" => List.wrap(manifest["dashboard_package_dependencies"]),
      "bundled_dashboard_packages" => summarize_bundled_dashboard_packages(dashboard_packages, [])
    }

    if detail? do
      Map.merge(base, %{
        "manifest" => manifest,
        "readme" => "",
        "assets" => [],
        "checks" => [],
        "rules" => [],
        "dashboards" => [],
        "installed_record" => serialize_installed_record(inst)
      })
    else
      base
    end
  end

  defp serialize_installed_record(%InstalledSolutionPack{} = inst) do
    %{
      "id" => to_string(inst.id),
      "pack_id" => inst.pack_id,
      "slug" => inst.slug,
      "name" => inst.name,
      "pack_version" => inst.pack_version,
      "source_type" => to_string(inst.source_type),
      "catalog_repository_id" => inst.catalog_repository_id && to_string(inst.catalog_repository_id),
      "source_commit_sha" => inst.source_commit_sha,
      "source_release_tag" => inst.source_release_tag,
      "source_branch" => inst.source_branch,
      "source_pr_url" => inst.source_pr_url,
      "config_values" => inst.config_values || %{},
      "resource_manifest" => inst.resource_manifest || %{},
      "installed_at" => inst.installed_at,
      "upgraded_at" => inst.upgraded_at,
      "last_synced_at" => inst.last_synced_at
    }
  end

  defp serialize_repository(%CatalogRepository{} = repo) do
    %{
      "id" => to_string(repo.id),
      "name" => repo.name,
      "mode" => to_string(repo.mode),
      "provider_type" => to_string(repo.provider_type),
      "repo_url" => repo.repo_url,
      "branch" => repo.branch,
      "base_path" => repo.base_path,
      "push_strategy" => to_string(repo.push_strategy),
      "index_asset_name" => repo.index_asset_name,
      "signing_key_id" => repo.signing_key_id,
      "signing_public_key" => repo.signing_public_key,
      "credential_secret_id" => repo.credential_secret_id && to_string(repo.credential_secret_id),
      "builtin" => repo.builtin,
      "is_default" => repo.is_default,
      "enabled" => repo.enabled,
      "auto_reconcile" => repo.auto_reconcile,
      "last_sync_at" => repo.last_sync_at,
      "last_sync_error" => repo.last_sync_error,
      "last_sync_summary" => repo.last_sync_summary || %{}
    }
  end

  defp normalize_repo_attrs(attrs) when is_map(attrs) do
    Enum.reduce(attrs, %{}, fn {k, v}, acc ->
      key = if is_atom(k), do: Atom.to_string(k), else: to_string(k)

      case key do
        "mode" -> Map.put(acc, :mode, normalize_atom(v, ~w(release_catalog gitops_tree)))
        "provider_type" -> Map.put(acc, :provider_type, normalize_atom(v, ~w(github gitlab gitea portal)))
        "push_strategy" -> Map.put(acc, :push_strategy, normalize_atom(v, ~w(pull_request direct_commit)))
        "enabled" -> Map.put(acc, :enabled, truthy?(v))
        "auto_reconcile" -> Map.put(acc, :auto_reconcile, truthy?(v))
        "credential_secret_id" -> Map.put(acc, :credential_secret_id, blank_to_nil(v))
        "signing_key_id" -> Map.put(acc, :signing_key_id, blank_to_nil(v))
        "signing_public_key" -> Map.put(acc, :signing_public_key, blank_to_nil(v))
        "name" -> Map.put(acc, :name, v)
        "repo_url" -> Map.put(acc, :repo_url, v)
        "branch" -> Map.put(acc, :branch, v)
        "base_path" -> Map.put(acc, :base_path, v)
        "index_asset_name" -> Map.put(acc, :index_asset_name, v)
        _ -> acc
      end
    end)
  end

  defp normalize_atom(v, _allowed) when is_atom(v), do: v

  defp normalize_atom(v, allowed) when is_binary(v) do
    trimmed = String.trim(v)
    if trimmed in allowed, do: String.to_existing_atom(trimmed), else: trimmed
  end

  defp normalize_atom(v, _allowed), do: v

  defp truthy?(v), do: v in [true, "true", "1", 1, "on"]

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(v), do: v

  defp resolve_pack_input(slug, _c_opts) when is_binary(slug) do
    if String.starts_with?(slug, <<0x28, 0xB5, 0x2F, 0xFD>>) or String.starts_with?(slug, "PK") do
      {:ok, slug}
    else
      case CoreCatalog.get_builtin_pack(slug) do
        {:ok, validated} -> {:ok, validated.files}
        {:error, _} = err -> err
      end
    end
  end

  defp resolve_pack_input(%{files: files}, _c_opts) when is_map(files), do: {:ok, files}
  defp resolve_pack_input(%{"files" => files}, _c_opts) when is_map(files), do: {:ok, files}
  defp resolve_pack_input(file_map, _c_opts) when is_map(file_map), do: {:ok, file_map}

  defp resolve_validated_pack(id_or_slug, c_opts) do
    case CoreCatalog.get_builtin_pack(id_or_slug) do
      {:ok, validated} ->
        {:ok, validated}

      {:error, :not_found} ->
        case safe_get_installed(id_or_slug, c_opts) do
          %InstalledSolutionPack{manifest_snapshot: snapshot} when is_map(snapshot) ->
            PackManifest.validate_pack_tree(%{"manifest.json" => Jason.encode!(snapshot)}, c_opts)

          _ ->
            {:error, :not_found}
        end

      err ->
        err
    end
  end

  defp newer_semver?(candidate, current) when is_binary(candidate) and is_binary(current) do
    with {:ok, v1} <- Version.parse(candidate),
         {:ok, v2} <- Version.parse(current) do
      Version.compare(v1, v2) == :gt
    else
      _ -> false
    end
  end

  defp newer_semver?(_, _), do: false

  defp authorize_stage_dashboard_packages(scope) do
    if scope_can?(scope, @install_permission) and scope_can?(scope, @publish_dashboard_permission) do
      :ok
    else
      {:error, :forbidden}
    end
  end

  defp scope_can?(%{permissions: %MapSet{} = permissions}, permission) when is_binary(permission) do
    CoreRBAC.Catalog.holds?(permissions, permission)
  end

  defp scope_can?(%{user: user}, permission) when not is_nil(user) and is_binary(permission) do
    CoreRBAC.has_permission?(user, permission)
  end

  defp scope_can?(_scope, _permission), do: false

  defp verify_expected_pack_slug(_manifest, nil), do: :ok
  defp verify_expected_pack_slug(_manifest, ""), do: :ok

  defp verify_expected_pack_slug(manifest, expected_slug) when is_binary(expected_slug) do
    if manifest["slug"] == expected_slug do
      :ok
    else
      {:error,
       {:pack_slug_mismatch,
        %{
          expected: expected_slug,
          actual_slug: manifest["slug"],
          actual_id: manifest["id"]
        }}}
    end
  end

  defp stage_bundled_dashboard_entries(%{dashboard_packages: []}, _scope, _publisher), do: {:ok, []}

  defp stage_bundled_dashboard_entries(validated, scope, publisher) do
    manifest = validated.manifest

    validated.dashboard_packages
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      manifest_bytes = Map.fetch!(validated.files, item.manifest_file)
      renderer_bytes = Map.fetch!(validated.files, item.renderer_file)

      publish_opts = [
        scope: scope,
        enable_route: false,
        report_partial_commit: true,
        source_type: :upload,
        source_metadata: %{
          "solution_pack" => %{
            "pack_id" => manifest["id"],
            "pack_version" => manifest["version"],
            "pack_slug" => manifest["slug"],
            "manifest_file" => item.manifest_file,
            "renderer_file" => item.renderer_file
          }
        }
      ]

      case publisher.(manifest_bytes, renderer_bytes, publish_opts) do
        {:ok, %{package: pkg, result: result} = publish_res} ->
          blob_repaired? = Map.get(publish_res, :blob_repaired, false) == true
          handle_published_package_outcome(pkg, result, blob_repaired?, acc)

        {:error, {:partial_commit, reason, pkg}} ->
          partial_entry =
            pkg
            |> build_stage_entry(:partial_write, false)
            |> Map.put(:outcome, "partial_write")

          {:halt, {:error, reason, Enum.reverse([partial_entry | acc])}}

        {:error, reason} ->
          {:halt, {:error, reason, Enum.reverse(acc)}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason, partial} -> {:error, reason, partial}
    end
  end

  defp build_stage_entry(pkg, result, blob_repaired?) do
    id = field_str(pkg, :id)
    status = normalize_pkg_status(field_get(pkg, :status, nil))
    verification = normalize_verification(field_get(pkg, :verification_status, nil))

    review_path =
      if is_binary(id) and id != "", do: "/settings/dashboards/packages/#{id}", else: "/settings/dashboards/packages"

    %{
      id: id,
      dashboard_id: field_get(pkg, :dashboard_id, nil),
      version: field_get(pkg, :version, nil),
      status: status,
      verification_status: verification,
      content_hash: field_get(pkg, :content_hash, nil),
      result: result,
      blob_repaired: blob_repaired?,
      outcome: "staged",
      review_path: review_path
    }
  end

  defp handle_published_package_outcome(pkg, result, blob_repaired?, acc) do
    entry = build_stage_entry(pkg, result, blob_repaired?)
    mutated? = result == :written or blob_repaired?

    cond do
      entry.status == :revoked ->
        audited = if mutated?, do: [entry | acc], else: acc

        {:halt,
         {:error,
          {:package_revoked,
           %{
             id: entry.id,
             dashboard_id: entry.dashboard_id,
             version: entry.version
           }}, Enum.reverse(audited)}}

      entry.verification_status != "verified" ->
        audited = if mutated?, do: [entry | acc], else: acc

        {:halt,
         {:error,
          {:verification_required,
           %{
             id: entry.id,
             dashboard_id: entry.dashboard_id,
             version: entry.version,
             status: entry.status,
             verification_status: entry.verification_status
           }}, Enum.reverse(audited)}}

      entry.status == :disabled ->
        disabled_entry = %{
          entry
          | result: :disabled_review_required,
            outcome: "disabled_review_required"
        }

        {:cont, {:ok, [disabled_entry | acc]}}

      entry.status == :enabled ->
        enabled_entry =
          if blob_repaired? do
            %{
              entry
              | result: :repaired,
                outcome: "repaired",
                review_path: nil
            }
          else
            %{
              entry
              | result: :already_enabled,
                outcome: "already_enabled",
                review_path: nil
            }
          end

        {:cont, {:ok, [enabled_entry | acc]}}

      blob_repaired? ->
        repaired_entry = %{
          entry
          | result: :repaired,
            outcome: "repaired"
        }

        {:cont, {:ok, [repaired_entry | acc]}}

      true ->
        {:cont, {:ok, [entry | acc]}}
    end
  end

  defp audited_stage_mutation?(item) when is_map(item) do
    Map.get(item, :result) in [:written, :repaired, :partial_write] or
      Map.get(item, :blob_repaired, false) == true
  end

  defp normalize_pkg_status(s) when s in [:enabled, "enabled"], do: :enabled
  defp normalize_pkg_status(s) when s in [:staged, "staged"], do: :staged
  defp normalize_pkg_status(s) when s in [:disabled, "disabled"], do: :disabled
  defp normalize_pkg_status(s) when s in [:revoked, "revoked"], do: :revoked
  defp normalize_pkg_status(other), do: other

  defp normalize_verification(v) when is_binary(v), do: String.downcase(v)
  defp normalize_verification(v), do: v

  defp field_get(map, atom_key, default) when is_map(map) do
    str_key = Atom.to_string(atom_key)

    cond do
      Map.has_key?(map, atom_key) -> Map.get(map, atom_key)
      Map.has_key?(map, str_key) -> Map.get(map, str_key)
      true -> default
    end
  end

  defp field_str(map, key) do
    case field_get(map, key, nil) do
      nil -> nil
      val -> to_string(val)
    end
  end

  defp emit_stage_audit_event(_audit_writer, _scope, _manifest, []), do: :ok

  defp emit_stage_audit_event(audit_writer, scope, manifest, staged) do
    audit_writer.write_async(
      action: :create,
      resource_type: "solution_pack",
      resource_id: manifest["id"],
      resource_name: "#{manifest["slug"] || manifest["id"]}@#{manifest["version"]}",
      actor: actor_from_scope(scope),
      details: %{
        action: "solution_pack.stage_dashboard_packages",
        pack_id: manifest["id"],
        pack_version: manifest["version"],
        pack_slug: manifest["slug"],
        staged_packages:
          Enum.map(staged, fn item ->
            %{
              "id" => item.id,
              "dashboard_id" => item.dashboard_id,
              "version" => item.version,
              "status" => to_string(item.status),
              "verification_status" => item.verification_status,
              "result" => to_string(item.result),
              "blob_repaired" => Map.get(item, :blob_repaired, false) == true
            }
          end)
      }
    )

    :ok
  rescue
    error ->
      Logger.warning("SolutionPack stage_dashboard_packages audit write raised: #{inspect(error)}")
      :ok
  end

  defp actor_from_scope(%{user: %{} = user}), do: user
  defp actor_from_scope(_), do: nil

  defp summarize_bundled_dashboard_packages(entries, validated_items) do
    items_by_key =
      Map.new(validated_items, fn item ->
        {{item.entry["dashboard_id"], item.entry["version"]}, item}
      end)

    Enum.map(entries, fn entry ->
      validated_item = Map.get(items_by_key, {entry["dashboard_id"], entry["version"]})
      summarize_bundled_dashboard_package(entry, validated_item)
    end)
  end

  defp summarize_bundled_dashboard_package(entry, validated_item) when is_map(entry) do
    base = %{
      "dashboard_id" => entry["dashboard_id"],
      "version" => entry["version"],
      "manifest_file" => entry["manifest_file"],
      "renderer_file" => entry["renderer_file"],
      "required" => Map.get(entry, "required", true) != false,
      "route_slug" => entry["route_slug"],
      "placement" => entry["placement"] || "dashboard",
      "name" => entry["name"]
    }

    case validated_item do
      %{renderer_sha256: r_sha, normalized_manifest: norm} ->
        Map.merge(base, %{
          "renderer_sha256" => r_sha,
          "normalized_manifest" => norm
        })

      _ ->
        base
    end
  end
end
