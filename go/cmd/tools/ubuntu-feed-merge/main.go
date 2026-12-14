// ubuntu-feed-merge validates Canonical's compact OSV and OpenVEX tar.xz feeds,
// prepares bounded compressed spools, and streams sorted pairs to Elixir.
package main

import (
	"archive/tar"
	"bufio"
	"container/heap"
	"crypto/sha256"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"hash"
	"io"
	"math"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"runtime"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/klauspost/compress/zstd"
	"github.com/ulikunitz/xz"
)

const (
	recordFrame                  byte = 1
	controlFrame                 byte = 2
	unchangedFrame               byte = 3
	runVersion                        = 2
	runHeaderBytes                    = 8 + sha256.Size
	maxAuditControlBytes              = 64 << 10
	maxRunDecoderWindowBytes          = 8 << 20
	minRunDecoderResidentBytes        = 16 << 20
	mergeWriterResidentBytes          = 16 << 20
	runFileBufferBytes                = 32 << 10
	runDecoderBufferBytes             = 32 << 10
	runWriterBufferBytes              = 256 << 10
	runReaderBufferBytes              = runFileBufferBytes + runDecoderBufferBytes
	parallelPrepareWorkThreshold      = 256 << 20
	osvKind                           = "osv"
	vexKind                           = "vex"
	legacyTarRegularType         byte = 0
)

const (
	defaultMemberCap     int64 = 250_000
	defaultPathBytesCap  int64 = 1024
	defaultTotalBytesCap int64 = 40 << 30
	// A decoded run can contain every accepted payload byte plus one frame and
	// maximum-length CVE key per member. This streaming cap does not reserve RAM.
	defaultDecodedBytesCap = defaultTotalBytesCap +
		defaultMemberCap*(runHeaderBytes+defaultPathBytesCap)
)

var (
	osvPath = regexp.MustCompile(`^osv/cve/([0-9]{4})/UBUNTU-(CVE-([0-9]{4})-[0-9]{4,})\.json$`)
	vexPath = regexp.MustCompile(`^vex/cve/([0-9]{4})/(CVE-([0-9]{4})-[0-9]{4,})\.json$`)
	cveName = regexp.MustCompile(`^CVE-[0-9]{4}-[0-9]{4,}$`)
	cveInID = regexp.MustCompile(`CVE-[0-9]{4}-[0-9]{4,}`)
)

type limits struct {
	members      int64
	pathBytes    int64
	fileBytes    int64
	totalBytes   int64
	archiveBytes int64
	workBytes    int64
	dictBytes    int
	chunkBytes   int64
	decodedBytes int64
	// encodedBytes optionally lowers the structural per-manifest wire bound.
	// Zero uses the bound derived from validated record counts and frame size.
	encodedBytes     int64
	decoderBytes     int64
	residentBytes    int64
	fanIn            int
	frameBytes       int
	projection       projectionLimits
	afterArchiveOpen func(kind string) error
}

func defaultLimits() limits {
	return limits{
		members:       defaultMemberCap,
		pathBytes:     defaultPathBytesCap,
		fileBytes:     64 << 20,
		totalBytes:    defaultTotalBytesCap,
		archiveBytes:  256 << 20,
		workBytes:     4 << 30,
		dictBytes:     64 << 20,
		chunkBytes:    64 << 20,
		decodedBytes:  defaultDecodedBytesCap,
		encodedBytes:  0,
		decoderBytes:  16 << 20,
		residentBytes: 256 << 20,
		fanIn:         16,
		frameBytes:    maxProjectionFrameBytes,
		projection:    defaultProjectionLimits(),
	}
}

type ref struct {
	CVE string `json:"cve"`
}

type inventory struct {
	Kind          string `json:"kind"`
	Spool         string `json:"spool"`
	Refs          []ref  `json:"refs"`
	Count         int64  `json:"count"`
	Members       int64  `json:"members"`
	Total         int64  `json:"total"`
	ArchiveBytes  int64  `json:"archive_bytes"`
	ArchiveSHA256 string `json:"archive_sha256"`
	SpoolBytes    int64  `json:"spool_bytes"`
	InitialRuns   int    `json:"initial_runs"`
	MergePasses   int    `json:"merge_passes"`
}

type manifest struct {
	Version           int       `json:"version"`
	ProjectionVersion int       `json:"projection_version"`
	OSV               inventory `json:"osv"`
	VEX               inventory `json:"vex"`
	InputBytes        int64     `json:"input_bytes"`
	WorkBytes         int64     `json:"work_bytes"`
	PeakWorkBytes     int64     `json:"peak_work_bytes"`
	WorkLimitBytes    int64     `json:"work_limit_bytes"`
}

type runRecord struct {
	CVE       string
	Raw       []byte
	name      string
	digest    [sha256.Size]byte
	hasDigest bool
}

type runFile struct {
	path string
	size int64
}

var errWorkCap = errors.New("helper work cap exceeded")

var errEncodedOutputCap = errors.New("encoded output cap exceeded")

var errProjectedWireByteBound = errors.New("projected wire byte bound overflow")

var errResidentCap = errors.New("merge resident memory cap exceeded")

// diagnostic is a validation failure reported verbatim at the CLI boundary.
// Callers match the cap sentinels above with errors.Is; a diagnostic carries
// only its text, so nothing matches on it.
type diagnostic string

func (d diagnostic) Error() string { return string(d) }

// newDiagnostic returns text as a diagnostic.
func newDiagnostic(text string) error { return diagnostic(text) }

// diagnosticf formats a diagnostic.
func diagnosticf(format string, args ...any) error {
	return diagnostic(fmt.Sprintf(format, args...))
}

func validateLimits(lim limits) error {
	maxInt := int64(^uint(0) >> 1)
	if lim.members <= 0 || lim.pathBytes <= 0 || lim.pathBytes > maxInt ||
		lim.fileBytes <= 0 || lim.fileBytes > maxInt || lim.totalBytes <= 0 ||
		lim.archiveBytes <= 0 || lim.workBytes <= 0 || lim.dictBytes <= 0 ||
		lim.chunkBytes <= 0 || lim.decodedBytes <= 0 || lim.encodedBytes < 0 ||
		lim.decoderBytes < minRunDecoderResidentBytes || lim.residentBytes <= 0 ||
		lim.fanIn < 2 || lim.frameBytes <= 0 || lim.projection.logicalProducts <= 0 ||
		lim.projection.assertions <= 0 || lim.projection.jsonTokens <= 0 || lim.projection.jsonNesting <= 0 {
		return newDiagnostic("invalid helper limits")
	}
	if _, err := projectedWireByteBound(lim); err != nil {
		return newDiagnostic("invalid helper limits")
	}
	if lim.members > (math.MaxInt64-(1<<20))/2048 {
		return newDiagnostic("invalid helper limits")
	}
	memberOverhead := lim.members * 2048
	if lim.totalBytes > math.MaxInt64-memberOverhead-(1<<20) ||
		lim.fileBytes > math.MaxInt64-lim.chunkBytes-(16<<20) ||
		lim.fileBytes > math.MaxInt64-lim.pathBytes ||
		lim.fileBytes+lim.pathBytes > math.MaxInt64-lim.decoderBytes ||
		lim.pathBytes > math.MaxInt64-runReaderBufferBytes ||
		runReaderBufferBytes+lim.pathBytes > math.MaxInt64-lim.decoderBytes {
		return newDiagnostic("invalid helper limits")
	}
	return nil
}

func projectedWireByteBound(lim limits) (int64, error) {
	if lim.members <= 0 || lim.members > (math.MaxInt64-1)/2 {
		return 0, errProjectedWireByteBound
	}
	return projectedRecordWireByteBound(2*lim.members, lim.frameBytes)
}

func projectedManifestWireByteBound(m *manifest, lim limits) (int64, error) {
	if m == nil || m.OSV.Count < 0 || m.VEX.Count < 0 || m.OSV.Count > math.MaxInt64-m.VEX.Count {
		return 0, errProjectedWireByteBound
	}
	return projectedRecordWireByteBound(m.OSV.Count+m.VEX.Count, lim.frameBytes)
}

func projectedRecordWireByteBound(recordCount int64, configuredFrameLimit int) (int64, error) {
	frameLimit := configuredFrameLimit
	if frameLimit > maxProjectionFrameBytes {
		frameLimit = maxProjectionFrameBytes
	}
	if recordCount < 0 || recordCount == math.MaxInt64 || frameLimit <= 0 {
		return 0, errProjectedWireByteBound
	}
	frameCount := recordCount + 1
	framedBytes := int64(frameLimit) + 4
	if frameCount > math.MaxInt64/framedBytes {
		return 0, errProjectedWireByteBound
	}
	return frameCount * framedBytes, nil
}

type workBudget struct {
	mu    sync.Mutex
	limit int64
	used  int64
	peak  int64
}

func (b *workBudget) reserve(n int64) error {
	b.mu.Lock()
	defer b.mu.Unlock()
	if n < 0 || n > b.limit-b.used {
		return errWorkCap
	}
	b.used += n
	if b.used > b.peak {
		b.peak = b.used
	}
	return nil
}

func (b *workBudget) release(n int64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.used -= n
	if b.used < 0 {
		panic("ubuntu feed helper work budget underflow")
	}
}

func (b *workBudget) snapshot() (used, peak int64) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.used, b.peak
}

type budgetWriter struct {
	w       io.Writer
	budget  *workBudget
	written int64
}

func (w *budgetWriter) Write(p []byte) (int, error) {
	if err := w.budget.reserve(int64(len(p))); err != nil {
		return 0, err
	}
	n, err := w.w.Write(p)
	if n < 0 || n > len(p) {
		w.budget.release(int64(len(p)))
		return 0, newDiagnostic("invalid file write count")
	}
	if n < len(p) {
		w.budget.release(int64(len(p) - n))
	}
	w.written += int64(n)
	if err == nil && n != len(p) {
		err = io.ErrShortWrite
	}
	return n, err
}

func safeHeader(h *tar.Header, lim limits) error {
	name := strings.TrimSuffix(h.Name, "/")
	if name == "" || int64(len(h.Name)) > lim.pathBytes || strings.ContainsAny(h.Name, "\\\x00") || path.IsAbs(h.Name) || path.Clean(name) != name || name == ".." || strings.HasPrefix(name, "../") {
		return diagnosticf("unsafe path %q", h.Name)
	}
	if h.Size < 0 || h.Size > lim.fileBytes {
		return diagnosticf("file cap exceeded for %q", h.Name)
	}
	if !isRegularTarType(h.Typeflag) && h.Typeflag != tar.TypeDir {
		return diagnosticf("unsupported type %d for %q", h.Typeflag, h.Name)
	}
	return nil
}

func validateIdentity(kind, cve string, raw []byte) error {
	return validateIdentityWithLimits(kind, cve, raw, defaultProjectionLimits())
}

func validateIdentityWithLimits(kind, cve string, raw []byte, projectionLimits projectionLimits) error {
	_, err := preflightDocumentStructure(kind, cve, raw, projectionLimits)
	return err
}

func validTimestamp(value string) bool {
	if value == "" {
		return false
	}
	_, err := time.Parse(time.RFC3339Nano, value)
	return err == nil
}

func archiveCVE(kind, name string) (string, bool, error) {
	re := osvPath
	prefix := "osv/cve/"
	if kind == vexKind {
		re = vexPath
		prefix = "vex/cve/"
	}
	match := re.FindStringSubmatch(name)
	if len(match) == 0 {
		if strings.HasPrefix(name, prefix) {
			return "", false, diagnosticf("unexpected %s CVE path %q", kind, name)
		}
		return "", false, nil
	}
	if match[1] != match[3] {
		return "", false, diagnosticf("%s CVE path year mismatch %q", kind, name)
	}
	return match[2], true, nil
}

type hardLimitReader struct {
	r         io.Reader
	remaining int64
}

func (r *hardLimitReader) Read(p []byte) (int, error) {
	if r.remaining == 0 {
		var one [1]byte
		n, err := r.r.Read(one[:])
		if n > 0 {
			return 0, newDiagnostic("expanded archive cap exceeded")
		}
		return 0, err
	}
	if int64(len(p)) > r.remaining {
		p = p[:int(r.remaining)]
	}
	n, err := r.r.Read(p)
	r.remaining -= int64(n)
	return n, err
}

type archiveInput struct {
	file *os.File
	info os.FileInfo
	size int64
}

func (input *archiveInput) close() {
	if input != nil && input.file != nil {
		_ = input.file.Close()
	}
}

func openArchive(filename, kind string, lim limits) (*archiveInput, error) {
	st, err := os.Lstat(filename)
	if err != nil {
		return nil, err
	}
	if !st.Mode().IsRegular() || st.Size() < 0 || st.Size() > lim.archiveBytes {
		return nil, newDiagnostic("unsafe or oversized input archive")
	}
	f, err := os.Open(filename)
	if err != nil {
		return nil, err
	}
	openedInfo, err := f.Stat()
	if err != nil || !openedInfo.Mode().IsRegular() || openedInfo.Size() != st.Size() || !os.SameFile(st, openedInfo) {
		_ = f.Close()
		return nil, newDiagnostic("archive changed while opening")
	}
	input := &archiveInput{file: f, info: openedInfo, size: openedInfo.Size()}
	if lim.afterArchiveOpen != nil {
		if err := lim.afterArchiveOpen(kind); err != nil {
			input.close()
			return nil, err
		}
	}
	return input, nil
}

type archiveRunState struct {
	chunk         []runRecord
	chunkBytes    int64
	chunkLimit    int64
	runs          []runFile
	singleRunRefs []ref
	async         bool
	flushCh       chan flushJob
	doneCh        chan struct{}
	flushErrMu    sync.Mutex
	flushErr      error
}

type preparedArchive struct {
	inv           inventory
	runs          []runFile
	singleRunRefs []ref
}

func prepareChunkLimit(lim limits, parallelKinds, asyncFlush bool) int64 {
	slots := int64(1)
	if parallelKinds {
		slots *= 2
	}
	if asyncFlush {
		slots *= 2
	}
	chunkLimit := lim.chunkBytes / slots
	if chunkLimit < 1 {
		return 1
	}
	return chunkLimit
}

type flushJob struct {
	chunk          []runRecord
	finalSingleRun bool
}

func (state *archiveRunState) startFlusher(kind, outDir string, lim limits, budget *workBudget) {
	if lim.workBytes < parallelPrepareWorkThreshold {
		return
	}
	state.async = true
	state.flushCh = make(chan flushJob)
	state.doneCh = make(chan struct{})
	go func() {
		defer close(state.doneCh)
		for job := range state.flushCh {
			if state.getFlushErr() == nil {
				if err := state.flushChunk(job.chunk, kind, outDir, lim, budget, job.finalSingleRun); err != nil {
					state.setFlushErr(err)
				}
			}
			job.chunk = nil
		}
	}()
}

func (state *archiveRunState) setFlushErr(err error) {
	state.flushErrMu.Lock()
	if state.flushErr == nil {
		state.flushErr = err
	}
	state.flushErrMu.Unlock()
}

func (state *archiveRunState) getFlushErr() error {
	state.flushErrMu.Lock()
	err := state.flushErr
	state.flushErrMu.Unlock()
	return err
}

func (state *archiveRunState) closeFlusher() error {
	if !state.async {
		return nil
	}
	close(state.flushCh)
	<-state.doneCh
	state.async = false
	return state.getFlushErr()
}

func boundedPrepareWorkers() int {
	n := runtime.GOMAXPROCS(0)
	if n > 2 {
		return 2
	}
	if n < 1 {
		return 1
	}
	return n
}

func validateAndHashChunk(kind string, chunk []runRecord, projectionLimits projectionLimits) error {
	if len(chunk) == 0 {
		return nil
	}
	workers := boundedPrepareWorkers()
	if workers == 1 || len(chunk) < 4 {
		for i := range chunk {
			if err := validateIdentityWithLimits(kind, chunk[i].CVE, chunk[i].Raw, projectionLimits); err != nil {
				return fmt.Errorf("%s: %w", chunk[i].name, err)
			}
			chunk[i].digest = sha256.Sum256(chunk[i].Raw)
			chunk[i].hasDigest = true
		}
		return nil
	}
	errs := make([]error, len(chunk))
	jobs := make(chan int, workers*4)
	var wg sync.WaitGroup
	for w := 0; w < workers; w++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for idx := range jobs {
				if err := validateIdentityWithLimits(kind, chunk[idx].CVE, chunk[idx].Raw, projectionLimits); err != nil {
					errs[idx] = fmt.Errorf("%s: %w", chunk[idx].name, err)
					continue
				}
				chunk[idx].digest = sha256.Sum256(chunk[idx].Raw)
				chunk[idx].hasDigest = true
			}
		}()
	}
	for i := range chunk {
		jobs <- i
	}
	close(jobs)
	wg.Wait()
	for _, err := range errs {
		if err != nil {
			return err
		}
	}
	return nil
}

func (state *archiveRunState) flush(kind, outDir string, lim limits, budget *workBudget, finalSingleRun bool) error {
	if len(state.chunk) == 0 {
		return state.getFlushErr()
	}
	chunk := state.chunk
	state.chunk = make([]runRecord, 0, 1024)
	state.chunkBytes = 0
	if state.async {
		if err := state.getFlushErr(); err != nil {
			return err
		}
		state.flushCh <- flushJob{chunk: chunk, finalSingleRun: finalSingleRun}
		return state.getFlushErr()
	}
	return state.flushChunk(chunk, kind, outDir, lim, budget, finalSingleRun)
}

func (state *archiveRunState) flushChunk(chunk []runRecord, kind, outDir string, lim limits, budget *workBudget, finalSingleRun bool) error {
	if len(chunk) == 0 {
		return nil
	}
	if err := validateAndHashChunk(kind, chunk, lim.projection); err != nil {
		return err
	}
	sort.Slice(chunk, func(i, j int) bool { return chunk[i].CVE < chunk[j].CVE })
	for i := 1; i < len(chunk); i++ {
		if chunk[i-1].CVE == chunk[i].CVE {
			return diagnosticf("duplicate CVE %s", chunk[i].CVE)
		}
	}
	destination := filepath.Join(outDir, fmt.Sprintf(".%s-run-%06d.zst", kind, len(state.runs)))
	level := zstd.SpeedFastest
	syncDisk := false
	if finalSingleRun {
		level = zstd.SpeedDefault
		syncDisk = true
	}
	size, err := writeRunAtomicOptions(destination, budget, syncDisk, level, func(yield func(runRecord) error) error {
		for i := range chunk {
			if err := yield(chunk[i]); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return err
	}
	if finalSingleRun {
		refs := make([]ref, len(chunk))
		for i := range chunk {
			refs[i] = ref{CVE: chunk[i].CVE}
		}
		state.singleRunRefs = refs
	} else {
		state.singleRunRefs = nil
	}
	state.runs = append(state.runs, runFile{path: destination, size: size})
	return nil
}

func isRegularTarType(typeFlag byte) bool {
	return typeFlag == tar.TypeReg || typeFlag == legacyTarRegularType
}

func consumeArchiveMember(tr *tar.Reader, header *tar.Header, kind, outDir string, lim limits, budget *workBudget, inv *inventory, state *archiveRunState, flushedEarlier *bool) error {
	cve, matched, err := archiveCVE(kind, header.Name)
	if err != nil {
		if header.Typeflag == tar.TypeDir && strings.HasPrefix(header.Name, kind+"/cve/") {
			return nil
		}
		return err
	}
	if !matched {
		if isRegularTarType(header.Typeflag) {
			if _, err := io.Copy(io.Discard, tr); err != nil {
				return fmt.Errorf("read ignored %s member: %w", kind, err)
			}
		}
		return nil
	}
	if !isRegularTarType(header.Typeflag) {
		return newDiagnostic("CVE member not regular")
	}
	raw := make([]byte, int(header.Size))
	if _, err := io.ReadFull(tr, raw); err != nil {
		return newDiagnostic("truncated member")
	}
	cost := int64(runHeaderBytes + len(cve) + len(raw))
	if len(state.chunk) > 0 && state.chunkBytes > state.chunkLimit-cost {
		*flushedEarlier = true
		if err := state.flush(kind, outDir, lim, budget, false); err != nil {
			return err
		}
	}
	state.chunk = append(state.chunk, runRecord{CVE: cve, Raw: raw, name: header.Name})
	state.chunkBytes += cost
	inv.Count++
	return nil
}

func readArchiveMembers(tr *tar.Reader, kind, outDir string, lim limits, budget *workBudget, inv *inventory, state *archiveRunState, flushedEarlier *bool) error {
	for {
		header, err := tr.Next()
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return fmt.Errorf("read %s tar: %w", kind, err)
		}
		inv.Members++
		if inv.Members > lim.members {
			return newDiagnostic("member cap exceeded")
		}
		if err := safeHeader(header, lim); err != nil {
			return err
		}
		if header.Size > lim.totalBytes-inv.Total {
			return newDiagnostic("total cap exceeded")
		}
		inv.Total += header.Size
		if err := consumeArchiveMember(tr, header, kind, outDir, lim, budget, inv, state, flushedEarlier); err != nil {
			return err
		}
	}
}

func prepareOne(input *archiveInput, kind, outDir string, lim limits, budget *workBudget) (inventory, error) {
	prepared, err := prepareArchiveRuns(input, kind, outDir, lim, budget, false)
	if err != nil {
		return prepared.inv, err
	}
	return finalizePreparedRuns(prepared, outDir, lim, budget)
}

func prepareArchiveRuns(input *archiveInput, kind, outDir string, lim limits, budget *workBudget, parallelKinds bool) (preparedArchive, error) {
	inv := inventory{Kind: kind, Spool: kind + ".spool", ArchiveBytes: input.size}
	if _, err := input.file.Seek(0, io.SeekStart); err != nil {
		return preparedArchive{inv: inv}, err
	}
	hasher := sha256.New()
	limited := &io.LimitedReader{R: input.file, N: input.size}
	hashed := io.TeeReader(limited, hasher)
	buffered := bufio.NewReaderSize(hashed, runReaderBufferBytes)
	xr, err := (xz.ReaderConfig{DictCap: lim.dictBytes}).NewReader(buffered)
	if err != nil {
		return preparedArchive{inv: inv}, fmt.Errorf("open %s xz: %w", kind, err)
	}
	expandedCap := lim.totalBytes + lim.members*2048 + 1<<20
	capped := &hardLimitReader{r: xr, remaining: expandedCap}
	state := archiveRunState{chunk: make([]runRecord, 0, 1024)}
	state.startFlusher(kind, outDir, lim, budget)
	state.chunkLimit = prepareChunkLimit(lim, parallelKinds, state.async)
	defer func() { _ = state.closeFlusher() }()
	flushedEarlier := false
	if err := readArchiveMembers(tar.NewReader(capped), kind, outDir, lim, budget, &inv, &state, &flushedEarlier); err != nil {
		if fErr := state.closeFlusher(); fErr != nil {
			return preparedArchive{inv: inv}, fErr
		}
		return preparedArchive{inv: inv}, err
	}
	if _, err := io.Copy(io.Discard, capped); err != nil {
		return preparedArchive{inv: inv}, fmt.Errorf("finish %s xz stream: %w", kind, err)
	}
	if _, err := io.Copy(io.Discard, buffered); err != nil || limited.N != 0 {
		return preparedArchive{inv: inv}, diagnosticf("%s archive changed during preparation", kind)
	}
	consumedInfo, err := input.file.Stat()
	if err != nil || !consumedInfo.Mode().IsRegular() || consumedInfo.Size() != input.size || !os.SameFile(input.info, consumedInfo) {
		return preparedArchive{inv: inv}, diagnosticf("%s archive changed during preparation", kind)
	}
	inv.ArchiveSHA256 = hex.EncodeToString(hasher.Sum(nil))
	if err := state.flush(kind, outDir, lim, budget, !flushedEarlier); err != nil {
		return preparedArchive{inv: inv}, err
	}
	if err := state.closeFlusher(); err != nil {
		return preparedArchive{inv: inv}, err
	}
	if inv.Count == 0 {
		return preparedArchive{inv: inv}, newDiagnostic("empty required CVE tree")
	}
	return preparedArchive{
		inv:           inv,
		runs:          state.runs,
		singleRunRefs: state.singleRunRefs,
	}, nil
}

func finalizePreparedRuns(prepared preparedArchive, outDir string, lim limits, budget *workBudget) (inventory, error) {
	inv := prepared.inv
	inv.InitialRuns = len(prepared.runs)
	var final runFile
	var passes int
	var refs []ref
	var err error
	if len(prepared.runs) == 1 {
		final = prepared.runs[0]
		refs = prepared.singleRunRefs
	} else {
		final, passes, refs, err = collapseRunsWithRefs(inv.Kind, outDir, prepared.runs, inv.Count, lim, budget)
		if err != nil {
			return inv, err
		}
	}
	inv.MergePasses = passes
	spoolPath := filepath.Join(outDir, inv.Spool)
	if err := os.Rename(final.path, spoolPath); err != nil {
		return inv, err
	}
	if err := syncDirectory(outDir); err != nil {
		return inv, err
	}
	inv.SpoolBytes = final.size
	if int64(len(refs)) != inv.Count {
		return inv, diagnosticf("sort run count %d does not match expected %d", len(refs), inv.Count)
	}
	inv.Refs = refs
	return inv, nil
}

func writeRunAtomic(destination string, budget *workBudget, produce func(func(runRecord) error) error) (int64, error) {
	return writeRunAtomicOptions(destination, budget, true, zstd.SpeedDefault, produce)
}

func writeRunAtomicOptions(destination string, budget *workBudget, syncDisk bool, level zstd.EncoderLevel, produce func(func(runRecord) error) error) (int64, error) {
	return writeRunStreamAtomicOptions(destination, budget, syncDisk, level, func(zw io.Writer) error {
		return produce(func(record runRecord) error { return writeRunRecord(zw, record) })
	})
}

func writeRunStreamAtomicOptions(destination string, budget *workBudget, syncDisk bool, level zstd.EncoderLevel, write func(io.Writer) error) (int64, error) {
	return writeAtomicOptions(destination, budget, syncDisk, func(w io.Writer) error {
		zw, err := zstd.NewWriter(w,
			zstd.WithEncoderLevel(level),
			zstd.WithEncoderConcurrency(1),
			zstd.WithWindowSize(8<<20),
			zstd.WithLowerEncoderMem(true),
			zstd.WithEncoderCRC(true),
		)
		if err != nil {
			return err
		}
		writeErr := write(zw)
		closeErr := zw.Close()
		if writeErr != nil {
			return writeErr
		}
		return closeErr
	})
}

func writeAtomic(destination string, budget *workBudget, write func(io.Writer) error) (int64, error) {
	return writeAtomicOptions(destination, budget, true, write)
}

func writeAtomicOptions(destination string, budget *workBudget, syncDisk bool, write func(io.Writer) error) (size int64, err error) {
	temporary := destination + ".tmp"
	f, err := os.OpenFile(temporary, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0o600)
	if err != nil {
		return 0, err
	}
	buf := bufio.NewWriterSize(f, runWriterBufferBytes)
	bw := &budgetWriter{w: buf, budget: budget}
	committed := false
	defer func() {
		if !committed {
			_ = f.Close()
			_ = os.Remove(temporary)
			budget.release(bw.written)
		}
	}()
	if err = write(bw); err != nil {
		return 0, err
	}
	if err = buf.Flush(); err != nil {
		return 0, err
	}
	if syncDisk {
		if err = f.Sync(); err != nil {
			return 0, err
		}
	}
	if err = f.Close(); err != nil {
		return 0, err
	}
	if err = os.Rename(temporary, destination); err != nil {
		return 0, err
	}
	if syncDisk {
		if err = syncDirectory(filepath.Dir(destination)); err != nil {
			_ = os.Remove(destination)
			return 0, err
		}
	}
	committed = true
	return bw.written, nil
}

func syncDirectory(directory string) error {
	f, err := os.Open(directory)
	if err != nil {
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	return f.Close()
}

func writeRunRecord(w io.Writer, record runRecord) error {
	if uint64(len(record.CVE)) > uint64(^uint32(0)) || uint64(len(record.Raw)) > uint64(^uint32(0)) {
		return newDiagnostic("run record too large")
	}
	var header [runHeaderBytes]byte
	binary.BigEndian.PutUint32(header[0:4], uint32(len(record.CVE)))
	binary.BigEndian.PutUint32(header[4:8], uint32(len(record.Raw)))
	digest := record.digest
	if !record.hasDigest {
		digest = sha256.Sum256(record.Raw)
	}
	copy(header[8:], digest[:])
	if err := writeAll(w, header[:]); err != nil {
		return err
	}
	if err := writeAll(w, []byte(record.CVE)); err != nil {
		return err
	}
	return writeAll(w, record.Raw)
}

func collapseRuns(kind, outDir string, runs []runFile, lim limits, budget *workBudget) (runFile, int, error) {
	final, passes, _, err := collapseRunsWithRefs(kind, outDir, runs, 0, lim, budget)
	return final, passes, err
}

func collapseRunsWithRefs(kind, outDir string, runs []runFile, expectedCount int64, lim limits, budget *workBudget) (runFile, int, []ref, error) {
	if len(runs) == 0 {
		return runFile{}, 0, nil, newDiagnostic("no sort runs")
	}
	if len(runs) == 1 {
		return runs[0], 0, nil, nil
	}
	mergeFanIn, err := boundedMergeFanIn(lim)
	if err != nil {
		return runFile{}, 0, nil, err
	}
	passes := 0
	var finalRefs []ref
	for len(runs) > 1 {
		passes++
		finalPass := len(runs) <= mergeFanIn
		next := make([]runFile, 0, (len(runs)+mergeFanIn-1)/mergeFanIn)
		for start := 0; start < len(runs); start += mergeFanIn {
			end := start + mergeFanIn
			if end > len(runs) {
				end = len(runs)
			}
			group := runs[start:end]
			if len(group) == 1 {
				next = append(next, group[0])
				continue
			}
			destination := filepath.Join(outDir, fmt.Sprintf(".%s-merge-%03d-%06d.zst", kind, passes, len(next)))
			var collect *[]ref
			if finalPass && expectedCount > 0 {
				refs := make([]ref, 0, int(expectedCount))
				collect = &refs
			}
			merged, err := mergeRunGroupOptions(destination, group, lim, budget, finalPass, collect)
			if err != nil {
				return runFile{}, passes, nil, err
			}
			if collect != nil {
				finalRefs = *collect
			}
			next = append(next, merged)
		}
		runs = next
	}
	return runs[0], passes, finalRefs, nil
}

// mergeResidentCapacity returns the number of run readers that fit while
// reserving each decoder, each cursor's buffered reader and maximum-length CVE
// key, one shared payload-copy and replacement reservation, and the merge
// writer.
func mergeResidentCapacity(lim limits) (int64, error) {
	if err := validateLimits(lim); err != nil {
		return 0, err
	}
	cursorBytes := runReaderBufferBytes + lim.pathBytes
	if lim.residentBytes <= mergeWriterResidentBytes || cursorBytes > lim.residentBytes-mergeWriterResidentBytes {
		return 0, errResidentCap
	}
	available := lim.residentBytes - mergeWriterResidentBytes - cursorBytes
	perReader := lim.decoderBytes + cursorBytes
	return available / perReader, nil
}

func boundedMergeFanIn(lim limits) (int, error) {
	capacity, err := mergeResidentCapacity(lim)
	if err != nil {
		return 0, err
	}
	if capacity < 2 {
		return 0, errResidentCap
	}
	if capacity > int64(lim.fanIn) {
		return lim.fanIn, nil
	}
	return int(capacity), nil
}

func requireMergeResidentCapacity(sourceCount int, lim limits) error {
	if sourceCount <= 0 {
		return newDiagnostic("no sort runs")
	}
	capacity, err := mergeResidentCapacity(lim)
	if err != nil {
		return err
	}
	if int64(sourceCount) > capacity {
		return errResidentCap
	}
	return nil
}

func mergeRunGroup(destination string, sources []runFile, lim limits, budget *workBudget) (runFile, error) {
	return mergeRunGroupOptions(destination, sources, lim, budget, true, nil)
}

func mergeRunGroupOptions(destination string, sources []runFile, lim limits, budget *workBudget, syncDisk bool, collectRefs *[]ref) (runFile, error) {
	if err := requireMergeResidentCapacity(len(sources), lim); err != nil {
		return runFile{}, err
	}
	readers := make([]*runReader, 0, len(sources))
	for _, source := range sources {
		r, err := openRun(source.path, lim)
		if err != nil {
			closeRunReaders(readers)
			return runFile{}, err
		}
		readers = append(readers, r)
	}
	defer closeRunReaders(readers)
	level := zstd.SpeedFastest
	if syncDisk {
		level = zstd.SpeedDefault
	}
	size, err := writeRunStreamAtomicOptions(destination, budget, syncDisk, level, func(zw io.Writer) error {
		queue := make(runHeap, 0, len(readers))
		for i, reader := range readers {
			record, err := reader.nextHeader(lim)
			if errors.Is(err, io.EOF) {
				continue
			}
			if err != nil {
				return err
			}
			heap.Push(&queue, runCursor{record: record, source: i})
		}
		scratch := make([]byte, runReaderBufferBytes)
		hasher := sha256.New()
		lastCVE := ""
		for queue.Len() > 0 {
			cursor := heap.Pop(&queue).(runCursor)
			if cursor.record.CVE == lastCVE {
				return diagnosticf("duplicate CVE %s", cursor.record.CVE)
			}
			lastCVE = cursor.record.CVE
			if collectRefs != nil {
				*collectRefs = append(*collectRefs, ref{CVE: cursor.record.CVE})
			}
			if err := readers[cursor.source].copyRecord(zw, cursor.record, scratch, hasher); err != nil {
				return err
			}
			record, err := readers[cursor.source].nextHeader(lim)
			if err == nil {
				heap.Push(&queue, runCursor{record: record, source: cursor.source})
			} else if !errors.Is(err, io.EOF) {
				return err
			}
		}
		return nil
	})
	if err != nil {
		return runFile{}, err
	}
	for _, source := range sources {
		if err := os.Remove(source.path); err != nil {
			return runFile{}, err
		}
		budget.release(source.size)
	}
	if syncDisk {
		if err := syncDirectory(filepath.Dir(destination)); err != nil {
			return runFile{}, err
		}
	}
	return runFile{path: destination, size: size}, nil
}

type runRecordHeader struct {
	CVE       string
	rawLength int64
	header    [runHeaderBytes]byte
}

type runCursor struct {
	record runRecordHeader
	source int
}

type runHeap []runCursor

func (h runHeap) Len() int { return len(h) }
func (h runHeap) Less(i, j int) bool {
	if h[i].record.CVE == h[j].record.CVE {
		return h[i].source < h[j].source
	}
	return h[i].record.CVE < h[j].record.CVE
}
func (h runHeap) Swap(i, j int) { h[i], h[j] = h[j], h[i] }
func (h *runHeap) Push(x any)   { *h = append(*h, x.(runCursor)) }
func (h *runHeap) Pop() any {
	old := *h
	n := len(old)
	x := old[n-1]
	*h = old[:n-1]
	return x
}

type runReader struct {
	file         *os.File
	decoder      *zstd.Decoder
	reader       *bufio.Reader
	recordLimit  int64
	records      int64
	decodedBytes int64
}

func openRun(filename string, lim limits) (*runReader, error) {
	return openRunWithRecordLimit(filename, lim, lim.members)
}

func openRunWithRecordLimit(filename string, lim limits, recordLimit int64) (*runReader, error) {
	if err := validateLimits(lim); err != nil {
		return nil, err
	}
	if recordLimit <= 0 || recordLimit > lim.members {
		return nil, newDiagnostic("invalid sort run record limit")
	}
	st, err := os.Lstat(filename)
	if err != nil || !st.Mode().IsRegular() {
		return nil, newDiagnostic("invalid sort run")
	}
	f, err := os.Open(filename)
	if err != nil {
		return nil, err
	}
	openedInfo, err := f.Stat()
	if err != nil || !openedInfo.Mode().IsRegular() || !os.SameFile(st, openedInfo) {
		_ = f.Close()
		return nil, newDiagnostic("sort run changed while opening")
	}
	decoder, err := newRunDecoder(f, lim)
	if err != nil {
		_ = f.Close()
		return nil, err
	}
	return &runReader{
		file:        f,
		decoder:     decoder,
		reader:      bufio.NewReaderSize(decoder, runDecoderBufferBytes),
		recordLimit: recordLimit,
	}, nil
}

func newRunDecoder(r io.Reader, lim limits) (*zstd.Decoder, error) {
	return zstd.NewReader(bufio.NewReaderSize(r, runFileBufferBytes),
		zstd.WithDecoderConcurrency(1),
		zstd.WithDecoderLowmem(true),
		zstd.WithDecoderMaxWindow(maxRunDecoderWindowBytes),
		zstd.WithDecoderMaxMemory(uint64(lim.decoderBytes)),
	)
}

func (r *runReader) close() {
	r.decoder.Close()
	_ = r.file.Close()
}

func closeRunReaders(readers []*runReader) {
	for _, reader := range readers {
		reader.close()
	}
}

func (r *runReader) nextHeader(lim limits) (runRecordHeader, error) {
	var header [runHeaderBytes]byte
	n, err := io.ReadFull(r.reader, header[:])
	if err != nil {
		if errors.Is(err, io.EOF) && n == 0 {
			return runRecordHeader{}, io.EOF
		}
		return runRecordHeader{}, fmt.Errorf("truncated sort run header: %w", err)
	}
	cveLength := int64(binary.BigEndian.Uint32(header[0:4]))
	rawLength := int64(binary.BigEndian.Uint32(header[4:8]))
	if cveLength <= 0 || cveLength > lim.pathBytes || rawLength < 0 || rawLength > lim.fileBytes {
		return runRecordHeader{}, newDiagnostic("invalid sort run record length")
	}
	if r.records >= r.recordLimit {
		return runRecordHeader{}, newDiagnostic("sort run record cap exceeded")
	}
	remaining := lim.decodedBytes - r.decodedBytes
	if remaining < int64(runHeaderBytes) {
		return runRecordHeader{}, newDiagnostic("sort run decoded byte cap exceeded")
	}
	remaining -= int64(runHeaderBytes)
	if cveLength > remaining {
		return runRecordHeader{}, newDiagnostic("sort run decoded byte cap exceeded")
	}
	remaining -= cveLength
	if rawLength > remaining {
		return runRecordHeader{}, newDiagnostic("sort run decoded byte cap exceeded")
	}
	r.decodedBytes += int64(runHeaderBytes) + cveLength + rawLength
	r.records++
	cve := make([]byte, int(cveLength))
	if _, err := io.ReadFull(r.reader, cve); err != nil {
		return runRecordHeader{}, fmt.Errorf("truncated sort run CVE: %w", err)
	}
	if !cveName.Match(cve) {
		return runRecordHeader{}, newDiagnostic("invalid sort run CVE")
	}
	return runRecordHeader{
		CVE:       string(cve),
		rawLength: rawLength,
		header:    header,
	}, nil
}

func (r *runReader) copyRecord(w io.Writer, record runRecordHeader, scratch []byte, hasher hash.Hash) error {
	if err := writeAll(w, record.header[:]); err != nil {
		return err
	}
	if err := writeAll(w, []byte(record.CVE)); err != nil {
		return err
	}
	return r.copyPayload(w, record, scratch, hasher)
}

func (r *runReader) copyPayload(w io.Writer, record runRecordHeader, scratch []byte, hasher hash.Hash) error {
	hasher.Reset()
	remaining := record.rawLength
	for remaining > 0 {
		chunk := scratch
		if int64(len(chunk)) > remaining {
			chunk = chunk[:int(remaining)]
		}
		if _, err := io.ReadFull(r.reader, chunk); err != nil {
			return fmt.Errorf("truncated sort run payload: %w", err)
		}
		_, _ = hasher.Write(chunk)
		if w != nil {
			if err := writeAll(w, chunk); err != nil {
				return err
			}
		}
		remaining -= int64(len(chunk))
	}
	var digest [sha256.Size]byte
	hasher.Sum(digest[:0])
	if !equalBytes(record.header[8:], digest[:]) {
		return newDiagnostic("sort run digest mismatch")
	}
	return nil
}

func (r *runReader) next(lim limits) (runRecord, error) {
	record, err := r.nextHeader(lim)
	if err != nil {
		return runRecord{}, err
	}
	raw := make([]byte, int(record.rawLength))
	if _, err := io.ReadFull(r.reader, raw); err != nil {
		return runRecord{}, fmt.Errorf("truncated sort run payload: %w", err)
	}
	digest := sha256.Sum256(raw)
	if !equalBytes(record.header[8:], digest[:]) {
		return runRecord{}, newDiagnostic("sort run digest mismatch")
	}
	return runRecord{CVE: record.CVE, Raw: raw}, nil
}

func equalBytes(a, b []byte) bool {
	if len(a) != len(b) {
		return false
	}
	var different byte
	for i := range a {
		different |= a[i] ^ b[i]
	}
	return different == 0
}

func scanRun(filename string, expected int64, lim limits) ([]ref, error) {
	if expected <= 0 || expected > lim.members || expected > int64(^uint(0)>>1) {
		return nil, newDiagnostic("invalid expected sort run count")
	}
	r, err := openRunWithRecordLimit(filename, lim, expected)
	if err != nil {
		return nil, err
	}
	defer r.close()
	refs := make([]ref, 0, int(expected))
	scratch := make([]byte, runReaderBufferBytes)
	hasher := sha256.New()
	lastCVE := ""
	for {
		record, err := r.nextHeader(lim)
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, err
		}
		if err := r.copyPayload(nil, record, scratch, hasher); err != nil {
			return nil, err
		}
		if record.CVE <= lastCVE {
			if record.CVE == lastCVE {
				return nil, diagnosticf("duplicate CVE %s", record.CVE)
			}
			return nil, newDiagnostic("sort run is not ordered")
		}
		lastCVE = record.CVE
		refs = append(refs, ref{CVE: record.CVE})
	}
	if int64(len(refs)) != expected {
		return nil, diagnosticf("sort run count %d does not match expected %d", len(refs), expected)
	}
	return refs, nil
}

func prepare(osv, vex, outDir string, lim limits) error {
	if err := validateLimits(lim); err != nil {
		return err
	}
	osvInput, err := openArchive(osv, osvKind, lim)
	if err != nil {
		return fmt.Errorf("inspect OSV archive: %w", err)
	}
	defer osvInput.close()
	vexInput, err := openArchive(vex, vexKind, lim)
	if err != nil {
		return fmt.Errorf("inspect VEX archive: %w", err)
	}
	defer vexInput.close()
	if osvInput.size > math.MaxInt64-vexInput.size {
		return newDiagnostic("input archive byte accounting overflow")
	}
	inputBytes := osvInput.size + vexInput.size
	budget := &workBudget{limit: lim.workBytes}
	if err := budget.reserve(inputBytes); err != nil {
		return fmt.Errorf("%w by input archives", errWorkCap)
	}
	if err := os.Mkdir(outDir, 0o700); err != nil {
		return err
	}
	ok := false
	defer func() {
		if !ok {
			_ = os.RemoveAll(outDir)
		}
	}()
	var o, v inventory
	var oErr, vErr error
	if lim.afterArchiveOpen == nil && lim.workBytes >= parallelPrepareWorkThreshold {
		var oPrepared, vPrepared preparedArchive
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			oPrepared, oErr = prepareArchiveRuns(osvInput, osvKind, outDir, lim, budget, true)
		}()
		go func() {
			defer wg.Done()
			vPrepared, vErr = prepareArchiveRuns(vexInput, vexKind, outDir, lim, budget, true)
		}()
		wg.Wait()
		if oErr == nil && vErr == nil {
			o, oErr = finalizePreparedRuns(oPrepared, outDir, lim, budget)
		}
		if oErr == nil && vErr == nil {
			v, vErr = finalizePreparedRuns(vPrepared, outDir, lim, budget)
		}
	} else {
		o, oErr = prepareOne(osvInput, osvKind, outDir, lim, budget)
		if oErr == nil {
			v, vErr = prepareOne(vexInput, vexKind, outDir, lim, budget)
		}
	}
	if oErr != nil {
		return oErr
	}
	if vErr != nil {
		return vErr
	}
	m := manifest{
		Version:           runVersion,
		ProjectionVersion: projectionVersion,
		OSV:               o,
		VEX:               v,
		InputBytes:        inputBytes,
		WorkLimitBytes:    lim.workBytes,
	}
	encoded, err := encodeManifest(&m, budget)
	if err != nil {
		return err
	}
	if _, err := writeAtomic(filepath.Join(outDir, "manifest.json"), budget, func(w io.Writer) error {
		return writeAll(w, encoded)
	}); err != nil {
		return err
	}
	ok = true
	return nil
}

func encodeManifest(m *manifest, budget *workBudget) ([]byte, error) {
	used, peak := budget.snapshot()
	for i := 0; i < 12; i++ {
		encoded, err := json.Marshal(m)
		if err != nil {
			return nil, err
		}
		workBytes := used + int64(len(encoded))
		peakBytes := peak
		if workBytes > peakBytes {
			peakBytes = workBytes
		}
		if m.WorkBytes == workBytes && m.PeakWorkBytes == peakBytes {
			if workBytes > budget.limit {
				return nil, errWorkCap
			}
			return encoded, nil
		}
		m.WorkBytes = workBytes
		m.PeakWorkBytes = peakBytes
	}
	return nil, newDiagnostic("manifest size did not converge")
}

func validateManifestHeader(m *manifest, lim limits) error {
	if m.Version != runVersion || m.ProjectionVersion != projectionVersion || m.OSV.Count <= 0 || m.VEX.Count <= 0 ||
		m.OSV.Kind != osvKind || m.VEX.Kind != vexKind ||
		m.OSV.Spool != "osv.spool" || m.VEX.Spool != "vex.spool" ||
		int64(len(m.OSV.Refs)) != m.OSV.Count || int64(len(m.VEX.Refs)) != m.VEX.Count ||
		m.WorkLimitBytes <= 0 || m.WorkLimitBytes > lim.workBytes ||
		m.InputBytes <= 0 || m.WorkBytes <= 0 || m.PeakWorkBytes < m.WorkBytes ||
		m.PeakWorkBytes > m.WorkLimitBytes || m.WorkBytes > m.WorkLimitBytes {
		return newDiagnostic("invalid manifest")
	}
	return nil
}

func validateManifestAccounting(manifestBytes int64, m *manifest, lim limits) error {
	if m.OSV.ArchiveBytes <= 0 || m.OSV.ArchiveBytes > lim.archiveBytes ||
		m.VEX.ArchiveBytes <= 0 || m.VEX.ArchiveBytes > lim.archiveBytes ||
		m.InputBytes != m.OSV.ArchiveBytes+m.VEX.ArchiveBytes ||
		m.WorkBytes != m.InputBytes+m.OSV.SpoolBytes+m.VEX.SpoolBytes+manifestBytes {
		return newDiagnostic("invalid manifest work accounting")
	}
	return nil
}

func validateManifestInventory(dir string, inv *inventory, m *manifest, lim limits) error {
	if inv.Count > lim.members || inv.Members < inv.Count || inv.Members > lim.members ||
		inv.Total < 0 || inv.Total > lim.totalBytes || inv.SpoolBytes <= 0 ||
		inv.SpoolBytes > m.WorkLimitBytes || inv.InitialRuns <= 0 ||
		int64(inv.InitialRuns) > inv.Count || inv.MergePasses < 0 ||
		(inv.InitialRuns == 1 && inv.MergePasses != 0) ||
		(inv.InitialRuns > 1 && inv.MergePasses == 0) {
		return newDiagnostic("invalid manifest inventory")
	}
	if len(inv.ArchiveSHA256) != sha256.Size*2 {
		return newDiagnostic("invalid manifest archive digest")
	}
	if _, err := hex.DecodeString(inv.ArchiveSHA256); err != nil {
		return newDiagnostic("invalid manifest archive digest")
	}
	last := ""
	for _, entry := range inv.Refs {
		if !cveName.MatchString(entry.CVE) || entry.CVE <= last {
			return newDiagnostic("invalid manifest references")
		}
		last = entry.CVE
	}
	st, err := os.Lstat(filepath.Join(dir, inv.Spool))
	if err != nil || !st.Mode().IsRegular() || st.Size() != inv.SpoolBytes {
		return newDiagnostic("invalid manifest spool")
	}
	return nil
}

func validateManifest(dir string, manifestBytes int64, m *manifest, lim limits) error {
	if err := validateManifestHeader(m, lim); err != nil {
		return err
	}
	if err := validateManifestAccounting(manifestBytes, m, lim); err != nil {
		return err
	}
	for _, inv := range []*inventory{&m.OSV, &m.VEX} {
		if err := validateManifestInventory(dir, inv, m, lim); err != nil {
			return err
		}
	}
	return nil
}

type frameCreditLimiter struct {
	in        io.Reader
	remaining int64
}

func newFrameCreditLimiter(in io.Reader, initialCredits int) (*frameCreditLimiter, error) {
	if initialCredits < 0 {
		return nil, newDiagnostic("invalid credit frame limit")
	}
	if initialCredits == 0 {
		return nil, nil
	}
	if in == nil {
		return nil, newDiagnostic("credit stream requires stdin reader")
	}
	return &frameCreditLimiter{in: in, remaining: int64(initialCredits)}, nil
}

func (c *frameCreditLimiter) consume() error {
	if c == nil {
		return nil
	}
	for c.remaining == 0 {
		// Erlang Ports opened with {:packet, 4} frame both stdout and stdin with
		// a 4-byte big-endian length prefix, so a 4-byte uint32 credit grant
		// arrives as <<4::32-big, grant::32-big>>.
		var frame [8]byte
		if _, err := io.ReadFull(c.in, frame[:]); err != nil {
			return fmt.Errorf("read stream credit grant: %w", err)
		}
		if binary.BigEndian.Uint32(frame[0:4]) != 4 {
			return newDiagnostic("invalid stream credit frame length")
		}
		grant := int64(binary.BigEndian.Uint32(frame[4:8]))
		if grant <= 0 {
			return newDiagnostic("invalid zero stream credit grant")
		}
		c.remaining += grant
	}
	c.remaining--
	return nil
}

func streamPrepared(dir string, out io.Writer, lim limits) error {
	// The terminal frame plus a zero process exit is the stream's commit marker.
	// Callers may receive complete record frames before a late error; the loader
	// commits them per chunk as unpromoted rows and does not promote or withdraw
	// current advisories without a validated terminal frame.
	return streamPreparedWithCredits(dir, "", out, nil, 0, lim)
}

func streamPreparedWithCredits(dir, knownDocumentsPath string, out io.Writer, creditIn io.Reader, creditFrames int, lim limits) error {
	known, err := readKnownDocuments(knownDocumentsPath, lim)
	if err != nil {
		return err
	}
	credits, err := newFrameCreditLimiter(creditIn, creditFrames)
	if err != nil {
		return err
	}
	return projectPreparedWithCredits(dir, out, credits, known, lim)
}

func projectPrepared(dir string, out io.Writer, lim limits) error {
	return projectPreparedWithCredits(dir, out, nil, nil, lim)
}

func projectPreparedWithCredits(dir string, out io.Writer, credits *frameCreditLimiter, known knownDocuments, lim limits) error {
	if err := validateLimits(lim); err != nil {
		return err
	}
	manifestPath := filepath.Join(dir, "manifest.json")
	st, err := os.Lstat(manifestPath)
	if err != nil || !st.Mode().IsRegular() || st.Size() > 32<<20 {
		return newDiagnostic("invalid manifest file")
	}
	b, err := os.ReadFile(manifestPath)
	if err != nil {
		return err
	}
	var m manifest
	if err := json.Unmarshal(b, &m); err != nil {
		return newDiagnostic("invalid manifest")
	}
	if err := validateManifest(dir, st.Size(), &m, lim); err != nil {
		return err
	}
	or, err := openRunWithRecordLimit(filepath.Join(dir, m.OSV.Spool), lim, m.OSV.Count)
	if err != nil {
		return err
	}
	defer or.close()
	vr, err := openRunWithRecordLimit(filepath.Join(dir, m.VEX.Spool), lim, m.VEX.Count)
	if err != nil {
		return err
	}
	defer vr.close()
	return projectPreparedPass(or, vr, &m, out, credits, known, lim)
}

func projectPreparedPass(or, vr *runReader, m *manifest, out io.Writer, credits *frameCreditLimiter, known knownDocuments, lim limits) error {
	oRecord, oErr := or.next(lim)
	vRecord, vErr := vr.next(lim)
	oi, vi, records, unchanged := 0, 0, int64(0), int64(0)
	projection := newProjectionState()
	wireLimit, err := projectedManifestWireByteBound(m, lim)
	if err != nil {
		return err
	}
	if lim.encodedBytes > 0 && lim.encodedBytes < wireLimit {
		wireLimit = lim.encodedBytes
	}
	wire := wireCounters{limit: wireLimit}
	for !errors.Is(oErr, io.EOF) || !errors.Is(vErr, io.EOF) {
		if oErr != nil && !errors.Is(oErr, io.EOF) {
			return oErr
		}
		if vErr != nil && !errors.Is(vErr, io.EOF) {
			return vErr
		}
		var cve string
		var oraw, vraw []byte
		switch {
		case errors.Is(vErr, io.EOF) || (oErr == nil && oRecord.CVE < vRecord.CVE):
			cve, oraw = oRecord.CVE, oRecord.Raw
			if oi >= len(m.OSV.Refs) || m.OSV.Refs[oi].CVE != cve {
				return newDiagnostic("OSV spool does not match manifest")
			}
			oi++
			oRecord, oErr = or.next(lim)
		case errors.Is(oErr, io.EOF) || vRecord.CVE < oRecord.CVE:
			cve, vraw = vRecord.CVE, vRecord.Raw
			if vi >= len(m.VEX.Refs) || m.VEX.Refs[vi].CVE != cve {
				return newDiagnostic("VEX spool does not match manifest")
			}
			vi++
			vRecord, vErr = vr.next(lim)
		default:
			cve, oraw, vraw = oRecord.CVE, oRecord.Raw, vRecord.Raw
			if oi >= len(m.OSV.Refs) || vi >= len(m.VEX.Refs) || m.OSV.Refs[oi].CVE != cve || m.VEX.Refs[vi].CVE != cve {
				return newDiagnostic("paired spools do not match manifest")
			}
			oi++
			vi++
			oRecord, oErr = or.next(lim)
			vRecord, vErr = vr.next(lim)
		}
		if known.match(cve, oraw, vraw) {
			if err := emitUnchangedRecord(cve, out, credits, lim, &wire); err != nil {
				return err
			}
			unchanged++
		} else if err := emitProjectedRecord(cve, oraw, vraw, m, projection, out, credits, lim, &wire); err != nil {
			return err
		}
		records++
	}
	if oi != len(m.OSV.Refs) || vi != len(m.VEX.Refs) {
		return newDiagnostic("spool ended before manifest references")
	}
	control := terminalDTO{
		ProtocolVersion:               projectionVersion,
		CVECount:                      records,
		RecordCount:                   records,
		UnchangedCount:                unchanged,
		OSVDocumentCount:              projection.counters.OSVDocuments,
		VEXDocumentCount:              projection.counters.VEXDocuments,
		OSVCount:                      m.OSV.Count,
		VEXCount:                      m.VEX.Count,
		WithdrawnDocumentCount:        projection.counters.WithdrawnDocuments,
		VEXTombstoneCount:             projection.counters.VEXTombstones,
		OSVAffectedEntryCount:         projection.counters.OSVAffectedEntries,
		VEXStatementCount:             projection.counters.VEXStatements,
		LogicalProductOccurrenceCount: projection.counters.LogicalProductOccurrences,
		UniqueProductCount:            int64(len(projection.seenProducts)),
		UniqueProductSetCount:         int64(len(projection.seenSets)),
		AssertionCount:                projection.counters.Assertions,
		UnscopedProductCount:          projection.counters.UnscopedProducts,
		RepairedSourcePURLCount:       projection.counters.RepairedSourcePURLs,
		OSVMembers:                    m.OSV.Members,
		VEXMembers:                    m.VEX.Members,
		OSVSpoolBytes:                 m.OSV.SpoolBytes,
		VEXSpoolBytes:                 m.VEX.SpoolBytes,
		PeakWorkBytes:                 m.PeakWorkBytes,
	}
	encoded, err := marshalTerminal(control, wire)
	if err != nil {
		return err
	}
	return writeCountedTypedFrame(out, controlFrame, encoded, lim.frameBytes, &wire)
}

func emitProjectedRecord(cve string, oraw, vraw []byte, m *manifest, projection *projectionState, out io.Writer, credits *frameCreditLimiter, lim limits, wire *wireCounters) error {
	projected, err := projectRecordWithLimits(cve, oraw, vraw, m.OSV.ArchiveSHA256, m.VEX.ArchiveSHA256, projection, lim.projection)
	if err != nil {
		return err
	}
	encoded, err := json.Marshal(projected)
	if err != nil {
		return err
	}
	if err := credits.consume(); err != nil {
		return err
	}
	if err := writeCountedTypedFrame(out, recordFrame, encoded, lim.frameBytes, wire); err != nil {
		if errors.Is(err, errEncodedOutputCap) {
			return err
		}
		return fmt.Errorf("%s projection frame: %w", cve, err)
	}
	return nil
}

// emitUnchangedRecord replaces the projection of a CVE whose source documents are
// the ones already stored. It names the CVE only: the consumer keeps the stored
// record, and a later record that shares its products carries their definitions.
func emitUnchangedRecord(cve string, out io.Writer, credits *frameCreditLimiter, lim limits, wire *wireCounters) error {
	encoded, err := json.Marshal(ref{CVE: cve})
	if err != nil {
		return err
	}
	if err := credits.consume(); err != nil {
		return err
	}
	return writeCountedTypedFrame(out, unchangedFrame, encoded, lim.frameBytes, wire)
}

type wireCounters struct {
	bytes    int64
	frames   int64
	maxFrame int64
	limit    int64
}

func writeCountedTypedFrame(w io.Writer, frameType byte, encoded []byte, configuredLimit int, counters *wireCounters) error {
	frameBytes, err := checkedCollectionSize(1, len(encoded))
	if err != nil {
		return newDiagnostic("frame size overflow")
	}
	frameLimit := configuredLimit
	if frameLimit > maxProjectionFrameBytes {
		frameLimit = maxProjectionFrameBytes
	}
	if frameLimit <= 0 || frameBytes > frameLimit || uint64(frameBytes) > uint64(^uint32(0)) {
		return diagnosticf("frame cap exceeded: %d > %d bytes", frameBytes, frameLimit)
	}
	totalFrameBytes := int64(4 + frameBytes)
	if counters.limit <= 0 || counters.bytes < 0 || counters.bytes > counters.limit || totalFrameBytes > counters.limit-counters.bytes {
		return errEncodedOutputCap
	}
	var length [4]byte
	binary.BigEndian.PutUint32(length[:], uint32(frameBytes))
	if err := writeAll(w, length[:]); err != nil {
		return err
	}
	if err := writeAll(w, []byte{frameType}); err != nil {
		return err
	}
	if err := writeAll(w, encoded); err != nil {
		return err
	}
	counters.bytes += int64(4 + frameBytes)
	counters.frames++
	if int64(frameBytes) > counters.maxFrame {
		counters.maxFrame = int64(frameBytes)
	}
	return nil
}

func writeFrame(w io.Writer, payload []byte) error {
	if len(payload) > maxProjectionFrameBytes || uint64(len(payload)) > uint64(^uint32(0)) {
		return diagnosticf("frame cap exceeded: %d > %d bytes", len(payload), maxProjectionFrameBytes)
	}
	var length [4]byte
	binary.BigEndian.PutUint32(length[:], uint32(len(payload)))
	if err := writeAll(w, length[:]); err != nil {
		return err
	}
	return writeAll(w, payload)
}

func marshalTerminal(terminal terminalDTO, prior wireCounters) ([]byte, error) {
	terminal.EmittedFrameCount = prior.frames + 1
	for i := 0; i < 12; i++ {
		encoded, err := json.Marshal(terminal)
		if err != nil {
			return nil, err
		}
		payloadBytes := int64(1 + len(encoded))
		emittedBytes := prior.bytes + 4 + payloadBytes
		maxFrame := prior.maxFrame
		if payloadBytes > maxFrame {
			maxFrame = payloadBytes
		}
		if terminal.EmittedBytes == emittedBytes && terminal.MaxFrameBytes == maxFrame {
			return encoded, nil
		}
		terminal.EmittedBytes = emittedBytes
		terminal.MaxFrameBytes = maxFrame
	}
	return nil, newDiagnostic("terminal size did not converge")
}

func writeAll(w io.Writer, p []byte) error {
	for len(p) > 0 {
		n, err := w.Write(p)
		if n > 0 {
			p = p[n:]
		}
		if err != nil {
			return err
		}
		if n == 0 {
			return io.ErrShortWrite
		}
	}
	return nil
}

// auditFrameWriter consumes the exact packet4 stream produced by streamPrepared,
// discarding record payloads while retaining and independently checking the
// terminal control frame. It intentionally never buffers a projected record.
type auditFrameWriter struct {
	header       [4]byte
	headerBytes  int
	remaining    int64
	frameBytes   int64
	frameType    byte
	typeSeen     bool
	control      []byte
	terminal     terminalDTO
	sawTerminal  bool
	recordFrames int64
	wire         wireCounters
}

func (w *auditFrameWriter) Write(p []byte) (int, error) {
	written := 0
	for len(p) > 0 {
		if w.remaining == 0 && !w.typeSeen {
			need := len(w.header) - w.headerBytes
			if need > len(p) {
				need = len(p)
			}
			copy(w.header[w.headerBytes:], p[:need])
			w.headerBytes += need
			written += need
			p = p[need:]
			if w.headerBytes < len(w.header) {
				continue
			}
			if w.sawTerminal {
				return written, newDiagnostic("frame follows terminal control frame")
			}
			w.frameBytes = int64(binary.BigEndian.Uint32(w.header[:]))
			w.headerBytes = 0
			if w.frameBytes < 1 || w.frameBytes > maxProjectionFrameBytes {
				return written, newDiagnostic("invalid audit frame length")
			}
			w.remaining = w.frameBytes
		}
		if len(p) == 0 {
			continue
		}

		take := int64(len(p))
		if take > w.remaining {
			take = w.remaining
		}
		chunk := p[:int(take)]
		if !w.typeSeen {
			w.frameType = chunk[0]
			w.typeSeen = true
			chunk = chunk[1:]
			switch w.frameType {
			case recordFrame, unchangedFrame:
				w.recordFrames++
			case controlFrame:
				w.control = w.control[:0]
			default:
				return written, newDiagnostic("invalid audit frame type")
			}
		}
		if w.frameType == controlFrame && len(chunk) > 0 {
			if len(w.control) > maxAuditControlBytes-len(chunk) {
				return written, newDiagnostic("audit control frame cap exceeded")
			}
			w.control = append(w.control, chunk...)
		}
		w.remaining -= take
		written += int(take)
		p = p[int(take):]
		if w.remaining == 0 {
			w.wire.frames++
			w.wire.bytes += 4 + w.frameBytes
			if w.frameBytes > w.wire.maxFrame {
				w.wire.maxFrame = w.frameBytes
			}
			if w.frameType == controlFrame {
				if w.sawTerminal || json.Unmarshal(w.control, &w.terminal) != nil {
					return written, newDiagnostic("invalid audit terminal control frame")
				}
				w.sawTerminal = true
			}
			w.typeSeen = false
			w.frameType = 0
			w.frameBytes = 0
		}
	}
	return written, nil
}

func (w *auditFrameWriter) finish() (terminalDTO, error) {
	if w.headerBytes != 0 || w.remaining != 0 || w.typeSeen || !w.sawTerminal {
		return terminalDTO{}, newDiagnostic("incomplete audit stream")
	}
	if w.terminal.RecordCount != w.recordFrames ||
		w.terminal.CVECount != w.recordFrames ||
		w.terminal.EmittedFrameCount != w.wire.frames ||
		w.terminal.EmittedBytes != w.wire.bytes ||
		w.terminal.MaxFrameBytes != w.wire.maxFrame {
		return terminalDTO{}, newDiagnostic("audit terminal counters do not match stream")
	}
	return w.terminal, nil
}

func auditPrepared(dir string, out io.Writer, lim limits) error {
	sink := &auditFrameWriter{}
	if err := projectPrepared(dir, sink, lim); err != nil {
		return err
	}
	terminal, err := sink.finish()
	if err != nil {
		return err
	}
	encoded, err := json.Marshal(terminal)
	if err != nil {
		return err
	}
	return writeAll(out, append(encoded, '\n'))
}

func merge(osv, vex string, out io.Writer, lim limits) error {
	dir, err := os.MkdirTemp("", "ubuntu-feed-merge-")
	if err != nil {
		return err
	}
	defer func() { _ = os.RemoveAll(dir) }()
	prepared := filepath.Join(dir, "prepared")
	if err := prepare(osv, vex, prepared, lim); err != nil {
		return err
	}
	return streamPrepared(prepared, out, lim)
}

func runWithInput(args []string, stdin io.Reader, stdout, stderr io.Writer) int {
	if len(args) == 0 {
		return 2
	}
	fs := flag.NewFlagSet(args[0], flag.ContinueOnError)
	fs.SetOutput(stderr)
	var osv, vex, dir, knownDocumentsPath string
	var creditFrames int
	switch args[0] {
	case "prepare":
		fs.StringVar(&osv, "osv", "", "OSV tar.xz")
		fs.StringVar(&vex, "vex", "", "VEX tar.xz")
		fs.StringVar(&dir, "output-dir", "", "prepared output directory")
		if fs.Parse(args[1:]) != nil || osv == "" || vex == "" || dir == "" {
			return 2
		}
		if err := prepare(osv, vex, dir, defaultLimits()); err != nil {
			_, _ = fmt.Fprintln(stderr, err)
			return 1
		}
	case "stream":
		fs.StringVar(&dir, "prepared-dir", "", "prepared input directory")
		fs.StringVar(&knownDocumentsPath, "known-documents", "", "optional list of stored source documents to report as unchanged")
		fs.IntVar(&creditFrames, "credit-frames", 0, "optional frame credit window read from stdin")
		if fs.Parse(args[1:]) != nil || dir == "" || creditFrames < 0 {
			return 2
		}
		if err := streamPreparedWithCredits(dir, knownDocumentsPath, stdout, stdin, creditFrames, defaultLimits()); err != nil {
			_, _ = fmt.Fprintln(stderr, err)
			return 1
		}
	case "audit":
		fs.StringVar(&dir, "prepared-dir", "", "prepared input directory")
		if fs.Parse(args[1:]) != nil || dir == "" {
			return 2
		}
		if err := auditPrepared(dir, stdout, defaultLimits()); err != nil {
			_, _ = fmt.Fprintln(stderr, err)
			return 1
		}
	default:
		return 2
	}
	return 0
}

func main() { os.Exit(runWithInput(os.Args[1:], os.Stdin, os.Stdout, os.Stderr)) }
