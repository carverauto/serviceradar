# Generates package_set_hash_v2.json (next to this file) from core's Elixir
# implementation, which is authoritative. Every input below is invented; never
# add packages exported from a real host. From the repository root:
#
#   elixir go/pkg/endpointinventory/testdata/generate_package_set_hash_v2.exs \
#     . go/pkg/endpointinventory/testdata/package_set_hash_v2.json
#
# package_set_hash_v1.json holds the sha256-v1 vectors this script generated
# before origin evidence existed. It is kept as it is, because core still
# verifies the hashes of agents that upload sha256-v1.
Mix.install([{:jason, "1.4.5"}])

[root, out] = System.argv()
lib = Path.join(root, "elixir/serviceradar_core/lib/serviceradar/inventory")

for f <- ~w(endpoint_inventory_payload.ex package_url.ex endpoint_inventory_package_set.ex) do
  Code.require_file(Path.join(lib, f))
end

alias ServiceRadar.Inventory.EndpointInventoryPackageSet, as: PS

pkg = fn fields -> Map.new(fields, fn {k, v} -> {Atom.to_string(k), v} end) end

cases = [
  {"dpkg_epoch_in_version",
   "A dpkg epoch arrives percent-encoded in the PURL version and raw in the version field. The canonical PURL decodes it once and keeps ':' unescaped.",
   [
     pkg.(name: "zlib1g", version: "1:1.2.13.dfsg-1", architecture: "amd64", manager: "dpkg", ecosystem: "debian",
       purl: "pkg:deb/debian/zlib1g@1%3A1.2.13.dfsg-1?arch=amd64&distro=debian-12"),
     pkg.(name: "libexample2", version: "2:0.9.1-3", architecture: "amd64", manager: "dpkg", ecosystem: "debian",
       purl: "pkg:deb/debian/libexample2@2:0.9.1-3?arch=amd64")
   ]},
  {"plus_raw_and_encoded",
   "'+' raw and as %2B, ':' as %3A. Decoding keeps a raw '+' (it is not a space) and re-encodes it as %2B.",
   [
     pkg.(name: "libwidget++1", version: "4.2.0-7+deb12u1", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/libwidget%2B%2B1@4.2.0-7%2Bdeb12u1?arch=amd64"),
     pkg.(name: "gadget-tools", version: "1.0+b2", architecture: "arm64", manager: "dpkg",
       purl: "pkg:deb/debian/gadget-tools@1.0+b2?arch=arm64"),
     pkg.(name: "sprocket", version: "3:5.1+dfsg-2", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/sprocket@3%3A5.1%2Bdfsg-2?arch=amd64&distro=debian+12")
   ]},
  {"multiple_qualifiers",
   "Several '&'-separated qualifiers, given out of order and with a mixed-case key. The hash line carries a raw '&', which must not be JSON-escaped.",
   [
     pkg.(name: "bash", version: "5.1.8-6.el9", architecture: "x86_64", manager: "rpm", ecosystem: "rpm",
       purl: "pkg:rpm/rpm/bash@5.1.8-6.el9?epoch=0&Distro=el-9&arch=x86_64"),
     pkg.(name: "coreutils", version: "8.32-34.el9", architecture: "aarch64", manager: "rpm",
       purl: "pkg:rpm/rpm/coreutils@8.32-34.el9?distro=el-9&arch=aarch64&repository_url=https%3A%2F%2Fmirror.example.com%2Frepo")
   ]},
  {"missing_purl_fallback",
   "No PURL at all: the canonical PURL is built from the package manager, name, version, and architecture. Ecosystem is not an input.",
   [
     pkg.(name: "tzdata", version: "2024a-0+deb12u1", architecture: "all", manager: "dpkg", ecosystem: "debian"),
     pkg.(name: "busybox", version: "1.36.1-r15", architecture: "x86_64", manager: "apk"),
     pkg.(name: "glibc", version: "2.34-100.el9", architecture: "x86_64", manager: "rpm"),
     pkg.(name: "requests", version: "2.31.0", manager: "pip", ecosystem: "PyPI"),
     pkg.(name: "left-pad", version: "1.3.0", manager: "npm")
   ]},
  {"apk_and_rpm_purls",
   "apk and rpm PURLs, one apk PURL with no namespace that takes the default.",
   [
     pkg.(name: "musl", version: "1.2.4-r2", architecture: "x86_64", manager: "apk",
       purl: "pkg:apk/alpine/musl@1.2.4-r2?arch=x86_64&distro=3.19.1"),
     pkg.(name: "ca-certificates", version: "20240226-r0", architecture: "aarch64", manager: "apk",
       purl: "pkg:apk/ca-certificates@20240226-r0"),
     pkg.(name: "openssl-libs", version: "3.0.7-27.el9", architecture: "x86_64", manager: "rpm",
       purl: "pkg:rpm/rpm/openssl-libs@3.0.7-27.el9?arch=x86_64&epoch=1")
   ]},
  {"arch_qualifier_vs_field",
   "Architecture as a PURL qualifier wins over the field; a field fills a missing qualifier; a field alone becomes the qualifier.",
   [
     pkg.(name: "libalpha", version: "1.0-1", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/libalpha@1.0-1?arch=i386"),
     pkg.(name: "libbeta", version: "2.0-1", architecture: "arm64", manager: "dpkg",
       purl: "pkg:deb/debian/libbeta@2.0-1"),
     pkg.(name: "libgamma", version: "3.0-1", architecture: "armhf", manager: "dpkg"),
     pkg.(name: "libdelta", version: "4.0-1", manager: "dpkg", purl: "pkg:deb/debian/libdelta@4.0-1?arch=s390x")
   ]},
  {"whitespace_and_case",
   "Surrounding whitespace is trimmed from every field; case is kept in fields, lowered in the PURL type, namespace and qualifier keys.",
   [
     pkg.(name: "  Curl  ", version: " 7.88.1-10 ", architecture: " AMD64 ", manager: " DPKG ", ecosystem: " Debian ",
       purl: "  pkg:DEB/Debian/Curl@7.88.1-10?Arch=AMD64  "),
     pkg.(name: "\u00A0nbsp-tool\u00A0", version: "1.0", manager: "apk"),
     pkg.(name: "spaced", version: "1.0", manager: "dpkg", purl: "pkg:generic/%20/spaced@1.0")
   ]},
  {"exact_duplicates",
   "Exact duplicates collapse to one. Two entries that canonicalize to the same PURL also collapse, and the first one in input order wins.",
   [
     pkg.(name: "dup", version: "1.0", architecture: "amd64", manager: "dpkg"),
     pkg.(name: "dup", version: "1.0", architecture: "amd64", manager: "dpkg"),
     pkg.(name: "first-wins", version: "2.0", manager: "dpkg", purl: "pkg:deb/debian/same@2.0"),
     pkg.(name: "second-loses", version: "2.0", manager: "dpkg", purl: "pkg:deb/debian/same@2.0")
   ]},
  {"non_ascii_and_line_separator",
   "A non-ASCII name and a name containing U+2028 and U+2029, which the JSON line keeps raw. HTML-significant characters are not escaped either.",
   [
     pkg.(name: "libcaf\u00E9-\u00FCtil", version: "1.0", architecture: "amd64", manager: "dpkg"),
     pkg.(name: "odd\u2028line\u2029name", version: "0.1", manager: "dpkg"),
     pkg.(name: "angle<b>&amp", version: "1.0", manager: "dpkg"),
     pkg.(name: "ctl\ttab\u007Fdel/slash\"quote\\back", version: "1.0", manager: "dpkg")
   ]},
  {"rightmost_at_and_subpath",
   "The version follows the RIGHTMOST '@', so a raw '@' in the namespace stays in the path. A '#subpath' is kept.",
   [
     pkg.(name: "widget", version: "1.2.3", manager: "npm", purl: "pkg:npm/@acme/widget@1.2.3"),
     pkg.(name: "mod", version: "v1.0.0", manager: "go", purl: "pkg:golang/example.com/mod@v1.0.0#sub/dir"),
     pkg.(name: "trailing-at", version: "9.9", manager: "dpkg", purl: "pkg:deb/debian/trailing-at@")
   ]},
  {"rejected_purl_falls_back",
   "PURLs the parser rejects -- a duplicate qualifier, a broken percent escape, no path -- are replaced by the fallback PURL.",
   [
     pkg.(name: "dupqual", version: "1.0", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/dupqual@1.0?arch=amd64&arch=i386"),
     pkg.(name: "badescape", version: "1.0", manager: "dpkg", purl: "pkg:deb/debian/badescape@1.0%2"),
     pkg.(name: "nopath", version: "1.0", manager: "rpm", purl: "pkg:rpm"),
     pkg.(name: "notapurl", version: "1.0", manager: "rpm", purl: "https://example.com/notapurl")
   ]},
  {"empty_qualifier_values",
   "A qualifier with an empty value or no '=' is dropped. Because the 'arch' key was present, the architecture field does NOT fill it. A whitespace value is kept.",
   [
     pkg.(name: "emptyq", version: "1.0", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/emptyq@1.0?arch=&distro"),
     pkg.(name: "spacevalue", version: "1.0", manager: "dpkg", purl: "pkg:deb/debian/spacevalue@1.0?distro=%20")
   ]},
  {"entries_without_name_or_manager",
   "Entries with no name or no manager are left out of the hash entirely.",
   [
     pkg.(name: "kept", version: "1.0", manager: "dpkg"),
     pkg.(name: "", version: "1.0", manager: "dpkg"),
     pkg.(name: "   ", version: "1.0", manager: "dpkg"),
     pkg.(name: "nomanager", version: "1.0", manager: "")
   ]},
  {"padded_fields_without_purl_qualifier",
   "Padded architecture and manager with no arch qualifier in the PURL. The architecture fills the qualifier trimmed, whether it arrives as a package field or as a CycloneDX property.",
   [
     pkg.(name: "padded-arch", version: "1.0-1", architecture: "  arm64 ", manager: " dpkg ",
       purl: "pkg:deb/debian/padded-arch@1.0-1"),
     pkg.(name: "padded-fallback", version: "2.0", architecture: " x86_64", manager: "rpm ")
   ]},
  {"ecosystem_is_not_an_input",
   "Ecosystem never reaches the CycloneDX anchor core hashes, so it must not change the canonical PURL: a PURL without a namespace keeps none, and a fallback PURL takes its type from the package manager.",
   [
     pkg.(name: "example-requests", version: "2.0.0", manager: "pip", ecosystem: "pypi",
       purl: "pkg:pypi/example-requests@2.0.0"),
     pkg.(name: "example-left-pad", version: "1.0.0", manager: "npm", ecosystem: "npm",
       purl: "pkg:npm/example-left-pad@1.0.0"),
     pkg.(name: "example-widget", version: "3.1-2", architecture: "amd64", manager: "dpkg", ecosystem: "deb",
       purl: "pkg:deb/example-widget@3.1-2"),
     pkg.(name: "example-gem", version: "0.4.1", manager: "gem", ecosystem: "RubyGems")
   ]},
  {"library_paths",
   "The paths of an application library are part of the identity, sorted and without duplicates or blanks. A package without paths hashes as it did before paths existed. Two installed versions of one library are two packages.",
   [
     pkg.(name: "example-left-pad", version: "1.0.0", manager: "npm", purl: "pkg:npm/example-left-pad@1.0.0",
       paths: ["/srv/two/node_modules/example-left-pad/package.json",
               " /srv/one/node_modules/example-left-pad/package.json ",
               "/srv/two/node_modules/example-left-pad/package.json", " "]),
     pkg.(name: "example-left-pad", version: "1.3.0", manager: "npm", purl: "pkg:npm/example-left-pad@1.3.0",
       paths: ["/srv/caf\u00E9 & \"three\"/node_modules/example-left-pad/package.json"]),
     pkg.(name: "example-requests", version: "2.0.0", manager: "pypi", purl: "pkg:pypi/example-requests@2.0.0",
       paths: [" "])
   ]},
  {"origin_evidence",
   "Origin evidence with an evidence version is part of the identity, every field in a fixed order, trimmed, and empty when absent. Evidence that was collected and is empty still hashes, unlike evidence that was not collected. A version of 0 means not collected.",
   [
     pkg.(name: "synth-tools", version: "1.2.3-1", architecture: "amd64", manager: "dpkg",
       purl: "pkg:deb/debian/synth-tools@1.2.3-1?arch=amd64",
       origin: %{"evidence_version" => 1, "deb_maintainer" => " Example Maintainers <pkg@example.com> ",
                 "deb_origin" => "Example",
                 "apt_source" => "deb.example.org/debian/dists/stable-updates/main\ndeb.example.org/debian/dists/stable/main",
                 "apt_origin" => "Example", "apt_label" => "Example\nExample Updates"}),
     pkg.(name: "synth-libs", version: "2.0.1-3.el9", architecture: "x86_64", manager: "rpm",
       purl: "pkg:rpm/example/synth-libs@2.0.1-3.el9?arch=x86_64",
       origin: %{"evidence_version" => 1, "rpm_vendor" => "Example \"Linux\" Project",
                 "rpm_packager" => "Example Build System <build@example.org>", "signing_key_id" => "0A1B2C3D4E5F6071",
                 "signing_key_fingerprint" => "0000000000000000000000000A1B2C3D4E5F6071"}),
     pkg.(name: "synth-agent", version: "3.1.0-r0", architecture: "x86_64", manager: "apk",
       purl: "pkg:apk/alpine/synth-agent@3.1.0-r0?arch=x86_64",
       origin: %{"evidence_version" => 1, "apk_repository_tag" => "vendor"}),
     pkg.(name: "local-build", version: "0.1", architecture: "all", manager: "dpkg",
       origin: %{"evidence_version" => 1, "deb_maintainer" => "  "}),
     pkg.(name: "legacy-tool", version: "5.0-1", architecture: "amd64", manager: "dpkg"),
     pkg.(name: "zero-version", version: "1.0-1", architecture: "amd64", manager: "dpkg",
       origin: %{"evidence_version" => 0, "deb_maintainer" => "Not Collected <none@example.com>"})
   ]}
]

canonical_purl = fn p ->
  case PS.normalize_packages(%{"packages" => [p]}) do
    [n] -> n.purl_canonical
    [] -> nil
  end
end

# The CycloneDX components go/pkg/endpointinventory BuildCycloneDX emits for a
# package, as encoding/json writes them. This is what core actually hashes on
# ingest. The Go test checks BuildCycloneDX against these components, so this
# mirror cannot drift from the producer unnoticed.
evidence = fn
  [] -> nil
  paths -> %{"occurrences" => Enum.map(paths, &%{"location" => &1})}
end

# BuildCycloneDX writes the evidence version and every field that is not blank.
origin_fields = ~w(deb_maintainer deb_origin apt_source apt_origin apt_label rpm_vendor rpm_packager
                   signing_key_id signing_key_fingerprint apk_repository_tag)

origin_properties = fn
  %{"evidence_version" => version} = origin when version > 0 ->
    [%{"name" => "serviceradar:origin_evidence_version", "value" => Integer.to_string(version)}] ++
      for field <- origin_fields,
          value = Map.get(origin, field, ""),
          String.trim(value) != "",
          do: %{"name" => "serviceradar:origin_" <> field, "value" => value}

  _origin ->
    []
end

component = fn p ->
  arch = Map.get(p, "architecture", "")

  props =
    [%{"name" => "serviceradar:package_manager", "value" => Map.get(p, "manager", "")}] ++
      if(arch != "", do: [%{"name" => "serviceradar:architecture", "value" => arch}], else: []) ++
      origin_properties.(Map.get(p, "origin"))

  [{"type", "library"}, {"name", Map.get(p, "name", "")}, {"version", Map.get(p, "version", "")},
   {"purl", Map.get(p, "purl", "")}, {"properties", props},
   {"evidence", evidence.(Map.get(p, "paths", []))}]
  |> Enum.reject(fn {k, v} -> (k in ["version", "purl"] and v == "") or is_nil(v) end)
  |> Map.new()
end

case_json =
  Enum.map(cases, fn {name, note, pkgs} ->
    normalized = PS.normalize_packages(%{"packages" => pkgs})
    hash = PS.server_package_set_hash(normalized, "sha256-v2")
    components = Enum.map(pkgs, component)

    sbom_hash =
      PS.server_package_set_hash(
        PS.normalize_packages(%{"sbom" => %{"components" => components}}),
        "sha256-v2"
      )

    if sbom_hash != hash,
      do: raise("#{name}: CycloneDX hash #{sbom_hash} != packages hash #{hash}")

    %{
      "name" => name,
      "note" => note,
      "packages" => pkgs,
      "components" => components,
      "expected_purls" => Enum.map(pkgs, canonical_purl),
      "expected_package_count" => length(normalized),
      "expected_hash" => hash
    }
  end)

doc = %{
  "description" =>
    "Shared package_set_hash (sha256-v2) vectors. Expected values were generated from the authoritative Elixir implementation (ServiceRadar.Inventory.EndpointInventoryPackageSet); go/pkg/endpointinventory and serviceradar_core both test against this file. Each case carries the packages and the CycloneDX components BuildCycloneDX uploads for them; core must hash both forms to expected_hash, and the Go producer must hash the packages to it and emit exactly those components. All data is invented. The empty set is deliberately absent: core treats it as no hash (nil) while the producer reports a digest, and core never compares the two.",
  "hash_algorithm" => "sha256-v2",
  "cases" => case_json
}

# :unicode_safe keeps the file ASCII except DEL, which Jason never escapes.
json = doc |> Jason.encode!(pretty: true, escape: :unicode_safe) |> String.replace(<<0x7F>>, "\\u007F")
File.write!(out, json <> "\n")

for c <- case_json, do: IO.puts("#{c["name"]}: #{c["expected_package_count"]} #{c["expected_hash"]}")
