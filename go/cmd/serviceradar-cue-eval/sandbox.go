package main

import (
	"context"
	"errors"
	"fmt"
	"io/fs"
	"path"
	"sort"
	"strconv"
	"strings"
	"testing/fstest"

	"cuelang.org/go/cue"
	"cuelang.org/go/cue/ast"
	"cuelang.org/go/cue/cuecontext"
	cueerrors "cuelang.org/go/cue/errors"
	"cuelang.org/go/cue/load"
	"cuelang.org/go/cue/parser"
	"cuelang.org/go/mod/modconfig"
	"cuelang.org/go/mod/modfile"
	"cuelang.org/go/mod/module"
)

const (
	cueModuleFile    = "cue.mod/module.cue"
	schemaConfigFile = "schema/device_config.cue"
	packEntrypoint   = "pack.cue"
)

var errExternalRegistryDisabled = errors.New("external CUE module registry is disabled")

// isAllowedStdlibImport enumerates pure CUE standard-library packages.
// All cuelang.org/go/pkg/tool* packages are deliberately excluded.
func isAllowedStdlibImport(pkg string) bool {
	switch pkg {
	case "crypto/ed25519", "crypto/hmac", "crypto/md5", "crypto/sha1", "crypto/sha256", "crypto/sha512",
		"encoding/base64", "encoding/csv", "encoding/hex", "encoding/json", "encoding/openapi", "encoding/toml", "encoding/yaml",
		"html", "list", "math", "math/bits", "net", "path", "regexp", "strconv", "strings", "struct",
		"text/tabwriter", "text/template", "time", "uuid":
		return true
	default:
		return false
	}
}

// disabledRegistry blocks all external CUE module/registry resolution.
type disabledRegistry struct{}

var _ modconfig.Registry = disabledRegistry{}

func (disabledRegistry) ModFile(context.Context, module.Version) (*modfile.File, error) {
	return nil, errExternalRegistryDisabled
}

func (disabledRegistry) Fetch(context.Context, module.Version) (module.SourceLoc, error) {
	return module.SourceLoc{}, errExternalRegistryDisabled
}

func (disabledRegistry) ModuleVersions(context.Context, string) ([]string, error) {
	return nil, errExternalRegistryDisabled
}

type sandboxedBundle struct {
	ctx        *cue.Context
	packRoot   cue.Value
	schemaRoot cue.Value
}

func normalizeBundlePath(raw string) (string, error) {
	if raw == "" || strings.ContainsRune(raw, 0) || strings.ContainsRune(raw, '\\') {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("invalid pack file path %q", raw), nil)
	}
	if strings.HasPrefix(raw, "/") {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("pack file path %q must be relative", raw), nil)
	}
	for _, seg := range strings.Split(raw, "/") {
		if seg == ".." || seg == "." || seg == "" {
			return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("pack file path %q contains disallowed segment", raw), nil)
		}
	}
	cleaned := path.Clean(raw)
	if cleaned == cueModuleFile {
		return cleaned, nil
	}
	if strings.HasPrefix(cleaned, "cue.mod/") {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("disallowed cue.mod file %q", cleaned), nil)
	}
	if !strings.HasSuffix(cleaned, ".cue") {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("pack file %q must have .cue extension", cleaned), nil)
	}
	if strings.HasPrefix(cleaned, "schema/") && cleaned != schemaConfigFile {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("disallowed schema file %q; only %s is permitted", cleaned, schemaConfigFile), nil)
	}
	return cleaned, nil
}

func validateImportPath(rawImport, modulePath string, inBundleDirs map[string]struct{}) error {
	ip := ast.ParseImportPath(rawImport)
	pkgPath := ip.Path
	if pkgPath == "" {
		return newCodedError(ErrCodeImportForbidden, fmt.Sprintf("empty import path %q", rawImport), nil)
	}
	if pkgPath == "tool" || strings.HasPrefix(pkgPath, "tool/") {
		return newCodedError(
			ErrCodeImportForbidden,
			fmt.Sprintf("import %q is forbidden in sandboxed CUE packs", pkgPath),
			map[string]any{"import": pkgPath},
		)
	}
	if strings.HasPrefix(pkgPath, "./") || strings.HasPrefix(pkgPath, "../") || strings.HasPrefix(pkgPath, "/") {
		return newCodedError(
			ErrCodeImportForbidden,
			fmt.Sprintf("relative or filesystem import %q is forbidden", pkgPath),
			map[string]any{"import": pkgPath},
		)
	}
	if isAllowedStdlibImport(pkgPath) {
		return nil
	}
	if modulePath != "" && (pkgPath == modulePath || strings.HasPrefix(pkgPath, modulePath+"/")) {
		subDir := "."
		if pkgPath != modulePath {
			subDir = strings.TrimPrefix(pkgPath, modulePath+"/")
		}
		if _, ok := inBundleDirs[subDir]; ok {
			return nil
		}
	}
	return newCodedError(
		ErrCodeImportForbidden,
		fmt.Sprintf("import %q is not an allowlisted stdlib or in-bundle package", pkgPath),
		map[string]any{"import": pkgPath},
	)
}

func normalizeModuleCue(files map[string]string) (string, error) {
	modSrc, ok := files[cueModuleFile]
	if !ok {
		return "", newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("missing required %s in pack_files", cueModuleFile), nil)
	}
	mf, err := modfile.Parse([]byte(modSrc), cueModuleFile)
	if err != nil {
		return "", newCodedError(ErrCodeSyntaxError, fmt.Sprintf("invalid %s: %v", cueModuleFile, err), nil)
	}
	if mf.Language == nil || mf.Language.Version == "" {
		return "", newCodedError(ErrCodeSyntaxError, fmt.Sprintf("invalid %s: missing language.version", cueModuleFile), nil)
	}
	if len(mf.Deps) > 0 {
		return "", newCodedError(
			ErrCodeImportForbidden,
			fmt.Sprintf("external module dependencies in %s are forbidden", cueModuleFile),
			nil,
		)
	}
	return mf.Module, nil
}

func normalizeBundleFiles(rawFiles map[string]string) (map[string]string, map[string]struct{}, error) {
	if len(rawFiles) == 0 {
		return nil, nil, newCodedError(ErrCodeInvalidRequest, "pack_files must not be empty", nil)
	}

	files := make(map[string]string, len(rawFiles))
	inBundleDirs := make(map[string]struct{})
	for k, v := range rawFiles {
		norm, normErr := normalizeBundlePath(k)
		if normErr != nil {
			return nil, nil, normErr
		}
		files[norm] = v
		if norm != cueModuleFile {
			inBundleDirs[path.Dir(norm)] = struct{}{}
		}
	}
	if _, ok := files[packEntrypoint]; !ok {
		return nil, nil, newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("entrypoint %q not found in pack_files", packEntrypoint), nil)
	}
	if _, ok := files[schemaConfigFile]; !ok {
		return nil, nil, newCodedError(ErrCodeInvalidRequest, fmt.Sprintf("missing required %s in pack_files", schemaConfigFile), nil)
	}
	return files, inBundleDirs, nil
}

func checkASTImports(f *ast.File, modulePath string, inBundleDirs map[string]struct{}) error {
	for spec := range f.ImportSpecs() {
		rawPath, uErr := strconv.Unquote(spec.Path.Value)
		if uErr != nil {
			return newCodedError(ErrCodeSyntaxError, uErr.Error(), nil)
		}
		if err := validateImportPath(rawPath, modulePath, inBundleDirs); err != nil {
			return err
		}
	}
	return nil
}

func precheckBundleFiles(files map[string]string, modulePath string, inBundleDirs map[string]struct{}) (fstest.MapFS, error) {
	keys := make([]string, 0, len(files))
	for k := range files {
		if k != cueModuleFile {
			keys = append(keys, k)
		}
	}
	sort.Strings(keys)

	memFS := make(fstest.MapFS, len(files))
	for k, content := range files {
		memFS[k] = &fstest.MapFile{Data: []byte(content), Mode: 0o444}
	}

	for _, k := range keys {
		f, parseErr := parser.ParseFile("/"+k, files[k], parser.ParseComments)
		if parseErr != nil {
			return nil, newCodedError(ErrCodeSyntaxError, cueerrors.Details(parseErr, nil), map[string]any{"file": k})
		}
		if err := checkASTImports(f, modulePath, inBundleDirs); err != nil {
			return nil, err
		}
	}
	return memFS, nil
}

func newSandboxLoadConfig(dir string, memFS fs.FS, modulePath string, inBundleDirs map[string]struct{}) *load.Config {
	return &load.Config{
		Dir:                 dir,
		ModuleRoot:          "/",
		AcceptLegacyModules: false,
		DataFiles:           false,
		Tools:               false,
		Tests:               false,
		FS:                  memFS,
		Registry:            disabledRegistry{},
		Env:                 []string{"CUE_REGISTRY=none"},
		ParseFile: func(name string, src interface{}, pcfg parser.Config) (*ast.File, error) {
			f, err := parser.ParseFile(name, src, pcfg)
			if err != nil {
				return nil, err
			}
			if impErr := checkASTImports(f, modulePath, inBundleDirs); impErr != nil {
				return nil, impErr
			}
			return f, nil
		},
	}
}

func loadInstanceInContext(ctx *cue.Context, dir string, memFS fs.FS, modulePath string, inBundleDirs map[string]struct{}) (cue.Value, error) {
	cfg := newSandboxLoadConfig(dir, memFS, modulePath, inBundleDirs)
	insts := load.Instances([]string{"."}, cfg)
	if len(insts) == 0 {
		return cue.Value{}, newCodedError(ErrCodeEvalError, "no CUE instances loaded", nil)
	}
	inst := insts[0]
	if inst.Err != nil {
		if coded, ok := isCodedError(inst.Err); ok {
			return cue.Value{}, coded
		}
		return cue.Value{}, classifyLoadError(inst.Err)
	}
	val := ctx.BuildInstance(inst)
	if err := val.Err(); err != nil {
		return cue.Value{}, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}
	return val, nil
}

func loadSandboxedBundle(rawFiles map[string]string) (*sandboxedBundle, error) {
	files, inBundleDirs, err := normalizeBundleFiles(rawFiles)
	if err != nil {
		return nil, err
	}
	modulePath, err := normalizeModuleCue(files)
	if err != nil {
		return nil, err
	}
	memFS, err := precheckBundleFiles(files, modulePath, inBundleDirs)
	if err != nil {
		return nil, err
	}

	ctx := cuecontext.New()
	packRoot, err := loadInstanceInContext(ctx, "/", memFS, modulePath, inBundleDirs)
	if err != nil {
		return nil, err
	}

	schemaVal, err := loadInstanceInContext(ctx, "/schema", memFS, modulePath, inBundleDirs)
	if err != nil {
		return nil, err
	}

	return &sandboxedBundle{
		ctx:        ctx,
		packRoot:   packRoot,
		schemaRoot: schemaVal,
	}, nil
}

func classifyLoadError(err error) *codedError {
	msg := cueerrors.Details(err, nil)
	if msg == "" {
		msg = err.Error()
	}
	lower := strings.ToLower(msg)
	if strings.Contains(lower, "import failed") || strings.Contains(lower, "registry is disabled") || strings.Contains(lower, "cannot find package") {
		return newCodedError(ErrCodeImportForbidden, msg, nil)
	}
	if strings.Contains(lower, "expected") || strings.Contains(lower, "illegal") || strings.Contains(lower, "unterminated") {
		return newCodedError(ErrCodeSyntaxError, msg, nil)
	}
	return newCodedError(ErrCodeEvalError, msg, nil)
}
