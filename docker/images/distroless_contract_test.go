package multiarch

import (
	"archive/tar"
	"bytes"
	"debug/elf"
	"io"
	"os"
	"path"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
)

// forbiddenShellPaths lists shell and busybox executables that must not exist in
// distroless or scratch service images (normalized without a leading slash).
func forbiddenShellPaths() []string {
	return []string{
		"bin/sh",
		"bin/bash",
		"bin/ash",
		"bin/dash",
		"bin/busybox",
		"usr/bin/sh",
		"usr/bin/bash",
		"usr/bin/ash",
		"usr/bin/dash",
		"usr/bin/busybox",
	}
}

func normalizeTarPath(name string) string {
	cleaned := path.Clean("/" + name)
	return strings.TrimPrefix(cleaned, "/")
}

type rootfsSnapshot struct {
	files     map[string]tar.Header
	isELF     map[string]bool
	elfNeeded map[string][]string
}

func configuredExecBin(cfg configDoc) string {
	if len(cfg.Config.Entrypoint) > 0 {
		return cfg.Config.Entrypoint[0]
	}
	if len(cfg.Config.Cmd) > 0 {
		return cfg.Config.Cmd[0]
	}
	return ""
}

func shouldInspectELF(norm, execNorm string) bool {
	if (execNorm != "" && norm == execNorm) ||
		strings.HasPrefix(norm, "app/bin/") ||
		strings.HasPrefix(norm, "app/erts-") ||
		strings.HasPrefix(norm, "usr/local/bin/") ||
		strings.HasPrefix(norm, "usr/local/lib/serviceradar/") ||
		norm == "usr/bin/git" ||
		strings.HasPrefix(norm, "usr/lib/git-core/") {
		return true
	}
	return strings.HasPrefix(norm, "app/lib/") && strings.Contains(path.Base(norm), ".so")
}

func inspectTarELF(t *testing.T, r io.Reader, norm string) (bool, []string) {
	t.Helper()
	var magic [4]byte
	n, err := io.ReadFull(r, magic[:])
	if err != nil && n < 4 {
		return false, nil
	}
	if magic != [4]byte{0x7f, 'E', 'L', 'F'} {
		return false, nil
	}
	rest, err := io.ReadAll(r)
	if err != nil {
		t.Fatalf("read ELF member %s: %v", norm, err)
	}
	raw := make([]byte, 0, 4+len(rest))
	raw = append(raw, magic[:]...)
	raw = append(raw, rest...)

	ef, err := elf.NewFile(bytes.NewReader(raw))
	if err != nil {
		t.Fatalf("parse ELF member %s: %v", norm, err)
	}
	defer func() { _ = ef.Close() }()

	libs, err := ef.ImportedLibraries()
	if err != nil {
		t.Fatalf("read DT_NEEDED for %s: %v", norm, err)
	}
	return true, libs
}

// rootfsFilesAfterLayers replays OCI layer additions and whiteouts to build the set of
// non-directory file/link paths present in the final image rootfs, plus ELF linkage info.
func rootfsFilesAfterLayers(t *testing.T, root string, man manifestDoc, execNorm string) rootfsSnapshot {
	t.Helper()

	snap := rootfsSnapshot{
		files:     map[string]tar.Header{},
		isELF:     map[string]bool{},
		elfNeeded: map[string][]string{},
	}
	for _, layer := range man.Layers {
		if strings.HasSuffix(layer.MediaType, "+zstd") {
			t.Fatalf("layer %s uses unsupported zstd mediaType %q; add zstd decoding so shell checks cannot be bypassed", layer.Digest, layer.MediaType)
		}
		tr, closeFn := openLayerTar(t, blobPath(root, layer.Digest))
		for {
			hdr, err := tr.Next()
			if isTarEOF(err) {
				break
			}
			if err != nil {
				closeFn()
				t.Fatalf("read tar layer %s (%s): %v", layer.Digest, layer.MediaType, err)
			}

			norm := normalizeTarPath(hdr.Name)
			if norm == "" {
				continue
			}

			base := path.Base(norm)
			dir := path.Dir(norm)
			if dir == "." {
				dir = ""
			}

			if base == ".wh..wh..opq" {
				prefix := dir
				if prefix != "" {
					prefix += "/"
				}
				for existing := range snap.files {
					if strings.HasPrefix(existing, prefix) {
						delete(snap.files, existing)
						delete(snap.isELF, existing)
						delete(snap.elfNeeded, existing)
					}
				}
				continue
			}

			if strings.HasPrefix(base, ".wh.") {
				target := strings.TrimPrefix(base, ".wh.")
				if dir != "" {
					target = dir + "/" + target
				}
				delete(snap.files, target)
				delete(snap.isELF, target)
				delete(snap.elfNeeded, target)
				prefix := target + "/"
				for existing := range snap.files {
					if strings.HasPrefix(existing, prefix) {
						delete(snap.files, existing)
						delete(snap.isELF, existing)
						delete(snap.elfNeeded, existing)
					}
				}
				continue
			}

			switch hdr.Typeflag {
			case tar.TypeReg:
				snap.files[norm] = *hdr
				delete(snap.isELF, norm)
				delete(snap.elfNeeded, norm)
				if shouldInspectELF(norm, execNorm) {
					ok, libs := inspectTarELF(t, tr, norm)
					snap.isELF[norm] = ok
					if ok && len(libs) > 0 {
						snap.elfNeeded[norm] = libs
					}
				}
			case tar.TypeSymlink, tar.TypeLink:
				snap.files[norm] = *hdr
				delete(snap.isELF, norm)
				delete(snap.elfNeeded, norm)
			}
		}
		closeFn()
	}

	return snap
}

func validateNonRootUser(user string) string {
	trimmed := strings.TrimSpace(user)
	if trimmed == "" {
		return "Config.User is empty (defaults to root)"
	}

	uidPart, gidPart, hasGid := strings.Cut(trimmed, ":")
	uid, err := strconv.Atoi(uidPart)
	if err != nil || uid <= 0 {
		return "Config.User UID must be a positive numeric non-root ID, got " + strconv.Quote(user)
	}
	if hasGid {
		gid, err := strconv.Atoi(gidPart)
		if err != nil || gid <= 0 {
			return "Config.User GID must be a positive numeric non-root ID, got " + strconv.Quote(user)
		}
	}
	return ""
}

func verifyDistrolessIndex(t *testing.T, name, root string) {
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

		if msg := validateNonRootUser(cfg.Config.User); msg != "" {
			t.Errorf("%s [%s]: %s", name, plat, msg)
		}

		execBin := configuredExecBin(cfg)
		execNorm := ""
		if execBin != "" {
			execNorm = normalizeTarPath(execBin)
		}

		snap := rootfsFilesAfterLayers(t, root, man, execNorm)
		if len(snap.files) == 0 {
			t.Errorf("%s [%s]: no files found in image layers, check cannot prove shell absence", name, plat)
			continue
		}

		for _, shellPath := range forbiddenShellPaths() {
			if hdr, exists := snap.files[shellPath]; exists {
				t.Errorf("%s [%s]: forbidden shell binary /%s found in distroless image (type=%q link=%q)",
					name, plat, shellPath, string(hdr.Typeflag), hdr.Linkname)
			}
		}

		verifyEntrypointAndSharedLibs(t, name, plat, execBin, snap)
	}
}

func verifyEntrypointAndSharedLibs(t *testing.T, name, plat, execBin string, snap rootfsSnapshot) {
	t.Helper()

	if execBin != "" {
		norm := normalizeTarPath(execBin)
		hdr, exists := snap.files[norm]
		if !exists {
			t.Errorf("%s [%s]: entrypoint %q does not exist in image rootfs", name, plat, execBin)
		} else if hdr.Typeflag == tar.TypeReg && !snap.isELF[norm] {
			t.Errorf("%s [%s]: entrypoint %q is not an ELF binary (cannot run without a shell)", name, plat, execBin)
		}
	}

	availableLibs := map[string]struct{}{}
	for p := range snap.files {
		base := path.Base(p)
		if strings.Contains(base, ".so") {
			availableLibs[base] = struct{}{}
		}
	}

	for binPath, libs := range snap.elfNeeded {
		for _, lib := range libs {
			if lib == "linux-vdso.so.1" {
				continue
			}
			if _, ok := availableLibs[lib]; !ok {
				t.Errorf("%s [%s]: ELF binary /%s requires missing shared library %q", name, plat, binPath, lib)
			}
		}
	}
}

func splitCSVEnv(key string) []string {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return nil
	}
	parts := strings.Split(raw, ",")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func TestDistrolessImagesAreNonRootAndShellFree(t *testing.T) {
	indexes := splitCSVEnv("DISTROLESS_INDEXES")
	if len(indexes) == 0 {
		t.Fatal("DISTROLESS_INDEXES env var is empty; refusing to silently pass")
	}

	for _, idx := range indexes {
		root := os.Getenv(idx)
		if root == "" {
			t.Errorf("env %s is not set; BUILD rule and test disagree on index list", idx)
			continue
		}
		t.Run(idx, func(t *testing.T) {
			verifyDistrolessIndex(t, idx, resolve(t, root))
		})
	}
}

func TestEveryMultiArchIndexIsClassifiedForDistroless(t *testing.T) {
	all := splitCSVEnv("ALL_MULTIARCH_INDEXES")
	if len(all) == 0 {
		t.Fatal("ALL_MULTIARCH_INDEXES env var is empty; refusing to silently pass")
	}

	seen := map[string]string{}
	register := func(bucket string, items []string) {
		for _, item := range items {
			if prev, dup := seen[item]; dup {
				t.Errorf("image %s appears in both %s and %s", item, prev, bucket)
			}
			seen[item] = bucket
		}
	}

	register("DISTROLESS_INDEXES", splitCSVEnv("DISTROLESS_INDEXES"))
	register("SHELL_EXCEPTION_INDEXES", splitCSVEnv("SHELL_EXCEPTION_INDEXES"))
	register("PENDING_DISTROLESS_INDEXES", splitCSVEnv("PENDING_DISTROLESS_INDEXES"))

	allSet := map[string]struct{}{}
	for _, item := range all {
		allSet[item] = struct{}{}
		if _, ok := seen[item]; !ok {
			t.Errorf("image %s is in _MULTIARCH_INDEXES but not classified in _DISTROLESS_INDEXES, _SHELL_EXCEPTION_INDEXES, or _PENDING_DISTROLESS_INDEXES", item)
		}
	}
	for item, bucket := range seen {
		if _, ok := allSet[item]; !ok {
			t.Errorf("image %s in %s is not in _MULTIARCH_INDEXES", item, bucket)
		}
	}
}
