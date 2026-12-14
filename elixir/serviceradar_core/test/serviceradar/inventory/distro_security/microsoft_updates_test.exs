defmodule ServiceRadar.Inventory.DistroSecurity.MicrosoftUpdatesTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.MicrosoftUpdates

  @index_url "https://updates.example.com/cvrf/v3.0/updates"

  setup do
    path = Path.join(System.tmp_dir!(), "msrc-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    {:ok, path: path}
  end

  defp write(path, term) do
    File.write!(path, Jason.encode!(term))
    path
  end

  defp index(path, documents, extra \\ %{}) do
    path
    |> write(Map.put(extra, "value", documents))
    |> MicrosoftUpdates.document_urls(@index_url)
  end

  defp listed(id, url, title \\ "Security Updates"),
    do: %{"ID" => id, "DocumentTitle" => title, "CvrfUrl" => url}

  defp document(products, vulnerabilities) do
    %{
      "ProductTree" => %{
        "FullProductName" =>
          for({id, name} <- products, do: %{"ProductID" => id, "Value" => name})
      },
      "Vulnerability" => vulnerabilities
    }
  end

  defp vulnerability(cve, affected, updates) do
    %{
      "CVE" => cve,
      "ProductStatuses" => [%{"Type" => 3, "ProductID" => affected}],
      "Remediations" =>
        for {products, build, kind} <- updates do
          %{"Type" => 2, "ProductID" => products, "FixedBuild" => build, "SubType" => kind}
        end
    }
  end

  # `{product, cve} => fixed build` of all documents together.
  defp fixed(path, documents) do
    read =
      for document <- documents do
        {:ok, read} = path |> write(document) |> MicrosoftUpdates.read_document()
        read
      end

    {:ok, %{records: records}} = MicrosoftUpdates.records(read, "microsoft")

    for record <- records,
        %{"cve" => cve, "fixed" => fixed} <- Jason.decode!(record.entries),
        into: %{},
        do: {{record.package_name, cve}, fixed}
  end

  describe "document_urls/2" do
    test "names every document of the index except the one of Azure Linux", %{path: path} do
      june = "https://updates.example.com/cvrf/v3.0/cvrf/2098-Jun"
      may = "https://updates.example.com/cvrf/v3.0/cvrf/2098-May"
      azure_linux = "https://updates.example.com/cvrf/v3.0/cvrf/1999-Sep"

      assert {:ok, urls} =
               index(path, [
                 listed("2098-Jun", june),
                 listed("1999-Sep", azure_linux, "Mariner Release Notes"),
                 listed("2098-May", may)
               ])

      assert Enum.sort(urls) == [june, may]
    end

    test "refuses a document on another host", %{path: path} do
      for url <- [
            "https://updates.example.net/cvrf/v3.0/cvrf/2098-May",
            "http://updates.example.com/cvrf/v3.0/cvrf/2098-May",
            "https://updates.example.com:8443/cvrf/v3.0/cvrf/2098-May",
            nil
          ] do
        assert {:error, {:invalid_export, {:document_url, "2098-May"}}} =
                 index(path, [listed("2098-May", url)])
      end
    end

    test "refuses an index that is not complete", %{path: path} do
      url = "https://updates.example.com/cvrf/v3.0/cvrf/2098-May"

      assert {:error, {:invalid_export, :index_page}} =
               index(path, [listed("2098-May", url)], %{"@odata.nextLink" => @index_url})

      assert {:error, {:invalid_export, :index}} = index(path, [])
    end
  end

  test "names products as the agent does and leaves out what is not Windows", %{path: path} do
    products = [
      {"1", "Windows 11 Version 24H2 for ARM64-based Systems"},
      {"2", "Windows 11 version 24H2 for x64-based Systems"},
      {"3", "Windows 10 Version 1607 for x64-based Systems"},
      {"4", "Windows 10 for 32-bit Systems"},
      {"5", "Windows Server 2022 (Server Core installation)"},
      {"6", "Windows Server 2022, 23H2 Edition (Server Core installation)"},
      {"7", "Windows Server, version 20H2 (Server Core Installation)"},
      {"8", "Windows Server 2016"},
      {"9", "Windows Admin Center"},
      {"10", "Microsoft Example Viewer on Windows 11 Version 24H2 for x64-based Systems"}
    ]

    ids = Enum.map(products, &elem(&1, 0))
    update = {ids, "10.0.90000.5", "Security Update"}

    assert path
           |> fixed([document(products, [vulnerability("CVE-2099-10001", ids, [update])])])
           |> Map.keys()
           |> Enum.map(&elem(&1, 0))
           |> Enum.sort() == [
             "windows-10",
             "windows-10-1607",
             "windows-11-24h2",
             "windows-server-2016",
             "windows-server-2022",
             "windows-server-20h2",
             "windows-server-23h2"
           ]
  end

  test "both names of the first Windows 11 release are the one that the agent reports", %{
    path: path
  } do
    for name <- [
          "Windows 11 for x64-based Systems",
          "Windows 11 version 21H2 for x64-based Systems"
        ] do
      update = {["1"], "10.0.22000.5", "Security Update"}
      document = document([{"1", name}], [vulnerability("CVE-2099-10001", ["1"], [update])])

      assert fixed(path, [document]) == %{{"windows-11-21h2", "CVE-2099-10001"} => "10.0.22000.5"}
    end
  end

  test "chooses the build that contains the whole fix", %{path: path} do
    product = "windows-11-24h2"
    products = [{"1", "Windows 11 Version 24H2 for x64-based Systems"}]
    documents = fn vulnerabilities -> document(products, vulnerabilities) end

    first =
      documents.([
        # The servicing stack and the monthly update are both needed.
        vulnerability("CVE-2099-10001", ["1"], [
          {["1"], "10.0.26100.900", "Servicing Stack Update"},
          {["1"], "10.0.26100.1000", "Security Update"}
        ]),
        # A host on hotpatches stays below the monthly update.
        vulnerability("CVE-2099-10002", ["1"], [
          {["1"], "10.0.26100.1000", "Security Update"},
          {["1"], "10.0.26100.990", "Security Hotpatch Update"}
        ]),
        vulnerability("CVE-2099-10003", ["1"], [{["1"], "10.0.26100.9", "Security Update"}]),
        vulnerability("CVE-2099-10004", ["1"], [
          {["1"], "10.0.26100.990", "Security Hotpatch Update"}
        ])
      ])

    # The fix of a later document replaces the one before it.
    second =
      documents.([
        vulnerability("CVE-2099-10003", ["1"], [{["1"], "10.0.26100.1100", "Security Update"}]),
        vulnerability("CVE-2099-10004", ["1"], [
          {["1"], "10.0.26100.1100", "Security Update"},
          {["1"], "10.0.26100.1090", "Security Hotpatch Update"}
        ])
      ])

    for order <- [[first, second], [second, first]] do
      assert fixed(path, order) == %{
               {product, "CVE-2099-10001"} => "10.0.26100.1000",
               {product, "CVE-2099-10002"} => "10.0.26100.990",
               {product, "CVE-2099-10003"} => "10.0.26100.1100",
               {product, "CVE-2099-10004"} => "10.0.26100.1090"
             }
    end
  end

  test "counts what it cannot decide", %{path: path} do
    products = [{"1", "Windows Server 2019"}, {"2", "Windows Server 2016"}]

    document =
      document(products, [
        vulnerability("CVE-2099-10001", ["1", "2"], [{["1"], "10.0.17763.5", "Security Update"}]),
        vulnerability("CVE-2099-10002", ["1"], [{["1"], "1.002", "Security Update"}]),
        vulnerability("ADV990001", ["1"], [{["1"], "10.0.17763.5", "Security Update"}])
      ])

    assert {:ok, %{without_build: 2, without_cve: 1, fixes: [{_, "CVE-2099-10001", _, _}]}} =
             path |> write(document) |> MicrosoftUpdates.read_document()

    assert {:error, {:invalid_export, :document}} =
             path |> write(%{"error" => "busy"}) |> MicrosoftUpdates.read_document()
  end
end
