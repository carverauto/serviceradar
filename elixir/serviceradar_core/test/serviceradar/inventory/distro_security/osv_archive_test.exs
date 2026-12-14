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

  test "an advisory with several vulnerable spans has a range for each", %{tmp_dir: tmp_dir} do
    events = [
      %{"introduced" => "0"},
      %{"fixed" => "1.21.5-1"},
      %{"introduced" => "1.22.0"},
      %{"last_affected" => "1.22.3-1"},
      %{"introduced" => "1.23.0"}
    ]

    advisories = [
      %{
        "upstream" => ["CVE-2099-0001"],
        "affected" => [affected("Azure Linux:3", "starforge", events)]
      }
    ]

    assert {records, 0} = records!(tmp_dir, advisories, "azurelinux")
    assert [%{"ranges" => ranges}] = records[{"3", "starforge"}]

    assert Enum.sort(ranges) ==
             Enum.sort([
               %{"fixed" => "1.21.5-1"},
               %{"introduced" => "1.22.0", "last_affected" => "1.22.3-1"},
               %{"introduced" => "1.23.0"}
             ])
  end

  test "a problem that was fixed twice has a range for each fix", %{tmp_dir: tmp_dir} do
    events = [
      %{"introduced" => "1.2.0"},
      %{"fixed" => "1.2.4-r0"},
      %{"fixed" => "1.2.5-r0"},
      %{"fixed" => "1.2.7-r1"}
    ]

    advisories = [
      %{
        "upstream" => ["CVE-2099-0001"],
        "affected" => [affected("Alpine:v3.20", "starforge", events)]
      }
    ]

    assert {records, 0} = records!(tmp_dir, advisories, "alpine")

    assert [%{"ranges" => ranges}] = records[{"v3.20", "starforge"}]

    assert ranges ==
             for(
               fix <- ["1.2.4-r0", "1.2.5-r0", "1.2.7-r1"],
               do: %{"introduced" => "1.2.0", "fixed" => fix}
             )
  end

  # Oracle: https://ossf.github.io/osv-schema/ makes these fields optional.
  test "fields an advisory may leave out do not stop the run", %{tmp_dir: tmp_dir} do
    starforge = affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9"))

    advisories = [
      %{"upstream" => ["CVE-2099-0002"], "withdrawn" => "2099-01-01T00:00:00Z"},
      %{"summary" => "A bug fix without packages"},
      %{
        "id" => "CVE-2099-0001",
        "aliases" => nil,
        "withdrawn" => nil,
        "affected" => [%{"versions" => ["1.0"]}, starforge]
      }
    ]

    assert {records, 1} = records!(tmp_dir, advisories, "almalinux")
    assert [%{"cve" => "CVE-2099-0001"}] = records[{"9", "starforge"}]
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

  # The archive for the kernels of kernel.org.
  test "an advisory named after a CVE is about that one and lists commits as well",
       %{tmp_dir: tmp_dir} do
    commits = %{"type" => "GIT", "events" => [%{"introduced" => "a1"}, %{"fixed" => "b2"}]}
    releases = affected("Linux", "Kernel", [%{"introduced" => "4.2.0"}, %{"fixed" => "4.19.310"}])

    advisories = [
      %{
        "id" => "CVE-2099-0001",
        "related" => ["CVE-2099-0002"],
        "affected" => [
          %{"ranges" => [commits]},
          update_in(releases, ["ranges"], &[commits | &1])
        ]
      }
    ]

    assert records!(tmp_dir, advisories, "linux") ==
             {%{
                {"all", "Kernel"} => [
                  %{
                    "cve" => "CVE-2099-0001",
                    "status" => "affected",
                    "ranges" => [%{"introduced" => "4.2.0", "fixed" => "4.19.310"}]
                  }
                ]
              }, 0}
  end

  test "an archive it does not understand is rejected", %{tmp_dir: tmp_dir} do
    valid = %{
      "upstream" => ["CVE-2099-0001"],
      "affected" => [affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9"))]
    }

    unknown_range = put_in(valid, ["affected"], [affected("AlmaLinux:9", "starforge", [])])

    no_events = update_in(valid, ["affected", Access.at(0)], &Map.put(&1, "ranges", [%{}]))

    two_starts =
      put_in(valid, ["affected"], [
        affected("AlmaLinux:9", "starforge", [%{"introduced" => "0"} | fixed("1.0-2.el9")])
      ])

    unknown =
      [unknown_range, no_events, two_starts, Map.delete(valid, "affected")] ++
        [%{valid | "upstream" => "CVE-2099-0001"}, %{valid | "affected" => ["starforge"]}]

    for advisories <- [[], [valid, "{"], [valid, "[]"] | Enum.map(unknown, &[valid, &1])] do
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

  # Oracle: the zip format (APPNOTE.TXT 4.3.7, 4.3.9, 4.4.4). With flag bit 3 the
  # header has no checksum and a data descriptor after the content has it.
  test "a changed version in an intact document is rejected", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "all.zip")

    content =
      encode(%{
        "upstream" => ["CVE-2099-0001"],
        "affected" => [affected("AlmaLinux:9", "starforge", fixed("1.0-2.el9"))]
      })

    {:ok, {_name, stored}} =
      :zip.create(~c"all.zip", [{~c"FIXTURE.json", content}], [:memory, {:compress, []}])

    changed = &String.replace(&1, "1.0-2.el9", "1.0-1.el9")

    for archive <- [stored, with_data_descriptor(stored, content)] do
      File.write!(path, archive)
      assert {:ok, %{records: [_starforge]}} = OsvArchive.read_file(path, "almalinux")

      File.write!(path, changed.(archive))
      assert {:error, {:invalid_export, _reason}} = OsvArchive.read_file(path, "almalinux")
    end
  end

  defp with_data_descriptor(stored, content) do
    [header, rest] = String.split(stored, content)

    <<signature::binary-size(6), _flags::16, method_and_time::binary-size(6),
      _crc_and_sizes::binary-size(12), names::binary>> = header

    header = <<signature::binary, 8::16-little, method_and_time::binary, 0::96, names::binary>>
    size = byte_size(content)

    descriptor =
      <<"PK", 7, 8, :erlang.crc32(content)::32-little, size::32-little, size::32-little>>

    # The end record is 22 bytes; its offset of the central directory is at byte 16.
    directory_size = byte_size(rest) - 22

    <<directory::binary-size(directory_size), ends::binary-size(16), offset::32-little,
      comment::16>> = rest

    <<header::binary, content::binary, descriptor::binary, directory::binary, ends::binary,
      offset + byte_size(descriptor)::32-little, comment::16>>
  end

  test "a member that inflates to more than it states is not read into memory",
       %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "all.zip")
    inflated_bytes = 200 * 1_048_576

    members = [{~c"FIXTURE.json", :binary.copy(<<0>>, inflated_bytes)}]
    {:ok, {_name, archive}} = :zip.create(~c"all.zip", members, [:memory])

    File.write!(
      path,
      :binary.replace(archive, <<inflated_bytes::32-little>>, <<100::32-little>>, [:global])
    )

    {reader, monitor} =
      :erlang.spawn_opt(
        fn -> exit({:read, OsvArchive.read_file(path, "almalinux")}) end,
        [
          :monitor,
          max_heap_size: %{
            size: div(32 * 1_048_576, :erlang.system_info(:wordsize)),
            include_shared_binaries: true,
            error_logger: false
          }
        ]
      )

    assert_receive {:DOWN, ^monitor, :process, ^reader, result}, 10_000
    assert {:read, {:error, {:invalid_export, _reason}}} = result
  end
end
