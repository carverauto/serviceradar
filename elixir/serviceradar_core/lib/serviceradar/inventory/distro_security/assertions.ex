defmodule ServiceRadar.Inventory.DistroSecurity.Assertions do
  @moduledoc """
  What the distribution sources say about a set of installed packages.

  Reads the records of exactly the installed packages and compares versions, so
  a vulnerable package is found even when no other feed knows about it.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Rules
  alias ServiceRadar.Inventory.DistroSecurity.Sources
  alias ServiceRadar.Inventory.KernelPackage
  alias ServiceRadar.Repo

  @source_kind "distro_security"

  @enforce_keys [:by_scope]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{by_scope: %{optional(tuple()) => {Sources.t(), map()}}}

  @doc "The source kind of every assertion this module builds."
  def source_kind, do: @source_kind

  @doc """
  Loads the records of `packages` from the enabled feeds.

  `feed_states` maps `{provider, feed_key}` to the feed's state. A feed that
  never completed a run has no data to trust and is left out.
  """
  @spec load([map()], %{optional({String.t(), String.t()}) => map()}) :: t()
  def load(packages, feed_states) do
    scopes =
      packages
      |> Enum.flat_map(fn package ->
        with {:ok, source, scope} <- Sources.for_package(package),
             %{complete_generation: generation} when is_integer(generation) <-
               Map.get(feed_states, {source.provider, source.feed_key}) do
          [{scope, {source, generation}}]
        else
          _none -> []
        end
      end)
      |> Map.new()

    by_scope =
      scopes
      |> Enum.group_by(fn {_scope, {source, _generation}} -> source.feed_key end, &elem(&1, 0))
      |> Enum.flat_map(fn {feed_key, feed_scopes} -> read(feed_key, feed_scopes) end)
      |> Map.new(fn {scope, entries} ->
        {source, generation} = Map.fetch!(scopes, scope)

        assertions =
          Map.new(entries, &{&1["cve"], assertion(&1, scope, source, generation)})

        {scope, {source, assertions}}
      end)

    %__MODULE__{by_scope: by_scope}
  end

  @doc """
  The CVEs that affect the installed version of `package`.

  There are none for a package that is only built with the kernel: these are
  found on the kernel image.
  """
  @spec affecting(t(), map()) :: [String.t()]
  def affecting(%__MODULE__{by_scope: by_scope}, package) do
    with false <- KernelPackage.support_package?(package),
         {:ok, source, scope} <- Sources.for_package(package),
         {:ok, {_source, assertions}} <- Map.fetch(by_scope, scope) do
      for {cve_id, assertion} <- assertions,
          match?({:affected, _fixed}, outcome(assertion, package, source)),
          do: cve_id
    else
      _none -> []
    end
  end

  @doc "The assertions about the given CVEs, grouped by CVE."
  @spec about(t(), MapSet.t(String.t())) :: %{optional(String.t()) => [map()]}
  def about(%__MODULE__{by_scope: by_scope}, cve_ids) do
    by_scope
    |> Map.values()
    |> Enum.flat_map(fn {_source, assertions} ->
      assertions |> Map.take(MapSet.to_list(cve_ids)) |> Map.values()
    end)
    |> Enum.group_by(& &1.cve_id)
  end

  @doc "What an assertion means for `package`, or `:no_statement` when it is about another one."
  @spec outcome(map(), map()) :: Rules.outcome()
  def outcome(%{source_kind: @source_kind} = assertion, package) do
    case Sources.for_package(package) do
      {:ok, source, scope}
      when source.feed_key == assertion.feed_key and scope == assertion.scope ->
        outcome(assertion, package, source)

      _other ->
        :no_statement
    end
  end

  defp outcome(assertion, package, source) do
    Rules.decide(
      source.rules,
      assertion.entry,
      Sources.installed_version(source, package),
      package
    )
  end

  defp read(feed_key, scopes) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT stored.namespace, stored.release, stored.package_name, stored.entries
        FROM unnest($2::text[], $3::text[], $4::text[])
          AS installed(namespace, release, package_name)
        JOIN platform.distro_security_packages AS stored
          USING (namespace, release, package_name)
        WHERE stored.feed_key = $1
        """,
        [
          feed_key,
          Enum.map(scopes, &elem(&1, 0)),
          Enum.map(scopes, &elem(&1, 1)),
          Enum.map(scopes, &elem(&1, 2))
        ]
      )

    Enum.map(rows, fn [namespace, release, package_name, entries] ->
      {{namespace, release, package_name}, entries}
    end)
  end

  defp assertion(entry, {namespace, release, package_name}, source, generation) do
    cve_id = entry["cve"]

    %{
      id: assertion_id(source.feed_key, namespace, release, package_name, cve_id),
      source_kind: @source_kind,
      provider: source.provider,
      feed_key: source.feed_key,
      authority: source.authority,
      generation: generation,
      cve_id: cve_id,
      advisory_id: cve_id,
      package_type: source.package_type,
      namespace: namespace,
      release: release,
      source_package: package_name,
      scope: {namespace, release, package_name},
      entry: entry,
      disposition: entry["status"],
      rating: entry["rating"],
      status_text: entry["note"]
    }
  end

  # Assessments reference their evidence by UUID. The same statement must keep
  # its id, or every run would rewrite every assessment.
  defp assertion_id(feed_key, namespace, release, package_name, cve_id) do
    <<a::48, _::4, b::12, _::2, c::62, _rest::binary>> =
      :crypto.hash(
        :sha256,
        Enum.join([@source_kind, feed_key, namespace, release, package_name, cve_id], <<0>>)
      )

    Ecto.UUID.load!(<<a::48, 8::4, b::12, 2::2, c::62>>)
  end
end
