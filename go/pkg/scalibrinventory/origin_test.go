/*
 * Copyright 2026 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package scalibrinventory

import (
	"bytes"
	"database/sql"
	"encoding/binary"
	"encoding/hex"
	"maps"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/pierrec/lz4/v4"
	"github.com/ulikunitz/xz"

	"github.com/carverauto/serviceradar/go/pkg/endpointinventory"
)

// Every fixture below is invented: names, maintainers, repositories and key ids.

func TestScanReportsTheOriginOfDebPackages(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), strings.Join([]string{
		"Package: synth-tools", "Status: install ok installed", "Architecture: amd64", "Version: 1.2.3-1",
		"Maintainer: Example Maintainers <pkg@example.com>", "Origin: Example",
		"Description: synthetic tools", " with a continuation line", "",
		"Package: vendor-agent", "Status: install ok installed", "Architecture: amd64", "Version: 4.5.6",
		"Maintainer: Vendor Packaging <packages@vendor.example.com>", "",
		"Package: local-build", "Status: install ok installed", "Architecture: all", "Version: 0.1", "",
	}, "\n"))
	lists := filepath.Join(root, "var/lib/apt/lists")
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable_main_binary-amd64_Packages"),
		aptList("synth-tools", "1.2.2-1")+aptList("synth-tools", "1.2.3-1"))
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable-updates_main_binary-amd64_Packages"),
		aptList("synth-tools", "1.2.3-1"))
	// apt escapes a '_' of the address, because it turns every '/' into one.
	writeTestFile(t, filepath.Join(lists, "apt.vendor.example.com_repo%5fstable_dists_stable_main_binary-amd64_Packages.gz"),
		gzipped(t, aptList("vendor-agent", "4.5.6")))
	// A flat archive, whose Release file is in the folder of its list.
	writeTestFile(t, filepath.Join(lists, "repo.example.net_apt_._Packages"), aptList("synth-tools", "1.2.3-1"))
	writeTestFile(t, filepath.Join(lists, "repo.example.net_apt_._Release"),
		"Origin: Example Vendor\nLabel: Example Vendor Tools\nSuite: ./\n")
	// Release files are not package lists, though they name files of the archive.
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable_InRelease"), strings.Join([]string{
		"-----BEGIN PGP SIGNED MESSAGE-----", "Hash: SHA512", "",
		"Origin: Example", "Label: Example", "Suite: stable", "Codename: synthetic",
		"SHA256:", " 0000 1234 main/binary-amd64/Packages", "-----BEGIN PGP SIGNATURE-----", "", "c3ludGhldGlj",
		"-----END PGP SIGNATURE-----", "",
	}, "\n"))
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable-updates_Release"),
		"Origin: Example\nLabel: Example Updates\nSuite: stable-updates\n")

	got := scannedOrigins(t, root)

	requireOrigins(t, got, map[string]map[string]string{
		"synth-tools": {
			"evidence_version": "1",
			"deb_maintainer":   "Example Maintainers <pkg@example.com>",
			"deb_origin":       "Example",
			"apt_source": "deb.example.org/debian/dists/stable-updates/main\n" +
				"deb.example.org/debian/dists/stable/main\nrepo.example.net/apt",
			"apt_origin": "Example\nExample Vendor",
			"apt_label":  "Example\nExample Updates\nExample Vendor Tools",
		},
		"vendor-agent": {
			"evidence_version": "1",
			"deb_maintainer":   "Vendor Packaging <packages@vendor.example.com>",
			"apt_source":       "apt.vendor.example.com/repo_stable/dists/stable/main",
		},
		// Collected, and nothing was found: not the same as not collected.
		"local-build": {"evidence_version": "1"},
	})
}

func TestScanReportsTheOriginOfRPMPackages(t *testing.T) {
	root := t.TempDir()
	writeRPMDatabase(t, filepath.Join(root, "var/lib/rpm/rpmdb.sqlite"),
		rpmTestHeader(
			rpmStringTag(rpmTagName, "synth-libs"), rpmStringTag(rpmTagVersion, "2.0.1"), rpmStringTag(rpmTagRelease, "3.el9"),
			rpmStringTag(rpmTagVendor, "Example Linux Project"), rpmStringTag(rpmTagPackager, "Example Build System <build@example.org>"),
			rpmStringTag(rpmTagArch, "x86_64"),
			rpmBinaryTag(rpmTagRSAHeader, openPGPPacket(v4Signature(
				subpacket(33, mustHex(t, "04"+"000000000000000000000000"+"0a1b2c3d4e5f6071")),
				issuerKeyID("0a1b2c3d4e5f6071"),
			))),
		),
		rpmTestHeader(
			rpmStringTag(rpmTagName, "unsigned-tool"), rpmStringTag(rpmTagVersion, "0.9"), rpmStringTag(rpmTagRelease, "1"),
			rpmStringTag(rpmTagArch, "noarch"),
		),
	)

	got := scannedOrigins(t, root)

	requireOrigins(t, got, map[string]map[string]string{
		"synth-libs": {
			"evidence_version":        "1",
			"rpm_vendor":              "Example Linux Project",
			"rpm_packager":            "Example Build System <build@example.org>",
			"signing_key_id":          "0A1B2C3D4E5F6071",
			"signing_key_fingerprint": "0000000000000000000000000A1B2C3D4E5F6071",
		},
		"unsigned-tool": {"evidence_version": "1"},
	})
}

func TestScanReportsTheRepositoryTagOfAPKPackages(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "lib/apk/db/installed"), strings.Join([]string{
		"P:synth-agent", "V:3.1.0-r0", "A:x86_64", "",
		"P:synth-base", "V:1.0-r4", "A:x86_64", "",
		"P:synth-extra", "V:2.0-r1", "A:x86_64", "",
		"P:synth-mirror", "V:1.1-r0", "A:x86_64", "",
		"P:synth-noted", "V:1.2-r0", "A:x86_64", "",
		"P:synth-hostonly", "V:1.3-r0", "A:x86_64", "",
		"P:synth-local", "V:1.4-r0", "A:x86_64", "", "",
	}, "\n"))
	writeTestFile(t, filepath.Join(root, "etc/apk/world"), strings.Join([]string{
		"synth-base", "synth-agent@vendor>=3.0", "synth-extra@unknown", "!synth-conflict@other",
		"synth-mirror@mirror", "synth-noted@noted", "synth-hostonly@hostonly", "synth-local@local", "",
	}, "\n"))
	writeTestFile(t, filepath.Join(root, "etc/apk/repositories"), strings.Join([]string{
		"# synthetic", "https://dl.example.org/alpine/v3.99/main",
		"@other https://dl.example.org/alpine/edge/community",
		"@mirror https://mirror.example.com/alpine/edge/community?token=synthetic",
		"@noted https://dl.example.org/alpine/edge/main#synthetic note",
		"@hostonly https://user:synthetic@repo.example.com/",
		"@local /var/cache/apk/extras/",
		"",
	}, "\n"))
	// The tag is an alias: the repository is the last segment of the address it names.
	writeTestFile(t, filepath.Join(root, "etc/apk/repositories.d/vendor.list"),
		"@vendor https://dl.example.org/alpine/edge/testing/\n")

	got := scannedOrigins(t, root)

	requireOrigins(t, got, map[string]map[string]string{
		"synth-agent":    {"evidence_version": "1", "apk_repository_tag": "testing"},
		"synth-base":     {"evidence_version": "1"},
		"synth-extra":    {"evidence_version": "1"},
		"synth-mirror":   {"evidence_version": "1", "apk_repository_tag": "community"},
		"synth-noted":    {"evidence_version": "1", "apk_repository_tag": "main"},
		"synth-hostonly": {"evidence_version": "1"},
		"synth-local":    {"evidence_version": "1", "apk_repository_tag": "extras"},
	})
}

func TestScanReadsCompressedAndFlatRootAptLists(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-tools"))
	lists := filepath.Join(root, "var/lib/apt/lists")
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable_main_binary-amd64_Packages.lz4"),
		lz4Compressed(t, aptList("synth-tools", "1.2.3-1")))
	writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable-backports_main_binary-amd64_Packages.xz"),
		xzCompressed(t, aptList("synth-tools", "1.2.3-1")))
	// A flat archive at the root of a host keeps its Release file next to its list.
	writeTestFile(t, filepath.Join(lists, "repo.example.com_Packages"), aptList("synth-tools", "1.2.3-1"))
	writeTestFile(t, filepath.Join(lists, "repo.example.com_InRelease"),
		"Origin: Example Root\nLabel: Example Root Label\nSuite: ./\n")

	got := scannedOrigins(t, root)

	requireOrigins(t, got, map[string]map[string]string{
		"synth-tools": {
			"evidence_version": "1",
			"apt_source": "deb.example.org/debian/dists/stable-backports/main\n" +
				"deb.example.org/debian/dists/stable/main\nrepo.example.com",
			"apt_origin": "Example Root",
			"apt_label":  "Example Root Label",
		},
	})
}

// Evidence that could not be read is not reported as evidence that was read and
// found nothing.
func TestScanReportsNoOriginWhenItCannotBeRead(t *testing.T) {
	root := t.TempDir()
	writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-tools"))
	lists := filepath.Join(root, "var/lib/apt/lists")
	if err := os.MkdirAll(lists, 0o755); err != nil {
		t.Fatal(err)
	}
	// A link to itself cannot be followed, also not by root.
	loop := filepath.Join(lists, "deb.example.org_debian_dists_stable_main_binary-amd64_Packages")
	if err := os.Symlink(filepath.Base(loop), loop); err != nil {
		t.Fatal(err)
	}

	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

	requireScannedPackages(t, payload, "synth-tools")
	if got := componentOrigin(payload.SBOM.Components[0]); len(got) != 0 {
		t.Fatalf("origin = %v, want none", got)
	}
	if payload.Metadata[metadataOriginErrorKey] == nil {
		t.Fatalf("metadata = %v, want an origin error", payload.Metadata)
	}
}

func TestScanReportsNoOriginWhenAptListsCannotBeRead(t *testing.T) {
	for name, prepare := range map[string]func(t *testing.T, lists string){
		"unreadable lists folder": func(t *testing.T, lists string) {
			t.Helper()
			if err := os.MkdirAll(filepath.Dir(lists), 0o755); err != nil {
				t.Fatal(err)
			}
			if err := os.Symlink(filepath.Base(lists), lists); err != nil {
				t.Fatal(err)
			}
		},
		"list in an unreadable compression": func(t *testing.T, lists string) {
			t.Helper()
			writeTestFile(t, filepath.Join(lists, "deb.example.org_debian_dists_stable_main_binary-amd64_Packages.zst"),
				"not decompressed")
		},
	} {
		t.Run(name, func(t *testing.T) {
			root := t.TempDir()
			writeTestFile(t, filepath.Join(root, "var/lib/dpkg/status"), dpkgStatus("synth-tools"))
			prepare(t, filepath.Join(root, "var/lib/apt/lists"))

			payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })

			requireScannedPackages(t, payload, "synth-tools")
			if got := componentOrigin(payload.SBOM.Components[0]); len(got) != 0 {
				t.Fatalf("origin = %v, want none", got)
			}
			if payload.Metadata[metadataOriginErrorKey] == nil {
				t.Fatalf("metadata = %v, want an origin error", payload.Metadata)
			}
		})
	}
}

func TestSigningKeyOfAnOpenPGPSignature(t *testing.T) {
	v4Fingerprint, _ := hex.DecodeString("04" + "00112233445566778899aabb" + "8899aabbccddeeff")
	v6Fingerprint, _ := hex.DecodeString("06" + "1122334455667788" + strings.Repeat("00", 24))
	v3, _ := hex.DecodeString("03" + "05" + "00" + "61000000" + "fedcba9876543210" + "0108")
	const v4FingerprintHex = "00112233445566778899AABB8899AABBCCDDEEFF"

	for name, test := range map[string]struct {
		packet []byte
		want   openPGPKey
	}{
		"version 3":                   {openPGPPacket(v3), openPGPKey{id: "FEDCBA9876543210"}},
		"issuer in the unhashed area": {openPGPPacket(v4Signature(nil, issuerKeyID("0123456789abcdef"))), openPGPKey{id: "0123456789ABCDEF"}},
		"issuer in the hashed area":   {openPGPPacket(v4Signature(issuerKeyID("0123456789abcdef"), nil)), openPGPKey{id: "0123456789ABCDEF"}},
		"issuer and its fingerprint": {
			openPGPPacket(v4Signature(subpacket(33, v4Fingerprint), issuerKeyID("8899aabbccddeeff"))),
			openPGPKey{id: "8899AABBCCDDEEFF", fingerprint: v4FingerprintHex},
		},
		"version 4 fingerprint only": {
			openPGPPacket(v4Signature(subpacket(33, v4Fingerprint), nil)),
			openPGPKey{id: "8899AABBCCDDEEFF", fingerprint: v4FingerprintHex},
		},
		"version 6 fingerprint": {
			openPGPPacket(v6Signature(subpacket(33, v6Fingerprint))),
			openPGPKey{id: "1122334455667788", fingerprint: "1122334455667788" + strings.Repeat("00", 24)},
		},
		"old packet format":        {oldFormatPacket(v4Signature(nil, issuerKeyID("0123456789abcdef"))), openPGPKey{id: "0123456789ABCDEF"}},
		"no key named":             {openPGPPacket(v4Signature(nil, nil)), openPGPKey{}},
		"not a signature":          {append([]byte{0xc6, 1}, 4), openPGPKey{}},
		"truncated subpacket area": {openPGPPacket([]byte{4, 0, 1, 8, 0, 40}), openPGPKey{}},
	} {
		t.Run(name, func(t *testing.T) {
			if got := openPGPSigningKey(test.packet); got != test.want {
				t.Fatalf("key = %+v, want %+v", got, test.want)
			}
		})
	}
}

func TestAptListSource(t *testing.T) {
	for name, want := range map[string]string{
		"deb.example.org_debian_dists_stable_main_binary-arm64_Packages":     "deb.example.org/debian/dists/stable/main",
		"repo.example.net_apt_._Packages":                                    "repo.example.net/apt",
		"deb.example.org_debian_dists_stable_main_binary-amd64_Packages.gz":  "deb.example.org/debian/dists/stable/main",
		"deb.example.org_debian_dists_stable_InRelease":                      "",
		"deb.example.org_debian_dists_stable_main_i18n_Translation-en":       "",
		"deb.example.org_debian_dists_stable_main_binary-amd64_Packages.lz4": "deb.example.org/debian/dists/stable/main",
		"deb.example.org_debian_dists_stable_main_binary-amd64_Packages.xz":  "deb.example.org/debian/dists/stable/main",
		"repo.example.com_Packages":                                          "repo.example.com",
		"deb.example.org_debian_dists_stable_main_binary-amd64_Packages.zst": "",
	} {
		got, ok := aptListSource(name)
		if got != want || ok != (want != "") {
			t.Errorf("aptListSource(%q) = %q, %t, want %q", name, got, ok, want)
		}
	}
}

func aptList(name, version string) string {
	return "Package: " + name + "\nVersion: " + version + "\nArchitecture: amd64" +
		"\nDescription: synthetic\n long description\n\n"
}

func lz4Compressed(t *testing.T, body string) string {
	t.Helper()
	var buffer bytes.Buffer
	writer := lz4.NewWriter(&buffer)
	if _, err := writer.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}

	return buffer.String()
}

func xzCompressed(t *testing.T, body string) string {
	t.Helper()
	var buffer bytes.Buffer
	writer, err := xz.NewWriter(&buffer)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := writer.Write([]byte(body)); err != nil {
		t.Fatal(err)
	}
	if err := writer.Close(); err != nil {
		t.Fatal(err)
	}

	return buffer.String()
}

func scannedOrigins(t *testing.T, root string) map[string]map[string]string {
	t.Helper()
	payload := runTestScan(t, func(cfg *Config) { cfg.ScanRoots = []string{root} })
	if payload.SBOM == nil {
		t.Fatalf("scan state = %s/%s, metadata = %v", payload.State, payload.CoverageState, payload.Metadata)
	}
	if payload.Metadata[metadataOriginErrorKey] != nil {
		t.Fatalf("origin error: %v", payload.Metadata[metadataOriginErrorKey])
	}

	origins := map[string]map[string]string{}
	for _, component := range payload.SBOM.Components {
		origins[component.Name] = componentOrigin(component)
	}

	return origins
}

func componentOrigin(component endpointinventory.CycloneDXComponent) map[string]string {
	origin := map[string]string{}
	for _, property := range component.Properties {
		if field, ok := strings.CutPrefix(property.Name, endpointinventory.OriginPropertyPrefix); ok {
			origin[field] = property.Value
		}
	}

	return origin
}

func requireOrigins(t *testing.T, got, want map[string]map[string]string) {
	t.Helper()
	if len(got) != len(want) {
		t.Fatalf("origins = %v, want %v", got, want)
	}
	for name, origin := range want {
		if !maps.Equal(got[name], origin) {
			t.Errorf("origin of %s = %v, want %v", name, got[name], origin)
		}
	}
}

type rpmTestTag struct {
	tag, kind uint32
	count     uint32
	data      []byte
}

func rpmStringTag(tag uint32, value string) rpmTestTag {
	return rpmTestTag{tag: tag, kind: rpmTypeString, count: 1, data: append([]byte(value), 0)}
}

func rpmBinaryTag(tag uint32, value []byte) rpmTestTag {
	return rpmTestTag{tag: tag, kind: rpmTypeBinary, count: uint32(len(value)), data: value}
}

// rpmTestHeader builds a header without an immutable region, as rpm wrote them
// before version 4, which every rpm database reader still reads.
func rpmTestHeader(tags ...rpmTestTag) []byte {
	var index, data []byte
	for _, tag := range tags {
		index = binary.BigEndian.AppendUint32(index, tag.tag)
		index = binary.BigEndian.AppendUint32(index, tag.kind)
		index = binary.BigEndian.AppendUint32(index, uint32(len(data)))
		index = binary.BigEndian.AppendUint32(index, tag.count)
		data = append(data, tag.data...)
	}

	header := binary.BigEndian.AppendUint32(nil, uint32(len(tags)))
	header = binary.BigEndian.AppendUint32(header, uint32(len(data)))

	return append(append(header, index...), data...)
}

func writeRPMDatabase(t *testing.T, path string, headers ...[]byte) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatal(err)
	}
	// The SQLite driver is registered by the rpm reader of osv-scalibr.
	database, err := sql.Open("sqlite", path)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = database.Close() }()
	if _, err := database.ExecContext(t.Context(), "CREATE TABLE Packages (hnum INTEGER PRIMARY KEY AUTOINCREMENT, blob BLOB NOT NULL)"); err != nil {
		t.Fatal(err)
	}
	for _, header := range headers {
		if _, err := database.ExecContext(t.Context(), "INSERT INTO Packages (blob) VALUES (?)", header); err != nil {
			t.Fatal(err)
		}
	}
}

func mustHex(t *testing.T, value string) []byte {
	t.Helper()
	decoded, err := hex.DecodeString(value)
	if err != nil {
		t.Fatal(err)
	}

	return decoded
}

func subpacket(kind byte, value []byte) []byte {
	return append([]byte{byte(len(value) + 1), kind}, value...)
}

func issuerKeyID(keyID string) []byte {
	value, err := hex.DecodeString(keyID)
	if err != nil {
		panic(err)
	}

	return subpacket(16, value)
}

// v4Signature is a version 4 RSA signature body with the given subpacket areas.
func v4Signature(hashed, unhashed []byte) []byte {
	body := []byte{4, 0, 1, 8}
	body = binary.BigEndian.AppendUint16(body, uint16(len(hashed)))
	body = append(body, hashed...)
	body = binary.BigEndian.AppendUint16(body, uint16(len(unhashed)))
	body = append(body, unhashed...)

	return append(body, 0xab, 0xcd, 0, 8, 0xff)
}

func v6Signature(hashed []byte) []byte {
	body := []byte{6, 0, 27, 8}
	body = binary.BigEndian.AppendUint32(body, uint32(len(hashed)))
	body = append(body, hashed...)
	body = binary.BigEndian.AppendUint32(body, 0)

	return append(body, 0xab, 0xcd)
}

// openPGPPacket wraps a signature body in a new-format packet header.
func openPGPPacket(body []byte) []byte {
	return append([]byte{0xc2, byte(len(body))}, body...)
}

// oldFormatPacket wraps a signature body in an old-format header with a two-byte length.
func oldFormatPacket(body []byte) []byte {
	return append([]byte{0x89, 0, byte(len(body))}, body...)
}
