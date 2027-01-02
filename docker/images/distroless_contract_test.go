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

const (
	maxSymlinkHops = 40
	nifSuffix      = ".so"
)

type elfInfo struct {
	needed  []string
	rpath   []string
	runpath []string
	soname  string
	machine elf.Machine
}

var requiredImageBinaries = map[string][]string{
	"core_elx_image_multiarch": {"usr/local/bin/serviceradar-cue-eval"},
}

func expectedELFMachine(architecture string) (elf.Machine, bool) {
	switch architecture {
	case "amd64":
		return elf.EM_X86_64, true
	case "arm64":
		return elf.EM_AARCH64, true
	default:
		return elf.EM_NONE, false
	}
}

func verifyRequiredBinaries(name string, cfg configDoc, snap rootfsSnapshot) []string {
	required, ok := requiredImageBinaries[name]
	if !ok {
		return nil
	}
	wantMachine, knownArch := expectedELFMachine(cfg.Architecture)
	var problems []string
	for _, reqPath := range required {
		resolved, exists := snap.resolveFile(reqPath)
		if !exists {
			problems = append(problems, "required executable /"+reqPath+" is missing from image rootfs")
			continue
		}
		hdr := snap.files[resolved]
		if hdr.Mode&0o111 == 0 {
			problems = append(problems, "required executable /"+reqPath+" is not executable (mode="+strconv.FormatInt(hdr.Mode, 8)+")")
		}
		info, isELF := snap.elf[resolved]
		if !isELF {
			problems = append(problems, "required executable /"+reqPath+" is not an ELF binary")
			continue
		}
		if knownArch && info.machine != wantMachine {
			problems = append(problems, "required executable /"+reqPath+" has ELF machine "+info.machine.String()+", want "+wantMachine.String()+" for "+cfg.Architecture)
		}
	}
	return problems
}

type rootfsSnapshot struct {
	files map[string]tar.Header
	dirs  map[string]struct{}
	elf   map[string]elfInfo
}

func newRootfsSnapshot() rootfsSnapshot {
	return rootfsSnapshot{
		files: map[string]tar.Header{},
		dirs:  map[string]struct{}{},
		elf:   map[string]elfInfo{},
	}
}

func (s rootfsSnapshot) removeFile(name string) {
	delete(s.files, name)
	delete(s.elf, name)
}

func (s rootfsSnapshot) removeChildren(dir string) {
	prefix := ""
	if dir != "" {
		prefix = dir + "/"
	}
	for existing := range s.files {
		if strings.HasPrefix(existing, prefix) {
			s.removeFile(existing)
		}
	}
	for existing := range s.dirs {
		if existing == dir || strings.HasPrefix(existing, prefix) {
			delete(s.dirs, existing)
		}
	}
}

func (s rootfsSnapshot) addDir(dir string) {
	for ; dir != "" && dir != "."; dir = path.Dir(dir) {
		if _, exists := s.dirs[dir]; exists {
			return
		}
		s.dirs[dir] = struct{}{}
	}
}

func (s rootfsSnapshot) replaceFile(name string, hdr tar.Header) {
	s.removeFile(name)
	if _, isDir := s.dirs[name]; isDir {
		s.removeChildren(name)
	}
	s.addDir(path.Dir(name))
	s.files[name] = hdr
}

func (s rootfsSnapshot) resolvePath(name string) (string, bool) {
	pending := strings.Split(name, "/")
	current := "/"
	hops := 0
	for len(pending) > 0 {
		next := path.Join(current, pending[0])
		pending = pending[1:]
		hdr, exists := s.files[strings.TrimPrefix(next, "/")]
		if !exists || hdr.Typeflag != tar.TypeSymlink {
			current = next
			continue
		}
		if hops++; hops > maxSymlinkHops {
			return "", false
		}
		if path.IsAbs(hdr.Linkname) {
			current = "/"
		}
		pending = append(strings.Split(hdr.Linkname, "/"), pending...)
	}
	return strings.TrimPrefix(current, "/"), true
}

func (s rootfsSnapshot) resolveFile(name string) (string, bool) {
	resolved, ok := s.resolvePath(name)
	if !ok {
		return "", false
	}
	hdr, exists := s.files[resolved]
	return resolved, exists && hdr.Typeflag == tar.TypeReg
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

func configuredLibraryPath(cfg configDoc) []string {
	for _, entry := range cfg.Config.Env {
		if value, ok := strings.CutPrefix(entry, "LD_LIBRARY_PATH="); ok {
			return splitLibraryPath(value)
		}
	}
	return nil
}

func splitLibraryPath(value string) []string {
	return strings.FieldsFunc(value, func(r rune) bool { return r == ':' })
}

func defaultLibraryDirs(architecture string) []string {
	triple := "x86_64-linux-gnu"
	if architecture == "arm64" {
		triple = "aarch64-linux-gnu"
	}
	return []string{"/lib/" + triple, "/usr/lib/" + triple, "/lib", "/usr/lib"}
}

func (s rootfsSnapshot) isDependencyRoot(name string) bool {
	if strings.HasPrefix(name, "app/bin/") ||
		strings.HasPrefix(name, "app/erts-") ||
		strings.HasPrefix(name, "usr/local/bin/") ||
		strings.HasPrefix(name, "usr/local/lib/serviceradar/") ||
		name == "usr/bin/git" ||
		strings.HasPrefix(name, "usr/lib/git-core/") {
		return true
	}
	if !strings.HasPrefix(name, "app/lib/") || path.Ext(name) != nifSuffix {
		return false
	}
	soname := s.elf[name].soname
	if soname == "" || soname == path.Base(name) {
		return true
	}
	_, versionedSibling := s.files[path.Join(path.Dir(name), soname)]
	return !versionedSibling
}

type loadedObject struct {
	openedAs string
	file     string
	parent   int
}

func expandOrigin(dirs []string, openedAs string) []string {
	origin := "/" + path.Dir(openedAs)
	replacer := strings.NewReplacer("$ORIGIN", origin, "${ORIGIN}", origin)
	expanded := make([]string, 0, len(dirs))
	for _, dir := range dirs {
		expanded = append(expanded, replacer.Replace(dir))
	}
	return expanded
}

func (s rootfsSnapshot) librarySearchDirs(objects []loadedObject, index int, libraryPath, defaultDirs []string) []string {
	var dirs []string
	object := objects[index]
	runpath := s.elf[object.file].runpath
	if len(runpath) == 0 {
		for i := index; i >= 0; i = objects[i].parent {
			info := s.elf[objects[i].file]
			if len(info.runpath) == 0 {
				dirs = append(dirs, expandOrigin(info.rpath, objects[i].openedAs)...)
			}
		}
	}
	dirs = append(dirs, libraryPath...)
	dirs = append(dirs, expandOrigin(runpath, object.openedAs)...)
	return append(dirs, defaultDirs...)
}

func (s rootfsSnapshot) missingLibraries(root string, libraryPath, defaultDirs []string) []string {
	var problems []string
	objects := []loadedObject{{openedAs: root, file: root, parent: -1}}
	requested := map[string]struct{}{}
	for i := 0; i < len(objects); i++ {
		var searchDirs []string
		for _, lib := range s.elf[objects[i].file].needed {
			if _, seen := requested[lib]; seen {
				continue
			}
			requested[lib] = struct{}{}
			if searchDirs == nil {
				searchDirs = s.librarySearchDirs(objects, i, libraryPath, defaultDirs)
			}
			found := false
			for _, dir := range searchDirs {
				candidate := normalizeTarPath(dir + "/" + lib)
				file, ok := s.resolveFile(dir + "/" + lib)
				if !ok {
					continue
				}
				if _, isELF := s.elf[file]; !isELF {
					continue
				}
				objects = append(objects, loadedObject{openedAs: candidate, file: file, parent: i})
				found = true
				break
			}
			if !found {
				problems = append(problems, "ELF binary /"+root+" cannot load shared library "+
					strconv.Quote(lib)+" required by /"+objects[i].openedAs)
			}
		}
	}
	return problems
}

func inspectTarELF(t *testing.T, r io.Reader, norm string) (elfInfo, bool) {
	t.Helper()
	var magic [4]byte
	n, err := io.ReadFull(r, magic[:])
	if err != nil && n < 4 {
		return elfInfo{}, false
	}
	if magic != [4]byte{0x7f, 'E', 'L', 'F'} {
		return elfInfo{}, false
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

	dynamic := func(tag elf.DynTag) []string {
		values, err := ef.DynString(tag)
		if err != nil {
			t.Fatalf("read %s for %s: %v", tag, norm, err)
		}
		return values
	}
	return elfInfo{
		needed:  dynamic(elf.DT_NEEDED),
		rpath:   splitLibraryPath(strings.Join(dynamic(elf.DT_RPATH), ":")),
		runpath: splitLibraryPath(strings.Join(dynamic(elf.DT_RUNPATH), ":")),
		soname:  strings.Join(dynamic(elf.DT_SONAME), ""),
		machine: ef.Machine,
	}, true
}

// rootfsFilesAfterLayers replays OCI layer additions and whiteouts to build the set of
// non-directory file/link paths present in the final image rootfs, plus ELF linkage info.
func rootfsFilesAfterLayers(t *testing.T, root string, man manifestDoc) rootfsSnapshot {
	t.Helper()

	snap := newRootfsSnapshot()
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
			snap.applyTarEntry(t, hdr, tr)
		}
		closeFn()
	}

	return snap
}

func (s rootfsSnapshot) applyTarEntry(t *testing.T, hdr *tar.Header, r io.Reader) {
	t.Helper()

	name := normalizeTarPath(hdr.Name)
	if name == "" {
		return
	}
	base := path.Base(name)
	dir, ok := s.resolvePath(path.Dir(name))
	if !ok {
		t.Fatalf("layer entry %s has a symlink loop in its parent directory", hdr.Name)
	}
	norm := path.Join(dir, base)

	if base == ".wh..wh..opq" {
		s.removeChildren(dir)
		return
	}
	if target, whiteout := strings.CutPrefix(base, ".wh."); whiteout {
		target = path.Join(dir, target)
		s.removeFile(target)
		s.removeChildren(target)
		return
	}

	switch hdr.Typeflag {
	case tar.TypeDir:
		s.removeFile(norm)
		s.addDir(norm)
	case tar.TypeReg:
		s.replaceFile(norm, *hdr)
		if info, isELF := inspectTarELF(t, r, norm); isELF {
			s.elf[norm] = info
		}
	case tar.TypeSymlink:
		s.replaceFile(norm, *hdr)
	case tar.TypeLink:
		target, resolved := s.resolveFile(hdr.Linkname)
		if !resolved {
			t.Fatalf("hardlink /%s points at missing file %q", norm, hdr.Linkname)
		}
		if target == norm {
			return
		}
		linked := s.files[target]
		info, isELF := s.elf[target]
		s.replaceFile(norm, linked)
		if isELF {
			s.elf[norm] = info
		}
	}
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

		snap := rootfsFilesAfterLayers(t, root, man)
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

		for _, problem := range runtimeLinkageProblems(cfg, snap) {
			t.Errorf("%s [%s]: %s", name, plat, problem)
		}

		for _, problem := range verifyRequiredBinaries(name, cfg, snap) {
			t.Errorf("%s [%s]: %s", name, plat, problem)
		}
	}
}

func runtimeLinkageProblems(cfg configDoc, snap rootfsSnapshot) []string {
	var problems []string
	roots := map[string]struct{}{}

	execBin := configuredExecBin(cfg)
	if execBin == "" {
		problems = append(problems, "image config has neither an Entrypoint nor a Cmd executable")
	} else if entrypoint, exists := snap.resolveFile(execBin); !exists {
		problems = append(problems, "entrypoint "+strconv.Quote(execBin)+" does not resolve to a file in the image rootfs")
	} else if _, isELF := snap.elf[entrypoint]; !isELF {
		problems = append(problems, "entrypoint "+strconv.Quote(execBin)+" is not an ELF binary (cannot run without a shell)")
	} else {
		roots[entrypoint] = struct{}{}
	}

	for name := range snap.elf {
		if snap.isDependencyRoot(name) {
			roots[name] = struct{}{}
		}
	}

	libraryPath := configuredLibraryPath(cfg)
	defaultDirs := defaultLibraryDirs(cfg.Architecture)
	for root := range roots {
		problems = append(problems, snap.missingLibraries(root, libraryPath, defaultDirs)...)
	}
	return problems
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

func addSyntheticELF(snap rootfsSnapshot, name string, info elfInfo) {
	snap.files[name] = tar.Header{Name: name, Typeflag: tar.TypeReg}
	snap.elf[name] = info
}

func TestRuntimeLinkageProblems(t *testing.T) {
	const (
		entrypoint = "usr/local/bin/service"
		libDir     = "usr/lib/x86_64-linux-gnu/"
	)
	newFixture := func() (configDoc, rootfsSnapshot) {
		cfg := configDoc{Architecture: "amd64"}
		cfg.Config.Entrypoint = []string{"/" + entrypoint}
		snap := newRootfsSnapshot()
		addSyntheticELF(snap, entrypoint, elfInfo{needed: []string{"libdirect.so.1"}})
		addSyntheticELF(snap, libDir+"libdirect.so.1", elfInfo{needed: []string{"libtransitive.so.1"}})
		snap.files[libDir+"libtransitive.so.1"] = tar.Header{Typeflag: tar.TypeSymlink, Linkname: "libtransitive.so.1.2"}
		addSyntheticELF(snap, libDir+"libtransitive.so.1.2", elfInfo{})
		return cfg, snap
	}

	tests := []struct {
		name   string
		mutate func(*configDoc, rootfsSnapshot)
		want   string
	}{
		{name: "complete closure", mutate: func(*configDoc, rootfsSnapshot) {}},
		{
			name:   "dangling transitive library link",
			mutate: func(_ *configDoc, snap rootfsSnapshot) { snap.removeFile(libDir + "libtransitive.so.1.2") },
			want:   "libtransitive.so.1",
		},
		{
			name: "library outside the search path",
			mutate: func(_ *configDoc, snap rootfsSnapshot) {
				snap.removeFile(libDir + "libtransitive.so.1")
				addSyntheticELF(snap, "opt/unrelated/libtransitive.so.1", elfInfo{})
			},
			want: "libtransitive.so.1",
		},
		{
			name: "LD_LIBRARY_PATH supplies the library",
			mutate: func(cfg *configDoc, snap rootfsSnapshot) {
				snap.removeFile(libDir + "libtransitive.so.1")
				addSyntheticELF(snap, "app/openssl/lib/libtransitive.so.1", elfInfo{})
				cfg.Config.Env = []string{"LD_LIBRARY_PATH=/app/openssl/lib"}
			},
		},
		{
			name: "NIF RPATH applies to its transitive libraries",
			mutate: func(_ *configDoc, snap rootfsSnapshot) {
				addSyntheticELF(snap, "app/lib/codec-1.0.0/priv/nif/codec.so", elfInfo{
					needed: []string{"libouter.so.2"},
					rpath:  []string{"$ORIGIN/../shared"},
				})
				addSyntheticELF(snap, "app/lib/codec-1.0.0/priv/shared/libouter.so.2", elfInfo{needed: []string{"libinner.so.2"}})
				addSyntheticELF(snap, "app/lib/codec-1.0.0/priv/shared/libinner.so.2", elfInfo{})
			},
		},
		{
			name:   "no configured command",
			mutate: func(cfg *configDoc, _ rootfsSnapshot) { cfg.Config.Entrypoint = nil },
			want:   "neither an Entrypoint nor a Cmd",
		},
		{
			name: "entrypoint links to a missing file",
			mutate: func(cfg *configDoc, snap rootfsSnapshot) {
				snap.files["app/launcher"] = tar.Header{Typeflag: tar.TypeSymlink, Linkname: "/app/absent"}
				cfg.Config.Entrypoint = []string{"/app/launcher"}
			},
			want: "does not resolve to a file",
		},
		{
			name: "entrypoint links to a script",
			mutate: func(cfg *configDoc, snap rootfsSnapshot) {
				snap.applyTarEntry(t, &tar.Header{Name: "app/run.sh", Typeflag: tar.TypeReg}, strings.NewReader("#!/bin/sh\n"))
				snap.applyTarEntry(t, &tar.Header{Name: "app/launcher", Typeflag: tar.TypeLink, Linkname: "app/run.sh"}, nil)
				cfg.Config.Entrypoint = []string{"/app/launcher"}
			},
			want: "not an ELF binary",
		},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			cfg, snap := newFixture()
			tc.mutate(&cfg, snap)
			problems := strings.Join(runtimeLinkageProblems(cfg, snap), "\n")
			if tc.want == "" && problems != "" {
				t.Fatalf("unexpected problems: %s", problems)
			}
			if !strings.Contains(problems, tc.want) {
				t.Fatalf("problems = %q, want one containing %q", problems, tc.want)
			}
		})
	}
}

func TestVerifyRequiredBinaries(t *testing.T) {
	const binPath = "usr/local/bin/serviceradar-cue-eval"

	tests := []struct {
		name  string
		arch  string
		setup func(rootfsSnapshot)
		want  string
	}{
		{
			name: "valid amd64 executable",
			arch: "amd64",
			setup: func(snap rootfsSnapshot) {
				snap.files[binPath] = tar.Header{Name: binPath, Typeflag: tar.TypeReg, Mode: 0o755}
				snap.elf[binPath] = elfInfo{machine: elf.EM_X86_64}
			},
		},
		{
			name: "valid arm64 executable",
			arch: "arm64",
			setup: func(snap rootfsSnapshot) {
				snap.files[binPath] = tar.Header{Name: binPath, Typeflag: tar.TypeReg, Mode: 0o755}
				snap.elf[binPath] = elfInfo{machine: elf.EM_AARCH64}
			},
		},
		{
			name:  "missing binary",
			arch:  "amd64",
			setup: func(rootfsSnapshot) {},
			want:  "is missing",
		},
		{
			name: "non-executable mode",
			arch: "amd64",
			setup: func(snap rootfsSnapshot) {
				snap.files[binPath] = tar.Header{Name: binPath, Typeflag: tar.TypeReg, Mode: 0o644}
				snap.elf[binPath] = elfInfo{machine: elf.EM_X86_64}
			},
			want: "not executable",
		},
		{
			name: "wrong ELF architecture",
			arch: "arm64",
			setup: func(snap rootfsSnapshot) {
				snap.files[binPath] = tar.Header{Name: binPath, Typeflag: tar.TypeReg, Mode: 0o755}
				snap.elf[binPath] = elfInfo{machine: elf.EM_X86_64}
			},
			want: "ELF machine",
		},
	}

	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			snap := newRootfsSnapshot()
			tc.setup(snap)
			problems := strings.Join(verifyRequiredBinaries("core_elx_image_multiarch", configDoc{Architecture: tc.arch}, snap), "\n")
			if tc.want == "" && problems != "" {
				t.Fatalf("unexpected problems: %s", problems)
			}
			if tc.want != "" && !strings.Contains(problems, tc.want) {
				t.Fatalf("problems = %q, want substring %q", problems, tc.want)
			}
		})
	}
}

func TestLayerReplayRemovesReplacedDirectories(t *testing.T) {
	const (
		oldLibrary = "opt/runtime/lib/libold.so.1"
		neighbour  = "opt/runtime-extra/keep"
	)
	tests := []struct {
		name  string
		entry tar.Header
	}{
		{name: "symlink over directory", entry: tar.Header{Name: "opt/runtime", Typeflag: tar.TypeSymlink, Linkname: "/usr/lib"}},
		{name: "file over directory", entry: tar.Header{Name: "opt/runtime", Typeflag: tar.TypeReg}},
		{name: "hardlink over directory", entry: tar.Header{Name: "opt/runtime", Typeflag: tar.TypeLink, Linkname: neighbour}},
		{name: "whiteout", entry: tar.Header{Name: "opt/.wh.runtime", Typeflag: tar.TypeReg}},
		{name: "opaque whiteout", entry: tar.Header{Name: "opt/runtime/.wh..wh..opq", Typeflag: tar.TypeReg}},
	}
	for _, tc := range tests {
		t.Run(tc.name, func(t *testing.T) {
			snap := newRootfsSnapshot()
			for _, name := range []string{oldLibrary, neighbour} {
				snap.applyTarEntry(t, &tar.Header{Name: name, Typeflag: tar.TypeReg}, strings.NewReader(""))
			}
			snap.applyTarEntry(t, &tc.entry, strings.NewReader(""))
			if _, exists := snap.files[oldLibrary]; exists {
				t.Errorf("/%s survived", oldLibrary)
			}
			if _, exists := snap.files[neighbour]; !exists {
				t.Errorf("/%s was removed", neighbour)
			}
		})
	}
}
