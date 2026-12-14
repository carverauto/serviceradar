defmodule ServiceRadar.Inventory.DistroSecurity.OsvArchiveTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.OsvArchive

  @moduletag :tmp_dir

  defp archive!(tmp_dir, advisories) do
    path = Path.join(tmp_dir, "all.zip")

    members =
      for {advisory, n} <- Enum.with_index(advisories, 1),
          do: {~c"FIXTURE-#{n}.json", encode(advisory)}

    {:ok, _path} = :zip.create(String.to_charlist(path), members)
    path
  end

  defp encode(text) when is_binary(text), do: text
  defp encode(advisory), do: Jason.encode!(Map.put_new(advisory, "id", "FIXTURE"))

  defp affected(ecosystem, name, events, extra \\ %{}) do
    Map.merge(
      %{
        "package" => %{"ecosystem" => ecosystem, "name" => name},
        "ranges" => [%{"type" => "ECOSYSTEM", "events" => events}]
      },
      extra
    )
  end

  defp fixed(version), do: [%{"introduced" => "0"}, %{"fixed" => version}]

  defp records!(tmp_dir, advisories, namespace) do
    assert {:ok, result} = OsvArchive.read_file(archive!(tmp_dir, advisories), namespace)

    records =
      Map.new(result.records, &{{&1.release, &1.package_name}, Jason.decode!(&1.entries)})

    {records, result.skipped_without_cve}
  end

  test "advisories about one package become one record per release", %{tmp_dir: tmp_dir} do
    advisories = [
      %{
        "upstream" => ["CVE-2099-0001", "CVE-2099-0002"],
        "affected" => [
          affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9")),
          affected("AlmaLinux:8", "starforge", fixed("0.9-5.el8")),
          affected("AlmaLinux:9", "starforge-debuginfo", fixed("1.0-2.el9"))
        ]
      },
      %{
        "related" => ["CVE-2099-0001"],
        "affected" => [affected("AlmaLinux:9", "starforge", fixed("1.0-4.el9"))]
      }
    ]

    assert {records, 0} = records!(tmp_dir, advisories, "almalinux")
    assert Enum.sort(Map.keys(records)) == [{"8", "starforge"}, {"9", "starforge"}]

    assert records[{"9", "starforge"}] == [
             %{
               "cve" => "CVE-2099-0001",
               "status" => "affected",
               "ranges" => [%{"fixed" => "1.0-2.el9"}, %{"fixed" => "1.0-4.el9"}]
             },
             %{
               "cve" => "CVE-2099-0002",
               "status" => "affected",
               "ranges" => [%{"fixed" => "1.0-2.el9"}]
             }
           ]
  end

  test "updates for hosts that stay on a minor release say so", %{tmp_dir: tmp_dir} do
    advisories = [
      %{
        "upstream" => ["CVE-2099-0001"],
        "affected" => [
          affected("Red Hat:rhel_eus:9.4::baseos", "starforge", fixed("1.0-2.el9")),
          affected("Red Hat:rhel_e4s:9.2::baseos", "starforge", fixed("1.0-2.el9")),
          affected("Red Hat:enterprise_linux:9::baseos", "starforge", fixed("1.0-8.el9"))
        ]
      }
    ]

    assert {%{{"9", "starforge"} => [entry]}, 0} = records!(tmp_dir, advisories, "rhel")

    assert entry["ranges"] == [
             %{"fixed" => "1.0-2.el9", "minors" => [2, 4]},
             %{"fixed" => "1.0-8.el9"}
           ]
  end

  test "SUSE updates are stored under the packages that are installed", %{tmp_dir: tmp_dir} do
    binaries = %{
      "ecosystem_specific" => %{
        "binaries" => [%{"libstarforge1" => "1.0-150600.2", "starforge" => "1.0-150600.2"}]
      }
    }

    advisories = [
      %{
        "upstream" => ["CVE-2099-0001"],
        "affected" => [
          affected(
            "SUSE:Linux Enterprise Server 15 SP6",
            "starforge-source",
            fixed("1.0-150600.2"),
            binaries
          )
        ]
      }
    ]

    assert {records, 0} = records!(tmp_dir, advisories, "suse")
    assert Enum.sort(Map.keys(records)) == [{"15.6", "libstarforge1"}, {"15.6", "starforge"}]
  end

  test "a problem without a fix keeps where it starts and ends", %{tmp_dir: tmp_dir} do
    events = [%{"introduced" => "1.22.0"}, %{"last_affected" => "1.22.3-1"}]

    advisories = [
      %{
        "aliases" => ["CVE-2099-0001"],
        "affected" => [
          affected("Azure Linux:3", "starforge", events),
          affected("Azure Linux:3", "moonforge", [%{"introduced" => "0"}])
        ]
      }
    ]

    assert {records, 0} = records!(tmp_dir, advisories, "azurelinux")

    assert [%{"ranges" => [%{"introduced" => "1.22.0", "last_affected" => "1.22.3-1"}]}] =
             records[{"3", "starforge"}]

    assert [%{"ranges" => [range]}] = records[{"3", "moonforge"}]
    assert range == %{}
  end

  test "withdrawn advisories and bug fixes are left out", %{tmp_dir: tmp_dir} do
    starforge = [affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9"))]

    advisories = [
      %{"upstream" => ["CVE-2099-0001"], "affected" => starforge},
      %{"upstream" => [], "affected" => starforge},
      %{
        "upstream" => ["CVE-2099-0002"],
        "withdrawn" => "2099-01-01T00:00:00Z",
        "affected" => starforge
      }
    ]

    assert {records, 1} = records!(tmp_dir, advisories, "almalinux")
    assert [%{"cve" => "CVE-2099-0001"}] = records[{"9", "starforge"}]
  end

  test "an archive it does not understand is rejected", %{tmp_dir: tmp_dir} do
    valid = %{
      "upstream" => ["CVE-2099-0001"],
      "affected" => [affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9"))]
    }

    unknown_range = put_in(valid, ["affected"], [affected("AlmaLinux:9", "starforge", [])])

    for advisories <- [[valid, "{"], [valid, "[]"], [valid, unknown_range], []] do
      assert {:error, {:invalid_export, _reason}} =
               OsvArchive.read_file(archive!(tmp_dir, advisories), "almalinux")
    end

    # Data of one distribution under the feed of another.
    assert {:error, {:invalid_export, :empty}} =
             OsvArchive.read_file(archive!(tmp_dir, [valid]), "rocky")
  end

  test "a damaged archive is rejected", %{tmp_dir: tmp_dir} do
    path =
      archive!(tmp_dir, [
        %{
          "upstream" => ["CVE-2099-0001"],
          "affected" => [
            affected("AlmaLinux:9", String.duplicate("starforge", 40), fixed("1.0-2.el9"))
          ]
        }
      ])

    content = File.read!(path)

    File.write!(path, binary_slice(content, 0..-20//1))
    assert {:error, {:invalid_export, _reason}} = OsvArchive.read_file(path, "almalinux")

    # Byte 100 is inside the compressed advisory: the header before it is shorter.
    <<head::binary-size(100), _::binary-size(20), rest::binary>> = content
    File.write!(path, head <> :binary.copy(<<255>>, 20) <> rest)
    assert {:error, {:invalid_export, _reason}} = OsvArchive.read_file(path, "almalinux")
  end
end
