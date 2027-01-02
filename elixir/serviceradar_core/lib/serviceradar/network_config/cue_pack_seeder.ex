defmodule ServiceRadar.NetworkConfig.CuePackSeeder do
  @moduledoc """
  Seeds the built-in 8-vendor CUE IR projection packs from `priv/cue/packs/*` on
  coordinator startup and activates each pack when no active pack already
  exists for its `(vendor_syntax, syntax_family)`.
  """

  use ServiceRadar.DelayedSeeder, delay_ms: 8_500, callback: :seed_all

  alias Ash.Error.Query.NotFound
  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.NetworkConfig.CueEvalPool
  alias ServiceRadar.NetworkConfig.CuePack

  require Logger

  @doc "Loads all built-in CUE packs from disk (`priv/cue/packs/*`)."
  @spec builtin_pack_definitions(String.t() | nil) :: {:ok, [map()]} | {:error, term()}
  def builtin_pack_definitions(priv_dir \\ nil) do
    cue_dir = priv_dir || CuePack.cue_priv_dir()
    packs_dir = Path.join(cue_dir, "packs")

    case File.ls(packs_dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.filter(&File.dir?(Path.join(packs_dir, &1)))
        |> Enum.reduce_while({:ok, []}, fn dir_name, {:ok, acc} ->
          dir = Path.join(packs_dir, dir_name)

          case load_pack_definition(dir) do
            {:ok, defn} -> {:cont, {:ok, [defn | acc]}}
            {:error, reason} -> {:halt, {:error, {dir_name, reason}}}
          end
        end)
        |> case do
          {:ok, list} -> {:ok, Enum.reverse(list)}
          err -> err
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Seeds and activates built-in CUE packs when repo and `CueEvalPool` are available."
  @spec seed_all(keyword()) :: :ok
  def seed_all(opts \\ []) do
    if repo_enabled?() and CueEvalPool.available?(opts) do
      actor = Keyword.get(opts, :actor, SystemActor.system(:cue_pack_seeder))

      case seed_builtin_packs(Keyword.put(opts, :actor, actor)) do
        {:ok, _packs} ->
          :ok

        {:error, reason} ->
          Logger.warning("Failed to seed built-in NCM CUE packs", reason: inspect(reason))
      end
    end

    :ok
  end

  @doc "Seeds all built-in CUE packs into `platform.ncm_cue_packs`."
  @spec seed_builtin_packs(keyword()) :: {:ok, [CuePack.t()]} | {:error, term()}
  def seed_builtin_packs(opts \\ []) do
    actor = Keyword.get(opts, :actor, SystemActor.system(:cue_pack_seeder))
    priv_dir = Keyword.get(opts, :cue_priv_dir)
    evaluator = Keyword.get(opts, :evaluator)
    ash_ctx = if evaluator, do: %{cue_evaluator: evaluator}, else: %{}

    with {:ok, definitions} <- builtin_pack_definitions(priv_dir) do
      definitions
      |> Enum.reduce_while({:ok, []}, fn defn, {:ok, acc} ->
        seed_attrs = Map.drop(defn, [:content_hash, :builtin])

        with {:ok, pack} <- CuePack.seed(seed_attrs, actor: actor, context: ash_ctx),
             {:ok, final_pack} <- maybe_activate_if_none(pack, actor, ash_ctx) do
          {:cont, {:ok, [final_pack | acc]}}
        else
          {:error, reason} -> {:halt, {:error, {defn.pack_id, reason}}}
        end
      end)
      |> case do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        err -> err
      end
    end
  end

  defp load_pack_definition(dir) do
    manifest_path = Path.join(dir, "manifest.json")

    with {:ok, manifest_bytes} <- File.read(manifest_path),
         {:ok, manifest} when is_map(manifest) <- Jason.decode(manifest_bytes),
         {:ok, cue_sources} <- read_cue_sources(dir) do
      {:ok,
       %{
         name: Map.fetch!(manifest, "name"),
         pack_id: Map.fetch!(manifest, "id"),
         version: Map.fetch!(manifest, "version"),
         description: Map.get(manifest, "description"),
         vendor_syntax: Map.fetch!(manifest, "vendor_syntax"),
         syntax_family: Map.fetch!(manifest, "syntax_family"),
         egress_format: Map.get(manifest, "egress_format", "cli"),
         cue_sources: cue_sources,
         manifest: manifest,
         content_hash: CuePack.compute_content_hash(cue_sources, manifest),
         builtin: true,
         enabled: true,
         active: false,
         metadata: %{}
       }}
    end
  end

  defp read_cue_sources(dir) do
    cue_paths =
      dir
      |> Path.join("**/*.cue")
      |> Path.wildcard()
      |> Enum.sort()

    cue_paths
    |> Enum.reduce_while({:ok, %{}}, fn path, {:ok, acc} ->
      rel = Path.relative_to(path, dir)

      case File.read(path) do
        {:ok, body} -> {:cont, {:ok, Map.put(acc, rel, body)}}
        {:error, reason} -> {:halt, {:error, {rel, reason}}}
      end
    end)
    |> case do
      {:ok, %{"pack.cue" => _} = sources} -> {:ok, sources}
      {:ok, _} -> {:error, :missing_pack_entrypoint}
      {:error, reason} -> {:error, reason}
    end
  end

  defp maybe_activate_if_none(%CuePack{active: true} = pack, _actor, _ctx), do: {:ok, pack}

  defp maybe_activate_if_none(%CuePack{} = pack, actor, ctx) do
    case CuePack.active_for_vendor(pack.vendor_syntax, pack.syntax_family, actor: actor) do
      {:ok, %CuePack{}} ->
        {:ok, pack}

      {:error, %NotFound{}} ->
        CuePack.activate(pack, actor: actor, context: ctx)

      {:error, %Ash.Error.Invalid{errors: [%NotFound{}]}} ->
        CuePack.activate(pack, actor: actor, context: ctx)

      {:error, reason} ->
        {:error, reason}
    end
  end
end
