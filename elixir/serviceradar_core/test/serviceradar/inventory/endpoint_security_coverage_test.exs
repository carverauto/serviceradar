defmodule ServiceRadar.Inventory.EndpointSecurityCoverageTest do
  use ServiceRadar.DataCase, async: false

  alias ServiceRadar.Actors.SystemActor
  alias ServiceRadar.Infrastructure.Agent
  alias ServiceRadar.Inventory.Device
  alias ServiceRadar.Inventory.EndpointInventoryIngestor
  alias ServiceRadar.Inventory.EndpointSecurityCoverage
  alias ServiceRadar.Inventory.VulnerabilityFeedDefinition
  alias ServiceRadar.Repo

  @moduletag :integration

  @debian %{"name" => "Debian GNU/Linux", "id" => "debian", "version_id" => "12"}
  @macos %{"name" => "macOS", "id" => "macos", "version_id" => "99.1"}

  setup_all do
    ServiceRadar.TestSupport.start_core!()
    :ok
  end

  setup do
    Repo.query!("DELETE FROM platform.vulnerability_feed_definitions")
    {:ok, actor: SystemActor.system(:endpoint_security_coverage_test), now: DateTime.utc_now()}
  end

  defp host!(actor, os, purls) do
    unique = System.unique_integer([:positive])
    agent_id = "coverage-agent-#{unique}"
    now = DateTime.utc_now()

    device =
      Ash.create!(
        Device,
        %{uid: "sr:coverage-#{unique}", type_id: 0, first_seen_time: now, last_seen_time: now},
        action: :create,
        actor: actor
      )

    Ash.create!(
      Agent,
      %{uid: agent_id, name: agent_id, type_id: 0, device_uid: device.uid},
      action: :register_connected,
      actor: actor
    )

    components =
      for {manager, purl} <- purls do
        [_, name, version] = Regex.run(~r{([^/@]+)@([^?]+)}, purl)

        %{
          "type" => "library",
          "name" => name,
          "version" => version,
          "purl" => purl,
          "properties" => [%{"name" => "serviceradar:package_manager", "value" => manager}]
        }
      end

    report = %{
      "schema_version" => "serviceradar.endpoint_inventory.scan.v1",
      "agent_id" => agent_id,
      "scan_id" => "coverage-scan-#{unique}",
      "state" => "scanned",
      "coverage_state" => "complete",
      "last_scan_at" => now,
      "last_successful_scan_at" => now,
      "package_count" => length(components),
      "os" => os,
      "sbom" => %{
        "bomFormat" => "CycloneDX",
        "specVersion" => "1.6",
        "version" => 1,
        "components" => components
      }
    }

    assert {:ok, %{current?: true}} =
             EndpointInventoryIngestor.ingest_report(report,
               actor: actor,
               upload_object: fn _metadata, _data, _opts -> {:ok, %{ok?: true}} end
             )

    device.uid
  end

  defp feed!(actor, provider, feed_key, attrs) do
    VulnerabilityFeedDefinition.upsert!(
      Map.merge(
        %{
          provider: provider,
          feed_key: feed_key,
          display_name: feed_key,
          feed_type: "addon_normalized_advisory_feed",
          enabled: true
        },
        attrs
      ),
      actor: actor
    )
  end

  defp completed(at), do: %{last_success_at: at, metadata: %{"generation" => 3}}

  defp listed!(feed_key, namespace, release, package_name) do
    Repo.query!(
      """
      INSERT INTO platform.distro_security_packages
        (feed_key, namespace, release, package_name, entries, entry_count, content_hash)
      VALUES ($1, $2, $3, $4, '[]', 0, '')
      """,
      [feed_key, namespace, release, package_name]
    )
  end

  test "a distribution follows its feed until the data for its release is complete", context do
    %{actor: actor, now: now} = context

    device =
      host!(actor, @debian, [
        {"dpkg", "pkg:deb/debian/starling@3.2.1-1?distro=bookworm"},
        {"dpkg", "pkg:deb/debian/wren@1.0-2?distro=bookworm"}
      ])

    state = fn -> EndpointSecurityCoverage.for_device(%{actor: actor}, device, now) end
    debian = fn attrs -> feed!(actor, "debian", "debian-security-tracker", attrs) end

    assert state.() == [%{system: "Debian", state: :off}]

    debian.(%{enabled: true})
    assert state.() == [%{system: "Debian", state: :loading}]

    # A run that succeeded without loading a complete set of data.
    debian.(%{last_success_at: now, metadata: %{}})
    assert state.() == [%{system: "Debian", state: :loading}]

    debian.(completed(DateTime.shift(now, hour: -3)))
    listed!("debian-security-tracker", "debian", "trixie", "starling")
    assert state.() == [%{system: "Debian 12", state: :none}]

    listed!("debian-security-tracker", "debian", "bookworm", "starling")
    assert state.() == [%{system: "Debian", state: :ready}]

    debian.(completed(DateTime.shift(now, hour: -49)))
    assert state.() == [%{system: "Debian", state: :loading}]

    debian.(Map.put(completed(now), :enabled, false))
    assert state.() == [%{system: "Debian", state: :off}]
  end

  test "Ubuntu follows its own feed, and a distribution without one is named", context do
    %{actor: actor, now: now} = context
    feed!(actor, "ubuntu", "ubuntu-osv-vex", completed(now))

    ubuntu =
      host!(actor, %{"name" => "Ubuntu", "id" => "ubuntu", "version_id" => "24.04"}, [
        {"dpkg", "pkg:deb/ubuntu/starling@3.2.1-1?distro=noble"}
      ])

    fedora =
      host!(actor, %{"name" => "Fedora Linux", "id" => "fedora", "version_id" => "43"}, [
        {"rpm", "pkg:rpm/fedora/starling@3.2.1-1.fc43?distro=fedora-43"}
      ])

    assert EndpointSecurityCoverage.for_device(%{actor: actor}, ubuntu, now) ==
             [%{system: "Ubuntu", state: :ready}]

    assert EndpointSecurityCoverage.for_device(%{actor: actor}, fedora, now) ==
             [%{system: "Fedora Linux", state: :none}]
  end

  test "a Mac has a state for macOS and one for the software NVD decides", context do
    %{actor: actor, now: now} = context
    feed!(actor, "sofa", "sofa-macos", completed(now))
    feed!(actor, "nvd", "nist-nvd2", %{enabled: false})
    listed!("sofa-macos", "apple", "99", "macos")

    device =
      host!(actor, @macos, [
        {"macos", "pkg:macos/apple/macos@99.1"},
        {"homebrew", "pkg:brew/starling@3.2.1"},
        {"homebrew", "pkg:brew/wren@1.0"}
      ])

    assert EndpointSecurityCoverage.for_device(%{actor: actor}, device, now) == [
             %{system: "Homebrew packages (NVD feed)", state: :off},
             %{system: "macOS", state: :ready}
           ]
  end
end
