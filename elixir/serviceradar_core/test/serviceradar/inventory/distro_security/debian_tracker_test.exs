defmodule ServiceRadar.Inventory.DistroSecurity.DebianTrackerTest do
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.DistroSecurity.DebianTracker

  # The shape of the public export, with invented packages and CVEs.
  defp export(entries, extra \\ %{}) do
    Jason.encode!(%{
      "starforge" =>
        Map.merge(
          %{
            "CVE-2099-0001" => %{
              "description" => "An invented problem",
              "releases" => %{"bookworm" => entries}
            }
          },
          extra
        )
    })
  end

  defp entries(json) do
    assert {:ok, %{records: [record]}} = DebianTracker.read([json])
    Jason.decode!(record.entries)
  end

  test "each release of a source package is one record with all its CVEs" do
    json =
      Jason.encode!(%{
        "starforge" => %{
          "CVE-2099-0002" => %{
            "releases" => %{
              "bookworm" => %{"status" => "open", "urgency" => "low"},
              "trixie" => %{
                "status" => "resolved",
                "fixed_version" => "2.0-1",
                "urgency" => "low"
              }
            }
          },
          "CVE-2099-0001" => %{
            "releases" => %{
              "bookworm" => %{
                "status" => "resolved",
                "fixed_version" => "1:4.2-3+deb12u2",
                "urgency" => "not yet assigned"
              }
            }
          }
        }
      })

    assert {:ok, %{records: records}} = DebianTracker.read([json])
    records = Map.new(records, &{&1.release, &1})

    assert %{namespace: "debian", package_name: "starforge", entry_count: 2} =
             records["bookworm"]

    assert Jason.decode!(records["bookworm"].entries) == [
             %{"cve" => "CVE-2099-0001", "status" => "affected", "fixed" => "1:4.2-3+deb12u2"},
             %{"cve" => "CVE-2099-0002", "status" => "affected", "rating" => "low"}
           ]

    assert Jason.decode!(records["trixie"].entries) == [
             %{
               "cve" => "CVE-2099-0002",
               "status" => "affected",
               "fixed" => "2.0-1",
               "rating" => "low"
             }
           ]
  end

  test "fixed version 0 means the release never had the problem" do
    assert [%{"status" => "not_affected"} = entry] =
             entries(
               export(%{"status" => "resolved", "fixed_version" => "0", "urgency" => "low"})
             )

    refute Map.has_key?(entry, "fixed")
  end

  test "an open problem keeps Debian's reason for planning no update" do
    assert [%{"status" => "affected", "note" => "postponed", "rating" => "unimportant"}] =
             entries(
               export(%{
                 "status" => "open",
                 "urgency" => "unimportant",
                 "nodsa" => "Minor issue",
                 "nodsa_reason" => "postponed"
               })
             )
  end

  test "an undetermined entry stays undecided" do
    assert [%{"status" => "under_investigation"}] =
             entries(export(%{"status" => "undetermined", "urgency" => "not yet assigned"}))
  end

  test "entries without a CVE are skipped and counted" do
    json =
      export(%{"status" => "open", "urgency" => "low"}, %{
        "TEMP-0000000-ABCDEF" => %{"releases" => %{"bookworm" => %{"status" => "open"}}}
      })

    assert {:ok, %{records: [%{entry_count: 1}], skipped_without_cve: 1}} =
             DebianTracker.read([json])
  end

  test "the result does not depend on where the download was split" do
    json = export(%{"status" => "resolved", "fixed_version" => "1.0~é-1", "urgency" => "high"})

    assert DebianTracker.read(for <<byte <- json>>, do: <<byte>>) == DebianTracker.read([json])
  end

  test "repository versions do not change a record" do
    entry = %{"status" => "open", "urgency" => "low"}

    hashes =
      for version <- ["1.0-1", "1.0-2"] do
        json = export(Map.put(entry, "repositories", %{"bookworm" => version}))
        assert {:ok, %{records: [record]}} = DebianTracker.read([json])
        record.content_hash
      end

    assert [same, same] = hashes
  end

  test "an export it does not understand is rejected" do
    assert {:error, {:invalid_export, {:entry, "starforge", "CVE-2099-0001", "bookworm"}}} =
             DebianTracker.read([export(%{"status" => "deferred"})])

    assert {:error, {:invalid_export, {:entry, _, _, _}}} =
             DebianTracker.read([export(%{"status" => "resolved"})])

    complete = export(%{"status" => "open"})
    assert {:error, _reason} = DebianTracker.read([binary_slice(complete, 0..-3//1)])
    assert {:error, _reason} = DebianTracker.read([complete, "{}"])
    assert {:error, _reason} = DebianTracker.read(["{}"])
    assert {:error, _reason} = DebianTracker.read([])
  end
end
