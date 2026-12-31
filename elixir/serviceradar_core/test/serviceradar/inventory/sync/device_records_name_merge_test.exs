defmodule ServiceRadar.Inventory.Sync.DeviceRecordsNameMergeTest do
  @moduledoc """
  Two updates for one device in one sync batch are merged before the upsert
  (in `DeviceRecords.build_device_upsert_records/2` and
  `DeviceRecords.merge_records_by_uid/1`), so the upsert's ranked `name` decision
  never sees the earlier one. The merge must therefore apply the same rule: an
  address-fallback name never replaces an observed name, a link-local address
  names nothing, and the same source's fallback follows its own address.
  """
  use ExUnit.Case, async: true

  alias ServiceRadar.Inventory.Sync.DeviceRecords
  alias ServiceRadar.Inventory.Sync.Normalize

  @timestamp ~U[2026-11-17 12:00:00Z]

  for path <- [:one_build, :merge_by_uid] do
    @path path

    test "#{path}: a hostname-less update keeps the observed name, in either order" do
      observed = %{"ip" => "192.0.2.20", "hostname" => "ap-01", "source" => "mapper"}
      sighting = %{"ip" => "192.0.2.20", "source" => "netprobe-census"}

      assert merged_name(@path, [observed, sighting]) == {"ap-01", "ap-01"}
      assert merged_name(@path, [sighting, observed]) == {"ap-01", "ap-01"}
    end

    test "#{path}: a link-local sighting does not replace an address-fallback name" do
      assert merged_name(@path, [
               %{"ip" => "192.0.2.21", "source" => "netprobe-census"},
               %{"ip" => "fe80::1", "source" => "netprobe-census"}
             ]) == {"192.0.2.21", nil}
    end

    test "#{path}: the same source's address fallback follows its address" do
      # A usable IPv4 is strictly stronger than any IPv6, so it becomes the primary.
      assert merged_name(@path, [
               %{"ip" => "2001:db8::22", "source" => "netprobe-census"},
               %{"ip" => "192.0.2.22", "source" => "netprobe-census"}
             ]) == {"192.0.2.22", nil}
    end

    test "#{path}: an equally strong later address keeps the primary and its fallback name" do
      # Equal rank never replaces the primary, so the name stays on the kept address.
      assert merged_name(@path, [
               %{"ip" => "192.0.2.22", "source" => "netprobe-census"},
               %{"ip" => "198.51.100.22", "source" => "netprobe-census"}
             ]) == {"192.0.2.22", nil}
    end
  end

  test "merge_records_by_uid updates provenance tag and clears hostname on fallback_to_primary" do
    [fallback] =
      DeviceRecords.build_device_upsert_records(
        [
          {Normalize.normalize_update(%{"ip" => "192.0.2.23", "source" => "netprobe-census"}),
           "sr:fb"}
        ],
        @timestamp
      )

    # Simulate an existing fallback record whose primary moves to link-local (or carries stale hostname).
    [link_local] =
      DeviceRecords.build_device_upsert_records(
        [
          {Normalize.normalize_update(%{"ip" => "fe80::1", "source" => "netprobe-census"}),
           "sr:fb"}
        ],
        @timestamp
      )

    unaddressed_fallback = %{fallback | ip: nil, hostname: "stale-host"}

    [merged_link_local] = DeviceRecords.merge_records_by_uid([unaddressed_fallback, link_local])
    assert merged_link_local.name == nil
    assert merged_link_local.hostname == nil
    refute Map.has_key?(merged_link_local.attribute_provenance, "name")

    [routable] =
      DeviceRecords.build_device_upsert_records(
        [{Normalize.normalize_update(%{"ip" => "198.51.100.23", "source" => "sweep"}), "sr:fb"}],
        @timestamp
      )

    [merged_routable] =
      DeviceRecords.merge_records_by_uid([%{fallback | hostname: "stale-host"}, routable])

    assert merged_routable.name == "192.0.2.23"
    assert merged_routable.hostname == nil

    assert merged_routable.attribute_provenance["name"] == %{
             "source" => "netprobe-census",
             "strength" => 1
           }
  end

  test "merge_records_by_uid deep-merges dpi and passive_fingerprint maps across protocols" do
    first =
      Normalize.normalize_update(%{
        "ip" => "192.0.2.30",
        "source" => "passive-netprobe",
        "metadata" => %{
          "dpi.dns.count" => "2",
          "dpi.dns.confidence" => "0.95",
          "dpi.dns.last_observed_at" => "2026-06-01T10:05:00Z",
          "passive_fingerprint.tcp.signature" => "64240:64:1:60:M1460,S,T,N,W7",
          "passive_fingerprint.tcp.os_family" => "linux",
          "passive_fingerprint.recog.http.product" => "nginx"
        }
      })

    second =
      Normalize.normalize_update(%{
        "ip" => "192.0.2.30",
        "source" => "passive-netprobe",
        "metadata" => %{
          "dpi.dns.count" => "3",
          "dpi.dns.last_observed_at" => "2026-06-01T10:00:00Z",
          "dpi.gnmi.candidate.count" => "1",
          "dpi.gnmi.candidate.confidence" => "0.70",
          "dpi.gnmi.candidate.last_observed_at" => "2026-06-01T10:06:00Z",
          "passive_fingerprint.os.name" => "Ubuntu",
          "passive_fingerprint.os.family" => "Linux",
          "passive_fingerprint.recog.ssh.product" => "OpenSSH"
        }
      })

    [rec1] = DeviceRecords.build_device_upsert_records([{first, "sr:vis"}], @timestamp)
    [rec2] = DeviceRecords.build_device_upsert_records([{second, "sr:vis"}], @timestamp)
    [merged] = DeviceRecords.merge_records_by_uid([rec1, rec2])

    assert merged.metadata["dpi"]["dns"] == %{
             "count" => 3,
             "confidence" => 0.95,
             "last_observed_at" => "2026-06-01T10:05:00Z"
           }

    assert merged.metadata["dpi"]["gnmi.candidate"] == %{
             "count" => 1,
             "confidence" => 0.7,
             "last_observed_at" => "2026-06-01T10:06:00Z"
           }

    assert merged.metadata["passive_fingerprint"]["tcp"]["signature"] ==
             "64240:64:1:60:M1460,S,T,N,W7"

    assert merged.metadata["passive_fingerprint"]["os"]["name"] == "Ubuntu"
    assert merged.metadata["passive_fingerprint"]["os"]["family"] == "Linux"

    assert merged.metadata["passive_fingerprint"]["recog"] == %{
             "http" => %{"product" => "nginx"},
             "ssh" => %{"product" => "OpenSSH"}
           }
  end

  # :one_build is a census snapshot: every binding for one device in one
  # build_device_upsert_records call. :merge_by_uid builds each update alone
  # and folds the records afterwards, as a later uid remap does.
  defp merged_name(path, raw_updates) do
    resolved = Enum.map(raw_updates, &{Normalize.normalize_update(&1), "sr:device-under-test"})

    [record] =
      case path do
        :one_build ->
          DeviceRecords.build_device_upsert_records(resolved, @timestamp)

        :merge_by_uid ->
          resolved
          |> Enum.flat_map(&DeviceRecords.build_device_upsert_records([&1], @timestamp))
          |> DeviceRecords.merge_records_by_uid()
      end

    {record.name, record.hostname}
  end
end
