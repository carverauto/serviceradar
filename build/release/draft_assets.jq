# The two live GitHub API reads use this same filter. Only the package
# publisher's files must be stable while parallel jobs attach their outputs.
def installer:
  test("^serviceradar-.*[.](deb|rpm|pkg|msi)$")
  or test("^(serviceradar-agent|terraform-provider-serviceradar)_.*_linux_[a-z0-9]+[.]tar[.]gz$")
  or test("^serviceradar-compose-.*[.]tar[.]gz$")
  or endswith(".spk");

def package_file:
  . == "SHA256SUMS" or . == "SHA256SUMS.sigstore.json"
  or startswith("serviceradar-agent-release-manifest.")
  or startswith("docs-bundle-")
  or (startswith("serviceradar-agent_") and endswith(".provenance.json"))
  or (rtrimstr(".sha256") | installer);

def positive_integer: type == "number" and . > 0 and . == floor;

def validated:
  .[0].name as $name
  | if length != 1 or (.[0].size | positive_integer | not) then
      error("Missing or duplicate required release asset, or empty file: \($name)")
    elif (.[0].id | positive_integer | not) or
         (.[0].digest != null and (.[0].digest | test("^[a-z0-9]+:[0-9a-fA-F]+$") | not)) then
      error("Invalid release asset metadata for \($name)")
    else .[0] | {name, id, size, digest} end;

env.VERSION as $version
| env.PRERELEASE as $pre
| env.MACOS_RESULT as $macos_result
| if ($version | length) == 0 or .tag_name != ("v" + $version) or .tag_name != env.RELEASE_TAG
     or .draft != true or ($pre != "false" and $pre != "true") or .prerelease != ($pre == "true")
  then error("Draft release or prerelease mode changed for \(env.RELEASE_TAG)") else . end
| if ($macos_result != "success" and $macos_result != "failure"
      and $macos_result != "cancelled" and $macos_result != "skipped")
  then error("Invalid macOS job result for \(env.RELEASE_TAG): \($macos_result)") else . end
| (if $pre == "false" and ($version | test("^[0-9]+[.][0-9]+[.][0-9]+$"))
   then "ServiceRadar-\($version)-0001.spk" else null end) as $spk
| (if $macos_result == "success"
   then "serviceradar-agent_\($version)_darwin_arm64.pkg" else null end) as $mac_pkg
| (if $macos_result == "success"
   then "serviceradar-agent_\($version)_darwin_arm64.provenance.json" else null end) as $mac_prov
| [.assets[] | select(.name | package_file)] | group_by(.name) | map(validated)
| map(.name) as $names
| [$names[] | select(rtrimstr(".sha256") | endswith(".spk") and . != $spk)] as $extra
| if ($extra | length) != 0 then error("Unexpected Synology release assets: \($extra)") else . end
| [$names[] | select(
    (rtrimstr(".sha256") | endswith(".pkg") and . != $mac_pkg)
    or (endswith(".provenance.json")
        and . != "serviceradar-agent_\($version)_windows_amd64.provenance.json"
        and . != "serviceradar-agent_\($version)_windows_arm64.provenance.json"
        and . != $mac_prov)
  )] as $extra_mac
| if ($extra_mac | length) != 0 then error("Unexpected macOS or provenance release assets: \($extra_mac)") else . end
| ([
    "SHA256SUMS", "SHA256SUMS.sigstore.json",
    "serviceradar-agent-release-manifest.json", "serviceradar-agent-release-manifest.sig",
    "docs-bundle-\($version).tar", "serviceradar-compose-\($version).tar.gz",
    ("amd64", "arm64" | . as $arch |
      "serviceradar-agent_\($version)_\($arch).deb",
      "serviceradar-agent_\($version)_linux_\($arch).tar.gz",
      "terraform-provider-serviceradar_\($version)_linux_\($arch).tar.gz",
      "serviceradar-agent_\($version)_windows_\($arch).msi",
      "serviceradar-agent_\($version)_windows_\($arch).provenance.json"),
    (if $mac_pkg then $mac_pkg, $mac_prov else empty end),
    (if $spk then $spk, ($spk + ".sha256") else empty end)
  ] - $names) as $missing
| if ($missing | length) != 0 then error("Missing or duplicate required release asset: \($missing)") else . end
| reduce ("x86_64", "aarch64") as $arch (.;
    if ([$names[] | select(startswith("serviceradar-agent-") and endswith(".\($arch).rpm"))] | length) != 1
    then error("Missing or duplicate agent RPM for \($arch)") else . end)
| ([$names[] | select(installer) | . + ".sha256"] - $names) as $unchecked
| if ($unchecked | length) != 0
  then error("Release assets published without a .sha256 sidecar: \($unchecked)") else . end
| ([$names[] | select(endswith(".sha256")) | rtrimstr(".sha256")] - $names) as $orphans
| if ($orphans | length) != 0
  then error("Orphaned .sha256 sidecars without release assets: \($orphans)") else . end
