package e2e_test

import (
	"archive/tar"
	"bufio"
	"compress/gzip"
	"errors"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/bazelbuild/rules_go/go/runfiles"
	"github.com/stretchr/testify/require"
)

func runfile(t *testing.T, name string) string {
	t.Helper()
	path, err := runfiles.Rlocation(os.Getenv(name))
	require.NoError(t, err)
	return path
}

// unpack extracts a tar, gzipped or not, into dir.
func unpack(t *testing.T, archive, dir string) {
	t.Helper()
	file, err := os.Open(archive)
	require.NoError(t, err)
	defer func() { _ = file.Close() }()
	var content io.Reader = file
	if strings.HasSuffix(archive, ".gz") {
		unzipped, err := gzip.NewReader(file)
		require.NoError(t, err)
		content = unzipped
	}
	reader := tar.NewReader(content)
	for {
		header, err := reader.Next()
		if errors.Is(err, io.EOF) {
			return
		}
		require.NoError(t, err)
		target := filepath.Join(dir, filepath.Clean("/"+header.Name))
		require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o755))
		switch header.Typeflag {
		case tar.TypeDir:
			require.NoError(t, os.MkdirAll(target, 0o755))
		case tar.TypeSymlink:
			require.NoError(t, os.Symlink(header.Linkname, target))
		case tar.TypeReg:
			writeFile(t, target, reader, os.FileMode(header.Mode)|0o600)
		}
	}
}

func writeFile(t *testing.T, target string, content io.Reader, mode os.FileMode) {
	t.Helper()
	file, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, mode)
	require.NoError(t, err)
	_, err = io.Copy(file, content)
	require.NoError(t, errors.Join(err, file.Close()))
}

// freePort reserves a port and returns its number.
func freePort(t *testing.T) string {
	t.Helper()
	listener, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	require.NoError(t, err)
	defer func() { _ = listener.Close() }()
	return strconv.Itoa(listener.Addr().(*net.TCPAddr).Port)
}

// process is one started component. Its output goes to the test log.
type process struct {
	ready chan struct{}
	ended chan struct{}
}

// startProcess starts a component and kills it when the test ends.
func startProcess(t *testing.T, name string, env []string, path string, args ...string) *process {
	t.Helper()
	command := exec.CommandContext(t.Context(), path, args...)
	command.Env = env
	output, err := command.StdoutPipe()
	require.NoError(t, err)
	command.Stderr = command.Stdout
	require.NoError(t, command.Start())

	p := &process{ready: make(chan struct{}), ended: make(chan struct{})}
	go func() {
		defer close(p.ended)
		var once sync.Once
		lines := bufio.NewScanner(output)
		for lines.Scan() {
			t.Logf("%s: %s", name, lines.Text())
			if strings.HasPrefix(lines.Text(), "uplink-bench ") && strings.HasSuffix(lines.Text(), " ready") {
				once.Do(func() { close(p.ready) })
			}
		}
	}()
	t.Cleanup(func() {
		_ = command.Process.Kill()
		<-p.ended
		_ = command.Wait()
	})
	return p
}

// waitReady waits until the component says that it is ready. A component that ends
// first fails the test; one that hangs is ended by the test's own timeout.
func (p *process) waitReady(t *testing.T) {
	t.Helper()
	select {
	case <-p.ready:
	case <-p.ended:
		require.Fail(t, "component ended before it was ready")
	}
}
