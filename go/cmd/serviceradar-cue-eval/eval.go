package main

import (
	"context"
	"encoding/json"
	"fmt"
	"runtime"
	"sort"
	"strings"
	"sync/atomic"
	"time"

	"cuelang.org/go/cue"
	cueerrors "cuelang.org/go/cue/errors"
)

type evaluator struct {
	evalCount atomic.Int64
}

type evalOutcome struct {
	val any
	err error
}

func newEvaluator() *evaluator {
	return &evaluator{}
}

func (e *evaluator) handle(req Request) (any, int64, error) {
	if req.Method == "" {
		return nil, 0, newCodedError(ErrCodeInvalidRequest, "method is required", nil)
	}
	count := e.evalCount.Add(1)
	if req.Method == "health" {
		return e.handleHealth(count), count, nil
	}

	timeoutMS := clampTimeoutMS(req.TimeoutMS)
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(timeoutMS)*time.Millisecond)
	defer cancel()

	result, err := evalWithTimeout(ctx, func() (any, error) {
		switch req.Method {
		case "validate_pack":
			return e.handleValidatePack(req.Params)
		case "project_ast":
			return e.handleProjectAST(req.Params)
		case "evaluate_policy":
			return e.handleEvaluatePolicy(req.Params)
		case "unify_diff":
			return e.handleUnifyDiff(req.Params)
		case "render_egress":
			return e.handleRenderEgress(req.Params)
		default:
			return nil, newCodedError(ErrCodeMethodUnknown, fmt.Sprintf("unknown method %q", req.Method), nil)
		}
	})
	return result, count, err
}

func evalWithTimeout(ctx context.Context, fn func() (any, error)) (any, error) {
	done := make(chan evalOutcome, 1)
	go func() {
		defer func() {
			if r := recover(); r != nil {
				done <- evalOutcome{
					err: newCodedError(ErrCodeEvalError, fmt.Sprintf("cue evaluator panic: %v", r), nil),
				}
			}
		}()
		val, err := fn()
		done <- evalOutcome{val: val, err: err}
	}()

	select {
	case <-ctx.Done():
		return nil, &codedError{
			code:    ErrCodeEvalTimeout,
			message: "CUE evaluation exceeded deadline",
			fatal:   true,
		}
	case out := <-done:
		return out.val, out.err
	}
}

func (e *evaluator) handleHealth(count int64) map[string]any {
	var ms runtime.MemStats
	runtime.ReadMemStats(&ms)
	return map[string]any{
		"status":           "ok",
		"cue_version":      cue.LanguageVersion(),
		"eval_count":       count,
		"heap_alloc_bytes": ms.HeapAlloc,
	}
}

type validatePackParams struct {
	PackFiles    map[string]string `json:"pack_files"`
	PackID       string            `json:"pack_id"`
	Version      string            `json:"version"`
	SyntaxFamily string            `json:"syntax_family"`
	VendorSyntax string            `json:"vendor_syntax"`
	EgressFormat string            `json:"egress_format"`
}

func loadPackDefs(packFiles map[string]string) (cue.Value, cue.Value, error) {
	bundle, err := loadSandboxedBundle(packFiles)
	if err != nil {
		return cue.Value{}, cue.Value{}, err
	}
	rawPackVal := bundle.packRoot.LookupPath(cue.MakePath(cue.Def("Pack")))
	if !rawPackVal.Exists() {
		return cue.Value{}, cue.Value{}, newCodedError(ErrCodeEvalError, "pack must define #Pack", nil)
	}
	contractVal := bundle.schemaRoot.LookupPath(cue.MakePath(cue.Def("PackContract")))
	if !contractVal.Exists() {
		return cue.Value{}, cue.Value{}, newCodedError(ErrCodeEvalError, fmt.Sprintf("%s must define #PackContract", schemaConfigFile), nil)
	}
	packVal := rawPackVal.Unify(contractVal)
	if err := packVal.Err(); err != nil {
		return cue.Value{}, cue.Value{}, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}
	return rawPackVal, packVal, nil
}

func loadPackDef(packFiles map[string]string) (cue.Value, error) {
	_, packVal, err := loadPackDefs(packFiles)
	return packVal, err
}

func checkConcrete(v cue.Value, label string) error {
	if err := v.Validate(cue.Concrete(true)); err != nil {
		return newCodedError(ErrCodeEvalError, fmt.Sprintf("%s: %s", label, cueerrors.Details(err, nil)), nil)
	}
	return nil
}

func validatePackExports(rawPackVal, packVal cue.Value, meta packMeta) error {
	requiredPaths := [][]cue.Selector{
		{cue.Str("meta")}, {cue.Str("ingest"), cue.Str("output")},
		{cue.Str("constraints")}, {cue.Str("cve_rules")}, {cue.Str("unify")}, {cue.Str("render")},
	}
	for _, sel := range requiredPaths {
		if !rawPackVal.LookupPath(cue.MakePath(sel...)).Exists() {
			return newCodedError(ErrCodeEvalError, fmt.Sprintf("#Pack missing required field %q", cue.MakePath(sel...).String()), nil)
		}
	}
	if err := checkConcrete(packVal.LookupPath(cue.MakePath(cue.Str("cve_rules"))), "#Pack.cve_rules must be concrete"); err != nil {
		return err
	}

	probeAST := map[string]any{
		"parser_version": "config_ast_v1", "syntax_family": meta.SyntaxFamily,
		"content_hash": strings.Repeat("0", 64), "node_count": 1,
		"root": map[string]any{
			"path": []any{}, "tag": "root", "attrs": map[string]any{},
			"line_span": map[string]any{"start_line": 1, "end_line": 1}, "children": []any{}, "raw": "",
		},
	}
	probeIngestCtx := map[string]any{
		"device_uid": "validate", "vendor_syntax": meta.VendorSyntax,
		"config_kind": "running", "includes_implicit_defaults": false,
	}
	ingestFilled := packVal.
		FillPath(cue.MakePath(cue.Str("ingest"), cue.Str("input_ast")), probeAST).
		FillPath(cue.MakePath(cue.Str("ingest"), cue.Str("context")), probeIngestCtx)
	if err := checkConcrete(ingestFilled.LookupPath(cue.MakePath(cue.Str("ingest"), cue.Str("output"))), "#Pack.ingest.output is not concrete for probe AST"); err != nil {
		return err
	}

	probeIR := map[string]any{
		"schema_version": "1",
		"metadata": map[string]any{
			"vendor_syntax": meta.VendorSyntax, "syntax_family": meta.SyntaxFamily, "includes_implicit_defaults": false,
		},
	}
	policyFilled := packVal.
		FillPath(cue.MakePath(cue.Str("constraints"), cue.Str("input_ir")), probeIR).
		FillPath(cue.MakePath(cue.Str("constraints"), cue.Str("context")), map[string]any{"includes_implicit_defaults": false})
	if err := checkConcrete(policyFilled.LookupPath(cue.MakePath(cue.Str("constraints"))), "#Pack.constraints is not concrete for probe IR"); err != nil {
		return err
	}

	unifyFilled := packVal.
		FillPath(cue.MakePath(cue.Str("unify"), cue.Str("observed_ir")), probeIR).
		FillPath(cue.MakePath(cue.Str("unify"), cue.Str("desired_ir")), probeIR)
	if err := checkConcrete(unifyFilled.LookupPath(cue.MakePath(cue.Str("unify"), cue.Str("merged_ir"))), "#Pack.unify.merged_ir is not concrete for probe IR"); err != nil {
		return err
	}
	if err := checkConcrete(unifyFilled.LookupPath(cue.MakePath(cue.Str("unify"), cue.Str("external_dependencies"))), "#Pack.unify.external_dependencies is not concrete"); err != nil {
		return err
	}

	renderFilled := packVal.
		FillPath(cue.MakePath(cue.Str("render"), cue.Str("desired")), probeIR).
		FillPath(cue.MakePath(cue.Str("render"), cue.Str("observed")), probeIR).
		FillPath(cue.MakePath(cue.Str("render"), cue.Str("target_format")), meta.EgressFormat)
	return checkConcrete(renderFilled.LookupPath(cue.MakePath(cue.Str("render"))), fmt.Sprintf("#Pack.render is not concrete for egress format %q", meta.EgressFormat))
}

type packMeta struct {
	PackID       string `json:"pack_id"`
	Version      string `json:"version"`
	VendorSyntax string `json:"vendor_syntax"`
	SyntaxFamily string `json:"syntax_family"`
	EgressFormat string `json:"egress_format"`
}

func (e *evaluator) handleValidatePack(raw json.RawMessage) (any, error) {
	var params validatePackParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	rawPackVal, packVal, err := loadPackDefs(params.PackFiles)
	if err != nil {
		return nil, err
	}
	if err := packVal.Validate(); err != nil {
		return nil, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}

	var meta packMeta
	metaVal := packVal.LookupPath(cue.MakePath(cue.Str("meta")))
	if err := metaVal.Validate(cue.Concrete(true)); err != nil {
		return nil, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}
	if err := metaVal.Decode(&meta); err != nil {
		return nil, newCodedError(ErrCodeEvalError, err.Error(), nil)
	}
	for _, chk := range [][3]string{
		{"pack_id", meta.PackID, params.PackID},
		{"version", meta.Version, params.Version},
		{"vendor_syntax", meta.VendorSyntax, params.VendorSyntax},
		{"syntax_family", meta.SyntaxFamily, params.SyntaxFamily},
		{"egress_format", meta.EgressFormat, params.EgressFormat},
	} {
		if chk[2] != "" && chk[1] != chk[2] {
			return nil, newCodedError(ErrCodeEvalError, fmt.Sprintf("pack meta.%s %q != %q", chk[0], chk[1], chk[2]), nil)
		}
	}
	if err := validatePackExports(rawPackVal, packVal, meta); err != nil {
		return nil, err
	}

	return map[string]any{
		"valid":         true,
		"pack_id":       meta.PackID,
		"version":       meta.Version,
		"vendor_syntax": meta.VendorSyntax,
		"syntax_family": meta.SyntaxFamily,
		"egress_format": meta.EgressFormat,
		"exports":       []string{"ingest", "constraints", "cve_rules", "unify", "render"},
		"warnings":      []string{},
	}, nil
}

type projectASTParams struct {
	PackFiles map[string]string `json:"pack_files"`
	AST       map[string]any    `json:"ast"`
	Context   map[string]any    `json:"context"`
}

func preparePackAndMaps(packFiles map[string]string, a, b map[string]any) (cue.Value, map[string]any, map[string]any, error) {
	na, nb, err := normalizeMapPair(a, b)
	if err != nil {
		return cue.Value{}, nil, nil, err
	}
	packVal, err := loadPackDef(packFiles)
	if err != nil {
		return cue.Value{}, nil, nil, err
	}
	return packVal, na, nb, nil
}

func (e *evaluator) handleProjectAST(raw json.RawMessage) (any, error) {
	var params projectASTParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.AST == nil {
		return nil, newCodedError(ErrCodeInvalidRequest, "ast is required", nil)
	}
	packVal, astMap, ctxMap, err := preparePackAndMaps(params.PackFiles, params.AST, params.Context)
	if err != nil {
		return nil, err
	}

	filled := packVal.FillPath(cue.MakePath(cue.Str("ingest"), cue.Str("input_ast")), astMap)
	filled = filled.FillPath(cue.MakePath(cue.Str("ingest"), cue.Str("context")), ctxMap)
	outVal := filled.LookupPath(cue.MakePath(cue.Str("ingest"), cue.Str("output")))
	if err := outVal.Validate(cue.Concrete(true)); err != nil {
		return nil, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}

	var out struct {
		IR                   map[string]any   `json:"ir"`
		UnmodeledStanzas     []map[string]any `json:"unmodeled_stanzas"`
		ExternalDependencies []map[string]any `json:"external_dependencies"`
		Findings             []map[string]any `json:"findings"`
	}
	if err := outVal.Decode(&out); err != nil {
		return nil, newCodedError(ErrCodeEvalError, err.Error(), nil)
	}
	return map[string]any{
		"ir":                    nonNilMap(out.IR),
		"unmodeled_stanzas":     nonNilSlice(out.UnmodeledStanzas),
		"external_dependencies": nonNilSlice(out.ExternalDependencies),
		"findings":              nonNilSlice(out.Findings),
	}, nil
}

type evaluatePolicyParams struct {
	PackFiles map[string]string `json:"pack_files"`
	IR        map[string]any    `json:"ir"`
	Context   map[string]any    `json:"context"`
}

func (e *evaluator) handleEvaluatePolicy(raw json.RawMessage) (any, error) {
	var params evaluatePolicyParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.IR == nil {
		return nil, newCodedError(ErrCodeInvalidRequest, "ir is required", nil)
	}
	packVal, irMap, ctxMap, err := preparePackAndMaps(params.PackFiles, params.IR, params.Context)
	if err != nil {
		return nil, err
	}

	basePath := cue.MakePath(cue.Str("constraints"))
	inputPath := cue.MakePath(cue.Str("constraints"), cue.Str("input_ir"))
	ctxPath := cue.MakePath(cue.Str("constraints"), cue.Str("context"))
	filled := packVal.FillPath(inputPath, irMap).FillPath(ctxPath, ctxMap)

	sectionVal := filled.LookupPath(basePath)
	if err := sectionVal.Validate(cue.Concrete(true)); err != nil {
		return nil, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}

	var out struct {
		Findings []map[string]any `json:"findings"`
		CveRules []map[string]any `json:"cve_rules"`
	}
	if err := sectionVal.Decode(&out); err != nil {
		return nil, newCodedError(ErrCodeEvalError, err.Error(), nil)
	}

	findings := nonNilSlice(out.Findings)
	passed := true
	for _, f := range findings {
		if status, ok := f["status"].(string); ok && strings.EqualFold(status, "fail") {
			passed = false
			break
		}
	}

	return map[string]any{
		"passed":          passed,
		"findings":        findings,
		"cve_evaluations": nonNilSlice(out.CveRules),
	}, nil
}

type unifyDiffParams struct {
	PackFiles  map[string]string `json:"pack_files"`
	ObservedIR map[string]any    `json:"observed_ir"`
	DesiredIR  map[string]any    `json:"desired_ir"`
}

func (e *evaluator) handleUnifyDiff(raw json.RawMessage) (any, error) {
	var params unifyDiffParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.ObservedIR == nil || params.DesiredIR == nil {
		return nil, newCodedError(ErrCodeInvalidRequest, "observed_ir and desired_ir are required", nil)
	}
	packVal, observedIR, desiredIR, err := preparePackAndMaps(params.PackFiles, params.ObservedIR, params.DesiredIR)
	if err != nil {
		return nil, err
	}

	filled := packVal.FillPath(cue.MakePath(cue.Str("unify"), cue.Str("observed_ir")), observedIR)
	filled = filled.FillPath(cue.MakePath(cue.Str("unify"), cue.Str("desired_ir")), desiredIR)

	mergedVal := filled.LookupPath(cue.MakePath(cue.Str("unify"), cue.Str("merged_ir")))
	conflict := false
	conflictPaths := []string{}
	if vErr := mergedVal.Validate(cue.Final()); vErr != nil {
		conflict = true
		seen := make(map[string]struct{})
		for _, ce := range cueerrors.Errors(vErr) {
			p := strings.Join(cueerrors.Path(ce), ".")
			if p == "" {
				p = "merged_ir"
			}
			if _, ok := seen[p]; !ok {
				seen[p] = struct{}{}
				conflictPaths = append(conflictPaths, p)
			}
		}
		sort.Strings(conflictPaths)
	}

	extVal := filled.LookupPath(cue.MakePath(cue.Str("unify"), cue.Str("external_dependencies")))
	if !extVal.Exists() {
		return nil, newCodedError(ErrCodeEvalError, "#Pack.unify.external_dependencies is missing", nil)
	}
	if err := extVal.Validate(cue.Concrete(true)); err != nil {
		return nil, newCodedError(ErrCodeEvalError, fmt.Sprintf("#Pack.unify.external_dependencies is invalid: %s", cueerrors.Details(err, nil)), nil)
	}
	var extDeps []map[string]any
	if err := extVal.Decode(&extDeps); err != nil {
		return nil, newCodedError(ErrCodeEvalError, fmt.Sprintf("decode #Pack.unify.external_dependencies: %v", err), nil)
	}
	extDeps = nonNilSlice(extDeps)

	changedPaths, semanticDiff := computeSemanticDiff(observedIR, desiredIR)
	return map[string]any{
		"conflict":              conflict,
		"conflict_paths":        conflictPaths,
		"changed_paths":         changedPaths,
		"semantic_diff":         semanticDiff,
		"external_dependencies": extDeps,
	}, nil
}

type renderEgressParams struct {
	PackFiles    map[string]string `json:"pack_files"`
	DesiredIR    map[string]any    `json:"desired_ir"`
	ObservedIR   map[string]any    `json:"observed_ir"`
	TargetFormat string            `json:"target_format"`
}

func (e *evaluator) handleRenderEgress(raw json.RawMessage) (any, error) {
	var params renderEgressParams
	if err := decodeParams(raw, &params); err != nil {
		return nil, err
	}
	if params.DesiredIR == nil {
		return nil, newCodedError(ErrCodeInvalidRequest, "desired_ir is required", nil)
	}
	packVal, desiredIR, observedIR, err := preparePackAndMaps(params.PackFiles, params.DesiredIR, params.ObservedIR)
	if err != nil {
		return nil, err
	}

	filled := packVal.FillPath(cue.MakePath(cue.Str("render"), cue.Str("desired")), desiredIR)
	filled = filled.FillPath(cue.MakePath(cue.Str("render"), cue.Str("observed")), observedIR)
	if params.TargetFormat != "" {
		filled = filled.FillPath(cue.MakePath(cue.Str("render"), cue.Str("target_format")), params.TargetFormat)
	}

	renderVal := filled.LookupPath(cue.MakePath(cue.Str("render")))
	if err := renderVal.Validate(cue.Concrete(true)); err != nil {
		return nil, newCodedError(ErrCodeEvalError, cueerrors.Details(err, nil), nil)
	}

	var out struct {
		TargetFormat string   `json:"target_format"`
		PayloadText  string   `json:"payload_text"`
		PayloadJSON  any      `json:"payload_json"`
		Commands     []string `json:"commands"`
	}
	if err := renderVal.Decode(&out); err != nil {
		return nil, newCodedError(ErrCodeEvalError, err.Error(), nil)
	}
	commands := out.Commands
	if commands == nil {
		commands = []string{}
	}
	return map[string]any{
		"target_format": out.TargetFormat,
		"payload_text":  out.PayloadText,
		"payload_json":  out.PayloadJSON,
		"commands":      commands,
	}, nil
}

func nonNilMap(m map[string]any) map[string]any {
	if m == nil {
		return map[string]any{}
	}
	return m
}

func nonNilSlice(s []map[string]any) []map[string]any {
	if s == nil {
		return []map[string]any{}
	}
	return s
}
