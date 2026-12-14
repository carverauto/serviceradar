defmodule ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryMatchGroupsTest do
  use ExUnit.Case, async: true

  alias ServiceRadarWebNGWeb.DeviceLive.EndpointInventoryMatchGroups

  @moduletag :db_free

  test "groups assessments by package with its advisories" do
    assessments = [
      assessment("assessment-starling-a", "pkg-starling", "starling-fetch", "CVE-2099-4101"),
      assessment("assessment-starling-b", "pkg-starling", "starling-fetch", "CVE-2099-4102"),
      assessment("assessment-moonbeam", "pkg-moonbeam", "moonbeam", "CVE-2099-4201")
    ]

    groups = EndpointInventoryMatchGroups.group(assessments)

    assert groups |> Enum.map(& &1.package_name) |> Enum.sort() == ["moonbeam", "starling-fetch"]

    starling = Enum.find(groups, &(&1.package_name == "starling-fetch"))
    assert starling.advisory_count == 2
    assert starling.cve_ids == ["CVE-2099-4102", "CVE-2099-4101"]
    assert Enum.map(starling.sources, & &1.provider) == ["ubuntu"]

    first = Enum.find(starling.advisories, &(&1.cve_id == "CVE-2099-4101"))
    assert first.primary.authority == "ubuntu:USN-2099-4101-1"
    assert first.primary.provider == "ubuntu"
  end

  test "finds a group by package key or assessment id" do
    assessment =
      assessment(
        "assessment-quartz",
        "pkg-quartz",
        "quartz",
        "CVE-2099-4301"
      )

    [group] = EndpointInventoryMatchGroups.group([assessment])

    assert EndpointInventoryMatchGroups.find([group], group.id).id == group.id
    assert EndpointInventoryMatchGroups.find([group], "assessment-quartz").id == group.id
    assert EndpointInventoryMatchGroups.find([group], "missing") == nil
  end

  defp assessment(id, package_ref, name, cve) do
    %{
      id: id,
      endpoint_package_ref: package_ref,
      cve_id: cve,
      advisory_id: cve,
      status: "active",
      assessment: "confirmed",
      disposition: "affected",
      authority: "ubuntu:USN-#{String.trim_leading(cve, "CVE-")}-1",
      applicability_reason: "exact distro package range",
      freshness: "fresh",
      provider: "ubuntu",
      feed_key: "ubuntu-usn",
      package_name: name,
      package_manager: "dpkg",
      package_release: "fixture-series",
      installed_version: "3.2.1-1ubuntu99.7",
      fixed_version: "3.2.1-1ubuntu99.8",
      severity: "high",
      cvss_score: 7.5,
      kev: false,
      exploit_available: false
    }
  end
end
