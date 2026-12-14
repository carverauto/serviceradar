defmodule ServiceRadar.Inventory.DistroSecurity.SofaFeedTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.SofaFeed

  defp read(feed) do
    path = Path.join(System.tmp_dir!(), "sofa-#{System.unique_integer([:positive])}.json")
    File.write!(path, Jason.encode!(feed))

    try do
      SofaFeed.read_file(path, "apple")
    after
      File.rm(path)
    end
  end

  defp major(releases) do
    %{
      "SecurityReleases" =>
        for {version, cves} <- releases do
          %{"ProductVersion" => version, "CVEs" => Map.new(cves, &{&1, false})}
        end
    }
  end

  test "lists for each major version the release that completed the fix" do
    assert {:ok, %{records: records, skipped_without_cve: 1}} =
             read(%{
               "OSVersions" => [
                 major([
                   {"98.10 (a)", ["CVE-2099-10001"]},
                   {"98.9.1", ["CVE-2099-10001", "CVE-2099-10002", "APPLE-1"]},
                   {"98.0", []}
                 ]),
                 major([{"97.1", ["CVE-2099-10001"]}])
               ]
             })

    assert Map.new(records, fn record ->
             {{record.namespace, record.release, record.package_name},
              Map.new(Jason.decode!(record.entries), &{&1["cve"], &1["fixed"]})}
           end) == %{
             {"apple", "98", "macos"} => %{
               "CVE-2099-10001" => "98.10",
               "CVE-2099-10002" => "98.9.1"
             },
             {"apple", "97", "macos"} => %{"CVE-2099-10001" => "97.1"}
           }
  end

  test "refuses a feed that has another shape" do
    assert {:error, {:invalid_export, :os_versions}} = read(%{"OSVersions" => []})
    assert {:error, {:invalid_export, :security_releases}} = read(%{"OSVersions" => [%{}]})

    assert {:error, {:invalid_export, {:product_version, "98 beta"}}} =
             read(%{"OSVersions" => [major([{"98 beta", []}])]})
  end
end
