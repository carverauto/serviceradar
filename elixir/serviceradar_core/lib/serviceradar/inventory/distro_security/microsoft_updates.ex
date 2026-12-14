defmodule ServiceRadar.Inventory.DistroSecurity.MicrosoftUpdates do
  @moduledoc """
  Reads the Microsoft Security Update Guide
  (`https://api.msrc.microsoft.com/cvrf/v3.0/updates`).

  The export is an index that names one document per release of updates, mostly
  one per month. A Windows update contains all earlier ones, so a host that is
  years behind needs all documents, and each run reads them all.

  A document names products by number, and for each CVE the updates of each
  product with the build they bring a host to. Only Windows itself is read. The
  names become the ones that the agent reports, such as `windows-11-24h2`; the
  processor architecture and Server Core are left out because their builds are
  the same.

  A product can have several fixed builds for one CVE:

    * A servicing stack update and the monthly update are both needed, so the
      highest build counts.
    * A hotpatch brings a host to a lower build than the monthly update, with the
      same fixes. A host on hotpatches never reaches the monthly build, so the
      hotpatch build counts.

  A product that has no fixed build for a CVE is not decided. These are counted,
  not stored.
  """

  alias ServiceRadar.Inventory.DistroSecurity.Record
  alias ServiceRadar.Inventory.DistroSecurity.Releases
  alias ServiceRadar.Inventory.PackageVersions.Numeric

  require Logger

  # The index also lists the release notes of Azure Linux, which has its own feed.
  @other_products ~r/\AMariner\b/

  @client ~r/\AWindows (10|11) version (\w+)/i
  @first_client ~r/\AWindows (10|11) for /
  @annual_server ~r/\AWindows Server, version (\w+)/i
  @annual_edition ~r/\AWindows Server \d{4}, (\w+) Edition\b/
  @server ~r/\AWindows Server (\d{4}(?: R2)?)(?: \(|\z)/
  @azure_server ~r/\AWindows Server (\d{4})\b.*\bAzure Edition\b/

  @known_affected 3

  @typedoc "What one document says about Windows."
  @type document :: %{
          fixes: [{product :: String.t(), cve :: String.t(), kind(), [non_neg_integer()]}],
          without_build: non_neg_integer(),
          without_cve: non_neg_integer()
        }
  @type kind :: :hotpatch | :update

  @type result :: %{records: [Record.t()], skipped_without_cve: non_neg_integer()}

  @doc """
  The addresses of the documents that the index at `path` lists.

  `index_url` is where the index came from. An index that names a document on
  another host, or that continues on another page, fails the run.
  """
  @spec document_urls(Path.t(), String.t()) :: {:ok, [String.t(), ...]} | {:error, term()}
  def document_urls(path, index_url) do
    with {:ok, text} <- File.read(path),
         {:ok, index} <- decode(text),
         :ok <- single_page(index),
         %{"value" => [_ | _] = documents} <- index do
      documents
      |> Enum.reject(&other_product?/1)
      |> Enum.reduce_while({:ok, []}, fn document, {:ok, urls} ->
        if same_host?(document["CvrfUrl"], index_url),
          do: {:cont, {:ok, [document["CvrfUrl"] | urls]}},
          else: {:halt, {:error, {:invalid_export, {:document_url, document["ID"]}}}}
      end)
    else
      {:error, _reason} = error -> error
      _other -> {:error, {:invalid_export, :index}}
    end
  end

  defp single_page(%{"@odata.nextLink" => _more}), do: {:error, {:invalid_export, :index_page}}
  defp single_page(_index), do: :ok

  defp other_product?(%{"DocumentTitle" => title}) when is_binary(title),
    do: Regex.match?(@other_products, title)

  defp other_product?(_document), do: false

  defp same_host?(url, index_url) when is_binary(url) do
    index = URI.parse(index_url)

    match?(%URI{scheme: "https", userinfo: nil}, URI.parse(url)) and
      {URI.parse(url).host, URI.parse(url).port} == {index.host, index.port}
  end

  defp same_host?(_url, _index_url), do: false

  @spec read_document(Path.t()) :: {:ok, document()} | {:error, term()}
  def read_document(path) do
    with {:ok, text} <- File.read(path),
         {:ok, document} <- decode(text) do
      reduce(document)
    end
  end

  defp decode(text) do
    with {:error, error} <- Jason.decode(text),
         do: {:error, {:invalid_json, Exception.message(error)}}
  end

  defp reduce(%{"ProductTree" => %{"FullProductName" => products}} = document)
       when is_list(products) do
    windows =
      for %{"ProductID" => id, "Value" => name} when is_binary(name) <- products,
          product = product(name),
          into: %{},
          do: {id, {product, hotpatch?(name)}}

    {with_cve, without_cve} =
      document
      |> Map.get("Vulnerability")
      |> List.wrap()
      |> Enum.split_with(&match?(%{"CVE" => "CVE-" <> _number}, &1))

    read = Enum.map(with_cve, &fixes(&1, windows))

    {:ok,
     %{
       fixes: read |> Enum.flat_map(&elem(&1, 0)) |> Enum.uniq(),
       without_build: read |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
       without_cve: length(without_cve)
     }}
  end

  defp reduce(_document), do: {:error, {:invalid_export, :document}}

  defp fixes(%{"CVE" => cve} = vulnerability, windows) do
    fixes =
      for remediation <- List.wrap(vulnerability["Remediations"]),
          {:ok, [_, _, _, _] = build} <- [Numeric.parse(remediation["FixedBuild"])],
          id <- List.wrap(remediation["ProductID"]),
          {product, hotpatch_product?} <- List.wrap(windows[id]) do
        hotpatch? = hotpatch_product? or hotpatch?(remediation["SubType"])
        {product, cve, if(hotpatch?, do: :hotpatch, else: :update), build}
      end

    fixed = MapSet.new(fixes, &elem(&1, 0))

    affected =
      for %{"Type" => @known_affected, "ProductID" => ids} <-
            List.wrap(vulnerability["ProductStatuses"]),
          id <- List.wrap(ids),
          {product, _hotpatch?} <- List.wrap(windows[id]),
          into: MapSet.new(),
          do: product

    {fixes, affected |> MapSet.difference(fixed) |> MapSet.size()}
  end

  defp hotpatch?(text) when is_binary(text), do: text =~ ~r/hotpatch/i
  defp hotpatch?(_text), do: false

  defp product(name) do
    cond do
      match = Regex.run(@client, name) ->
        [_, number, version] = match
        "windows-#{number}-#{String.downcase(version)}"

      match = Regex.run(@first_client, name) ->
        "windows-#{Enum.at(match, 1)}"

      match = Regex.run(@annual_server, name) || Regex.run(@annual_edition, name) ->
        "windows-server-#{match |> Enum.at(1) |> String.downcase()}"

      match = Regex.run(@server, name) || Regex.run(@azure_server, name) ->
        "windows-server-#{match |> Enum.at(1) |> String.downcase() |> String.replace(" ", "-")}"

      true ->
        nil
    end
  end

  @doc "The records of all documents together."
  @spec records([document()], String.t()) :: {:ok, result()}
  def records(documents, namespace) do
    log_undecided(documents)

    records =
      documents
      |> Enum.flat_map(& &1.fixes)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {product, fixes} ->
        entries =
          fixes
          |> Enum.group_by(&elem(&1, 1), &{elem(&1, 2), elem(&1, 3)})
          |> Enum.map(fn {cve, builds} ->
            %{cve: cve, status: :affected, fixed: builds |> fixed_build() |> Enum.join(".")}
          end)

        Record.new(namespace, Releases.no_release(), product, entries)
      end)

    {:ok,
     %{
       records: records,
       skipped_without_cve: documents |> Enum.map(& &1.without_cve) |> Enum.sum()
     }}
  end

  defp fixed_build(builds) do
    case Enum.group_by(builds, &elem(&1, 0), &elem(&1, 1)) do
      %{hotpatch: hotpatches, update: updates} -> min(Enum.min(hotpatches), Enum.max(updates))
      %{hotpatch: hotpatches} -> Enum.min(hotpatches)
      %{update: updates} -> Enum.max(updates)
    end
  end

  defp log_undecided(documents) do
    case documents |> Enum.map(& &1.without_build) |> Enum.sum() do
      0 ->
        :ok

      count ->
        Logger.info(
          "advisory_feeds: Microsoft names no fixed build for #{count} Windows product and " <>
            "CVE pairs; these are not decided"
        )
    end
  end
end
