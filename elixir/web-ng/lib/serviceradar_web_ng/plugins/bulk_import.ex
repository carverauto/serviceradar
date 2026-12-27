defmodule ServiceRadarWebNG.Plugins.BulkImport do
  @moduledoc """
  What a catalog entry's row shows and what "Import all" does with the entry,
  decided against the stored package of the entry's plugin id and version (at
  most one exists: plugin id and version are unique across repositories).

  | Stored | Review | Repository | Bundle | Release | Import all |
  | --- | --- | --- | --- | --- | --- |
  | none | - | - | - | - | :import |
  | upload replacement | reviewed | any | any | any | :kept_reviewed |
  | upload replacement | staged | any | any | any | :kept_replaced |
  | intact | any | any | unknown | any | :import |
  | intact | any | same | same | same | :already_imported |
  | intact | any | same | same | other | :import |
  | intact | any | other | same | any | :skipped_other_repository |
  | intact | reviewed | any | different | any | :kept_reviewed |
  | intact | staged | other | different | any | :kept_other_repository |
  | intact | staged | same or local | different | any | :import |

  Only an explicit Import can restore a staged upload replacement or replace
  a staged package from another repository. Unknown digests require fetching.
  """

  alias ServiceRadar.Plugins.PluginPackage
  alias ServiceRadarWebNG.Plugins.FirstPartyReleaseClient
  alias ServiceRadarWebNG.Plugins.Packages

  require Ash.Query

  @key_chunk 500
  @fields [
    :id,
    :plugin_id,
    :name,
    :version,
    :source_repo_url,
    :source_release_tag,
    :source_bundle_digest,
    :verification_status,
    :status,
    :inserted_at,
    :updated_at
  ]

  @type entry :: %{
          plugin_id: String.t(),
          version: String.t(),
          release_tag: String.t() | nil,
          repo_url: String.t() | nil
        }
  @type index :: %{{String.t(), String.t()} => PluginPackage.t()}

  @doc """
  The stored packages matching the entries' plugin ids and versions, indexed for
  `action/2` and `imported_package/2`. Read with the caller's `:scope` or
  `:actor`; each package carries only #{Enum.map_join(@fields, ", ", &"`#{&1}`")}.
  A failed read returns `{:error, reason}`.
  """
  @spec index([map()], keyword()) :: {:ok, index()} | {:error, term()}
  def index(entries, opts) do
    keys = MapSet.new(entries, &{&1.plugin_id, &1.version})

    keys
    |> Enum.chunk_every(@key_chunk)
    |> Enum.reduce_while({:ok, []}, fn chunk, {:ok, packages} ->
      case read_packages(chunk, opts) do
        {:ok, read} -> {:cont, {:ok, read ++ packages}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, packages} ->
        {:ok,
         packages
         |> Enum.filter(&MapSet.member?(keys, {&1.plugin_id, &1.version}))
         |> Map.new(&{{&1.plugin_id, &1.version}, &1})}

      error ->
        error
    end
  end

  @doc """
  Every stored package imported from the repository at `repo_url`, read with the
  caller's `:scope` or `:actor` and carrying the same fields as `index/2`.
  """
  @spec repository_packages(String.t() | nil, keyword()) :: {:ok, [PluginPackage.t()]} | {:error, term()}
  def repository_packages(repo_url, _opts) when repo_url in [nil, ""], do: {:ok, []}

  def repository_packages(repo_url, opts) do
    normalized = normalize_repo_url(repo_url)
    spellings = for suffix <- ["", "/", ".git", ".git/"], do: normalized <> suffix

    PluginPackage
    |> Ash.Query.for_read(:read)
    |> Ash.Query.filter(string_downcase(source_repo_url) in ^spellings)
    |> Ash.Query.select(@fields)
    |> read(opts)
    |> case do
      {:ok, packages} -> {:ok, Enum.filter(packages, &same_repository?(&1.source_repo_url, repo_url))}
      error -> error
    end
  end

  @doc "What \"Import all\" does with the entry; see the table in the module doc."
  @spec action(index(), entry()) ::
          :import
          | :already_imported
          | :kept_replaced
          | :kept_reviewed
          | :kept_other_repository
          | :skipped_other_repository
  def action(index, entry) do
    case Map.get(index, {entry.plugin_id, entry.version}) do
      nil -> :import
      stored -> stored_action(stored, entry, FirstPartyReleaseClient.normalize_digest(Map.get(entry, :bundle_digest)))
    end
  end

  defp stored_action(stored, entry, digest) do
    same_repo = same_repository?(stored.source_repo_url, Map.get(entry, :repo_url))
    same_bundle = digest == FirstPartyReleaseClient.normalize_digest(stored.source_bundle_digest)

    cond do
      Packages.replaced_by_upload?(stored) and stored.status != :staged -> :kept_reviewed
      Packages.replaced_by_upload?(stored) -> :kept_replaced
      digest in [nil, ""] -> :import
      same_bundle and not same_repo -> :skipped_other_repository
      same_bundle and stored.source_release_tag == entry.release_tag -> :already_imported
      same_bundle -> :import
      stored.status != :staged -> :kept_reviewed
      not same_repo and stored.source_repo_url not in [nil, ""] -> :kept_other_repository
      true -> :import
    end
  end

  @doc """
  The stored package imported from the entry's repository and release, which the
  entry's row shows; nil otherwise.
  """
  @spec imported_package(index(), entry()) :: PluginPackage.t() | nil
  def imported_package(index, entry) do
    stored = Map.get(index, {entry.plugin_id, entry.version})

    if stored && action(index, entry) in [:already_imported, :kept_replaced] && imported_from_entry?(stored, entry),
      do: stored
  end

  @doc "Whether two repository URLs name the same repository."
  @spec same_repository?(String.t() | nil, String.t() | nil) :: boolean()
  def same_repository?(left, right) when left in [nil, ""] or right in [nil, ""], do: false
  def same_repository?(left, right), do: normalize_repo_url(left) == normalize_repo_url(right)

  defp imported_from_entry?(stored, entry) do
    stored.source_release_tag == entry.release_tag and
      same_repository?(stored.source_repo_url, Map.get(entry, :repo_url))
  end

  defp normalize_repo_url(url) do
    url
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> String.trim_trailing("/")
    |> String.replace_suffix(".git", "")
  end

  defp read_packages(keys, opts) do
    plugin_ids = keys |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    versions = keys |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    query =
      PluginPackage
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(plugin_id in ^plugin_ids and version in ^versions)
      |> Ash.Query.select(@fields)

    read(query, opts)
  end

  defp read(query, opts) do
    scope = Keyword.get(opts, :scope)
    actor = Keyword.get(opts, :actor)

    cond do
      not is_nil(scope) -> Ash.read(query, scope: scope)
      not is_nil(actor) -> Ash.read(query, actor: actor)
      true -> Ash.read(query)
    end
  end
end
