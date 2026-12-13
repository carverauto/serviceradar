// Package multiarch verifies that every published OCI image index really carries a native
// binary for each architecture it advertises.
//
// This exists because the shape of an index and the contents of an index can disagree, and
// only the shape is easy to check. An index whose two children are both linux/amd64, or one
// that labels an entry linux/arm64 while its layers hold x86-64 binaries, satisfies
// `docker manifest inspect`, satisfies a "does it have two entries" assertion, and then
// fails on an arm64 node. Both of those were real states of this repository: declaring the
// index targets was not enough, because the images underneath pinned an amd64 base and an
// amd64 rootfs, so the arm64 half was our own aarch64 binaries sitting on an x86-64 Alpine
// userland, published under an amd64 label.
//
// So the assertion here is on the ELF header of the packaged binaries, not on the manifest
// metadata -- the metadata is exactly what was wrong before.
package multiarch

import (
	"archive/tar"
	"debug/elf"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// wantMachine maps an OCI architecture string to the ELF machine its binaries must report.
var wantMachine = map[string]elf.Machine{
	"amd64": elf.EM_X86_64,
	"arm64": elf.EM_AARCH64,
}

// machinesInLayers returns every distinct ELF machine found across an image's layers,
// mapped to one example path, so a failure can name the offending file.
func machinesInLayers(t *testing.T, root string, man manifestDoc) map[elf.Machine]string {
	t.Helper()

	found := map[elf.Machine]string{}
	for _, layer := range man.Layers {
		tr, closeFn := openLayerTar(t, blobPath(root, layer.Digest))
		for {
			hdr, err := tr.Next()
			if isTarEOF(err) {
				break
			}
			if err != nil {
				// A layer that is not a tar is not this test's concern.
				break
			}
			if hdr.Typeflag != tar.TypeReg || hdr.Size < 64 {
				continue
			}
			// debug/elf needs a ReaderAt, so the entry is buffered. Layers here are service
			// binaries and small Alpine packages, not disk images.
			buf, err := io.ReadAll(tr)
			if err != nil {
				break
			}
			ef, err := elf.NewFile(strings.NewReader(string(buf)))
			if err != nil {
				continue // not an ELF file
			}
			if _, seen := found[ef.FileHeader.Machine]; !seen {
				found[ef.FileHeader.Machine] = hdr.Name
			}
			_ = ef.Close()
		}
		closeFn()
	}
	return found
}

func verifyIndex(t *testing.T, name, root string) {
	t.Helper()

	var top indexDoc
	readJSON(t, filepath.Join(root, "index.json"), &top)

	platforms := map[string]string{}
	for i := range top.Manifests {
		d := top.Manifests[i]
		collectPlatforms(t, root, d.Digest, &d, platforms)
	}

	for _, want := range []string{"linux/amd64", "linux/arm64/v8"} {
		if _, ok := platforms[want]; !ok {
			t.Errorf("%s: index does not advertise %s (has %v)", name, want, keys(platforms))
		}
	}

	for plat, digest := range platforms {
		var man manifestDoc
		readJSON(t, blobPath(root, digest), &man)

		var cfg configDoc
		readJSON(t, blobPath(root, man.Config.Digest), &cfg)

		arch := strings.TrimPrefix(plat, "linux/")
		arch, _, _ = strings.Cut(arch, "/")
		if cfg.Architecture != arch {
			t.Errorf("%s [%s]: config declares architecture %q but the index descriptor says %q",
				name, plat, cfg.Architecture, arch)
		}

		want, ok := wantMachine[arch]
		if !ok {
			continue
		}

		machines := machinesInLayers(t, root, man)
		if len(machines) == 0 {
			t.Errorf("%s [%s]: no ELF binary found in any layer, so this entry proves nothing",
				name, plat)
			continue
		}
		for got, example := range machines {
			if got != want {
				t.Errorf("%s [%s]: expected %v binaries but found %v (e.g. %s) -- "+
					"the entry is labelled %s while its contents are not",
					name, plat, want, got, example, arch)
			}
		}
	}
}

func TestMultiArchIndexesCarryNativeBinaries(t *testing.T) {
	// Each entry is an env var set by the BUILD rule to the index's runfiles path.
	for _, env := range strings.Split(os.Getenv("MULTIARCH_INDEXES"), ",") {
		env = strings.TrimSpace(env)
		if env == "" {
			continue
		}
		root := os.Getenv(env)
		if root == "" {
			t.Errorf("env %s is not set; the BUILD rule and this test disagree on the index list", env)
			continue
		}
		t.Run(env, func(t *testing.T) {
			verifyIndex(t, env, resolve(t, root))
		})
	}
}
