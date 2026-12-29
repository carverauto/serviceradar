//go:build unix

package edgeonboarding

import (
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"testing"

	"github.com/stretchr/testify/require"
)

func TestCollectorServiceCanReadPrivateAssetsAfterEnrollment(t *testing.T) {
	uid, gid := os.Geteuid(), os.Getegid()
	if uid == 0 {
		uid, gid = 65534, 65534
	}
	owner := fileOwner{assign: true, uid: uid, gid: gid}
	dir := t.TempDir()
	material := []byte("synthetic-material")

	for _, tc := range []struct {
		name string
		mode os.FileMode
	}{
		{"collector-key.pem", 0o600},
		{defaultCollectorNATSCredsName, 0o600},
		{"collector.pem", 0o644},
		{"ca-chain.pem", 0o644},
	} {
		dest := filepath.Join(dir, tc.name)
		require.NoError(t, owner.writeFile(dest, material, tc.mode))
		assertOwnerAndMode(t, dest, uid, gid, tc.mode)
	}

	for _, name := range []string{"log-collector.toml", "flowgger.toml", "otel.toml"} {
		dest := filepath.Join(dir, name)
		require.NoError(t, os.WriteFile(dest, []byte("packaged-default"), 0o644))
		require.NoError(t, owner.writeFile(dest, []byte("enrolled-config"), 0o644))
		assertOwnerAndMode(t, dest, uid, gid, 0o644)
	}
}

func assertOwnerAndMode(t *testing.T, path string, uid, gid int, mode os.FileMode) {
	t.Helper()
	info, err := os.Stat(path)
	require.NoError(t, err)
	stat, ok := info.Sys().(*syscall.Stat_t)
	require.True(t, ok)
	require.EqualValues(t, uid, stat.Uid)
	require.EqualValues(t, gid, stat.Gid)
	require.Equal(t, mode, info.Mode().Perm())
}

func TestCollectorRefusesReadOnlyDestinationsBeforeSendingToken(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass directory write permissions")
	}
	for _, target := range []string{"config", "creds", "certs"} {
		t.Run(target, func(t *testing.T) {
			root := t.TempDir()
			dir := filepath.Join(root, target)
			require.NoError(t, os.Mkdir(dir, 0o700))
			keep := filepath.Join(dir, "preserve-me")
			require.NoError(t, os.WriteFile(keep, []byte("original"), 0o600))
			require.NoError(t, os.Chmod(dir, 0o555))
			t.Cleanup(func() { require.NoError(t, os.Chmod(dir, 0o700)) })

			var requests atomic.Int32
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
				requests.Add(1)
				w.WriteHeader(http.StatusGone)
			}))
			defer server.Close()
			opts := CollectorEnrollOptions{
				Token: signedInstallToken(t, server.URL, "trapd.json"), HTTPClient: server.Client(),
				ConfigDir: filepath.Join(root, "config"), CertsDir: filepath.Join(root, "certs"),
				CredsDir: filepath.Join(root, "creds"),
			}
			for _, skip := range []bool{false, true} {
				opts.SkipOverwrite = skip
				err := EnrollCollectorFromToken(t.Context(), opts)
				require.Zero(t, requests.Load(), "a read-only destination spent a single-use token")
				require.ErrorIs(t, err, errCollectorDestinationInvalid)
			}
			data, err := os.ReadFile(keep)
			require.NoError(t, err)
			require.Equal(t, "original", string(data))
		})
	}
}

func TestCollectorPreservesReadOnlyHostCertsUnderForceAndRejectsUnreadableKey(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root can bypass file and directory permissions")
	}
	t.Setenv(onboardingTokenPublicKeyEnv, testOnboardingTokenPublicKey)

	certFreeFiles := map[string]string{
		"config/otel.toml":          otelSettings,
		"config/log-collector.toml": otelLauncherSettings,
		"creds/nats.creds":          "synthetic-creds",
	}
	bundledFiles := map[string]string{
		"config/otel.toml":          otelSettings,
		"config/log-collector.toml": otelLauncherSettings,
		"certs/collector.pem":       "bundled-cert\n",
		"certs/collector-key.pem":   "bundled-key\n",
		"certs/ca-chain.pem":        "bundled-ca\n",
		"creds/nats.creds":          "synthetic-creds",
	}
	certFreeBundle := buildCollectorTarball(t, certFreeFiles)
	bundledBundle := buildCollectorTarball(t, bundledFiles)

	writeHostCerts := func(t *testing.T, dir string, keyMode os.FileMode) {
		t.Helper()
		require.NoError(t, os.MkdirAll(dir, 0o700))
		require.NoError(t, os.WriteFile(filepath.Join(dir, "collector.pem"), []byte("host-cert\n"), 0o644))
		require.NoError(t, os.WriteFile(filepath.Join(dir, "collector-key.pem"), []byte("host-key\n"), keyMode))
		require.NoError(t, os.WriteFile(filepath.Join(dir, "ca-chain.pem"), []byte("host-ca\n"), 0o644))
	}

	writeLocalBundle := func(t *testing.T, entries map[string]string) string {
		t.Helper()
		src := t.TempDir()
		for name, body := range entries {
			target := filepath.Join(src, name)
			require.NoError(t, os.MkdirAll(filepath.Dir(target), 0o700))
			require.NoError(t, os.WriteFile(target, []byte(body), 0o600))
		}
		return src
	}

	t.Run("read-only complete certs allow cert-free package with force", func(t *testing.T) {
		root := t.TempDir()
		cfgDir, certsDir, credsDir := filepath.Join(root, "config"), filepath.Join(root, "certs"), filepath.Join(root, "creds")
		require.NoError(t, os.MkdirAll(cfgDir, 0o700))
		require.NoError(t, os.WriteFile(filepath.Join(cfgDir, "otel.toml"), []byte("packaged-default"), 0o644))
		writeHostCerts(t, certsDir, 0o600)
		require.NoError(t, os.Chmod(certsDir, 0o555))
		t.Cleanup(func() { require.NoError(t, os.Chmod(certsDir, 0o700)) })

		server, consumed := newSingleUseCollectorServer(t, certFreeBundle, false)
		opts := CollectorEnrollOptions{
			Token:      signedInstallToken(t, server.URL, "otel.toml"),
			HTTPClient: server.Client(),
			ConfigDir:  cfgDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
		}
		require.NoError(t, EnrollCollectorFromToken(t.Context(), opts))
		require.True(t, consumed.Load())
		assertInstalledCollectorConfig(t, opts, "otel.toml", "otel.toml")
		certData, err := os.ReadFile(filepath.Join(certsDir, "collector.pem"))
		require.NoError(t, err)
		require.Equal(t, "host-cert\n", string(certData))

		offlineOpts := CollectorEnrollOptions{ConfigDir: cfgDir, CertsDir: certsDir, CredsDir: credsDir, ConfigFile: "otel.toml"}
		require.NoError(t, InstallCollectorBundle(writeLocalBundle(t, certFreeFiles), offlineOpts))
	})

	t.Run("read-only complete certs preserve token for bundled-cert package with force", func(t *testing.T) {
		root := t.TempDir()
		cfgDir, certsDir, credsDir := filepath.Join(root, "config"), filepath.Join(root, "certs"), filepath.Join(root, "creds")
		require.NoError(t, os.MkdirAll(cfgDir, 0o700))
		packaged := filepath.Join(cfgDir, "otel.toml")
		require.NoError(t, os.WriteFile(packaged, []byte("packaged-default"), 0o644))
		writeHostCerts(t, certsDir, 0o600)
		require.NoError(t, os.Chmod(certsDir, 0o555))
		t.Cleanup(func() { require.NoError(t, os.Chmod(certsDir, 0o700)) })

		server, consumed := newSingleUseCollectorServer(t, bundledBundle, true)
		err := EnrollCollectorFromToken(t.Context(), CollectorEnrollOptions{
			Token:      signedInstallToken(t, server.URL, "otel.toml"),
			HTTPClient: server.Client(),
			ConfigDir:  cfgDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
		})
		require.ErrorIs(t, err, errCollectorDestinationInvalid)
		require.False(t, consumed.Load(), "unwritable cert replacement spent a single-use token")

		err = InstallCollectorBundle(writeLocalBundle(t, bundledFiles), CollectorEnrollOptions{
			ConfigDir: cfgDir, CertsDir: certsDir, CredsDir: credsDir, ConfigFile: "otel.toml",
		})
		require.ErrorIs(t, err, errCollectorDestinationInvalid)
		got, readErr := os.ReadFile(packaged)
		require.NoError(t, readErr)
		require.Equal(t, "packaged-default", string(got))
	})

	t.Run("unreadable host key is rejected before cert-free redemption", func(t *testing.T) {
		root := t.TempDir()
		cfgDir, certsDir, credsDir := filepath.Join(root, "config"), filepath.Join(root, "certs"), filepath.Join(root, "creds")
		writeHostCerts(t, certsDir, 0o000)
		keyPath := filepath.Join(certsDir, "collector-key.pem")
		t.Cleanup(func() { require.NoError(t, os.Chmod(keyPath, 0o600)) })

		server, consumed := newSingleUseCollectorServer(t, certFreeBundle, false)
		err := EnrollCollectorFromToken(t.Context(), CollectorEnrollOptions{
			Token:      signedInstallToken(t, server.URL, "otel.toml"),
			HTTPClient: server.Client(),
			ConfigDir:  cfgDir,
			CertsDir:   certsDir,
			CredsDir:   credsDir,
		})
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		require.False(t, consumed.Load(), "unreadable host key spent a single-use token")

		err = InstallCollectorBundle(writeLocalBundle(t, certFreeFiles), CollectorEnrollOptions{
			ConfigDir: cfgDir, CertsDir: certsDir, CredsDir: credsDir, ConfigFile: "otel.toml",
		})
		require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
	})
}

func TestCollectorRequiresCertificateAccessForServiceOwner(t *testing.T) {
	// Model the packaged service as another user in the files' group. This
	// also exercises the case where srctl runs as root and can read anything.
	t.Chdir(t.TempDir())
	const dir = "certs"
	require.NoError(t, os.Mkdir(dir, 0o755))
	for _, name := range collectorCertNames() {
		path := filepath.Join(dir, name)
		require.NoError(t, os.WriteFile(path, []byte("synthetic-tls-material"), 0o600))
		require.NoError(t, os.Chmod(path, 0o640))
	}
	key := filepath.Join(dir, "collector-key.pem")
	info, err := os.Stat(key)
	require.NoError(t, err)
	stat, ok := info.Sys().(*syscall.Stat_t)
	require.True(t, ok)
	owner := fileOwner{uid: int(stat.Uid) + 1, gid: int(stat.Gid), assign: true}
	require.NoError(t, os.Chmod(".", 0o755))
	require.NoError(t, os.Chmod(dir, 0o755))
	dest := collectorInstall{certsDir: dir, owner: owner}

	check := func(expected string) {
		t.Helper()
		got, err := dest.hostCertState()
		require.NoError(t, err)
		require.Equal(t, expected, got)
		bundled, err := dest.validateCertificates(nil)
		require.False(t, bundled)
		if expected == hostCertsComplete {
			require.NoError(t, err)
		} else {
			require.ErrorIs(t, err, ErrCollectorBundleIncomplete)
		}
	}

	// The account can read a certificate group without using it as its
	// primary group. The file owner still takes precedence over groups.
	require.NoError(t, os.Chmod(dir, 0o750))
	dest.owner.gid = int(stat.Gid) + 1
	check(hostCertsPartial)
	dest.owner.groups = []int{int(stat.Gid) + 2, int(stat.Gid)}
	check(hostCertsComplete)
	_, err = dest.checkAccessibleDir(dir)
	require.NoError(t, err)
	require.NoError(t, os.Chmod(key, 0o600))
	check(hostCertsPartial)
	require.NoError(t, os.Chmod(key, 0o640))
	dest.owner.uid = int(stat.Uid)
	require.NoError(t, os.Chmod(key, 0o040))
	check(hostCertsPartial)
	require.NoError(t, os.Chmod(key, 0o640))
	dest.owner = owner

	check(hostCertsComplete)
	for _, name := range collectorCertNames() {
		path := filepath.Join(dir, name)
		require.NoError(t, os.Chmod(path, 0o600))
		check(hostCertsPartial)
		require.NoError(t, os.Chmod(path, 0o640))
	}
	require.NoError(t, os.Chmod(dir, 0o700))
	check(hostCertsPartial)
	require.NoError(t, os.Chmod(dir, 0o755))
	check(hostCertsComplete)

	require.NoError(t, os.Mkdir("hop", 0o755))
	require.NoError(t, os.Chmod("hop", 0o755))
	require.NoError(t, os.Mkdir("public", 0o755))
	require.NoError(t, os.Chmod("public", 0o755))
	for _, name := range collectorCertNames() {
		pub := filepath.Join("public", name)
		require.NoError(t, os.WriteFile(pub, []byte("synthetic-tls-material"), 0o600))
		require.NoError(t, os.Chmod(pub, 0o640))
		hopLink := filepath.Join("hop", name)
		require.NoError(t, os.Symlink(filepath.Join("..", pub), hopLink))
		target := filepath.Join(dir, name)
		require.NoError(t, os.Remove(target))
		require.NoError(t, os.Symlink(filepath.Join("..", hopLink), target))
		require.NoError(t, os.Chmod("hop", 0o700))
		check(hostCertsPartial)
		require.NoError(t, os.Chmod("hop", 0o755))
		check(hostCertsComplete)
	}
}

func TestCollectorPreflightRequiresServiceDirectoryTraversal(t *testing.T) {
	t.Chdir(t.TempDir())
	require.NoError(t, os.Chmod(".", 0o755))
	for _, dir := range []string{"config", "creds", "certs"} {
		require.NoError(t, os.Mkdir(dir, 0o755))
		require.NoError(t, os.Chmod(dir, 0o755))
	}
	info, err := os.Stat("certs")
	require.NoError(t, err)
	stat, ok := info.Sys().(*syscall.Stat_t)
	require.True(t, ok)
	owner := fileOwner{uid: int(stat.Uid) + 1, gid: int(stat.Gid), assign: true}

	newDest := func(cfg, creds, certs string) collectorInstall {
		return collectorInstall{
			configDir: cfg,
			certsDir:  certs,
			credsPath: filepath.Join(creds, defaultCollectorNATSCredsName),
			configs:   []string{"trapd.json"},
			hostCerts: hostCertsAbsent,
			owner:     owner,
		}
	}

	dest := newDest("config", "creds", "certs")
	require.NoError(t, dest.checkDestinations(true))
	require.NoError(t, dest.checkDestinations(false))

	for _, dir := range []string{"config", "creds", "certs"} {
		t.Run(dir, func(t *testing.T) {
			require.NoError(t, os.Chmod(dir, 0o700))
			t.Cleanup(func() { require.NoError(t, os.Chmod(dir, 0o755)) })

			for _, probe := range []bool{true, false} {
				err := dest.checkDestinations(probe)
				require.ErrorIs(t, err, errCollectorDestinationInvalid)
			}

			nested := newDest("config", "creds", "certs")
			switch dir {
			case "config":
				nested.configDir = filepath.Join(dir, "nested")
			case "creds":
				nested.credsPath = filepath.Join(dir, "nested", defaultCollectorNATSCredsName)
			case "certs":
				nested.certsDir = filepath.Join(dir, "nested")
			}
			require.ErrorIs(t, nested.checkDestinations(true), errCollectorDestinationInvalid)
		})
	}

	require.NoError(t, os.MkdirAll(filepath.Join("private", "certs"), 0o755))
	require.NoError(t, os.Chmod("private", 0o755))
	require.NoError(t, os.Chmod(filepath.Join("private", "certs"), 0o755))
	require.NoError(t, os.Symlink(filepath.Join("private", "certs"), "certs-link"))
	require.NoError(t, os.Chmod("private", 0o700))
	t.Cleanup(func() { require.NoError(t, os.Chmod("private", 0o755)) })

	linked := newDest("config", "creds", "certs-link")
	require.ErrorIs(t, linked.checkDestinations(true), errCollectorDestinationInvalid)
	require.NoError(t, os.Chmod("private", 0o755))
	require.NoError(t, linked.checkDestinations(true))

	require.NoError(t, os.Mkdir("hop", 0o755))
	require.NoError(t, os.Chmod("hop", 0o755))
	require.NoError(t, os.Mkdir("public", 0o755))
	require.NoError(t, os.Chmod("public", 0o755))
	t.Cleanup(func() { require.NoError(t, os.Chmod("hop", 0o755)) })
	for _, dir := range []string{"config", "creds", "certs"} {
		pubDir := filepath.Join("public", dir)
		require.NoError(t, os.Mkdir(pubDir, 0o755))
		require.NoError(t, os.Chmod(pubDir, 0o755))
		hopLink := filepath.Join("hop", dir)
		require.NoError(t, os.Symlink(filepath.Join("..", pubDir), hopLink))
		topLink := dir + "-chain"
		require.NoError(t, os.Symlink(hopLink, topLink))

		chained := newDest("config", "creds", "certs")
		switch dir {
		case "config":
			chained.configDir = topLink
		case "creds":
			chained.credsPath = filepath.Join(topLink, defaultCollectorNATSCredsName)
		case "certs":
			chained.certsDir = topLink
		}
		require.NoError(t, os.Chmod("hop", 0o700))
		for _, probe := range []bool{true, false} {
			require.ErrorIs(t, chained.checkDestinations(probe), errCollectorDestinationInvalid)
		}
		require.NoError(t, os.Chmod("hop", 0o755))
		for _, probe := range []bool{true, false} {
			require.NoError(t, chained.checkDestinations(probe))
		}
	}
}

func TestCollectorCreatesTraversablePrivateDirectories(t *testing.T) {
	// Run the restrictive sudo umask in a child. Umask is process-wide.
	const marker = "SRCTL_TEST_PRIVATE_UMASK"
	if os.Getenv(marker) != "1" {
		self, err := os.Executable()
		require.NoError(t, err)
		cmd := exec.CommandContext(t.Context(), self, "-test.run=^TestCollectorCreatesTraversablePrivateDirectories$")
		cmd.Env = append(os.Environ(), marker+"=1")
		output, err := cmd.CombinedOutput()
		require.NoError(t, err, "%s", output)
		return
	}

	t.Chdir(t.TempDir())
	require.NoError(t, os.Chmod(".", 0o755))
	previous := syscall.Umask(0o077)
	defer syscall.Umask(previous)
	require.NoError(t, os.Mkdir("installed", 0o700))
	require.NoError(t, os.Chmod("installed", 0o751))

	writer := fileOwner{assign: true, uid: os.Geteuid(), gid: os.Getegid()}
	service := writer
	service.uid++ // Model the daemon as a different user with the installation group.
	dest := collectorInstall{
		configDir: "installed/new/config", certsDir: "installed/new/certs",
		credsPath: filepath.Join("installed/new/creds", defaultCollectorNATSCredsName),
		configs:   []string{"trapd.json"}, owner: service, hostCerts: hostCertsAbsent,
	}
	require.NoError(t, dest.checkDestinations(true))
	require.NoDirExists(t, "installed/new")
	entries, err := os.ReadDir("installed")
	require.NoError(t, err)
	require.Empty(t, entries, "preflight must remove all probes")
	for _, path := range []string{dest.credsPath, filepath.Join(dest.configDir, "trapd.json"), filepath.Join(dest.certsDir, "collector-key.pem")} {
		require.NoError(t, writer.writeFile(path, []byte("synthetic"), 0o600))
		require.True(t, service.canTraverseDir(filepath.Dir(path)), path)
		assertOwnerAndMode(t, path, writer.uid, writer.gid, 0o600)
	}
	require.NoError(t, dest.checkDestinations(false))
	for _, path := range []string{"installed/new", dest.configDir, dest.certsDir, filepath.Dir(dest.credsPath)} {
		assertOwnerAndMode(t, path, writer.uid, writer.gid, 0o750)
	}
	info, err := os.Stat("installed")
	require.NoError(t, err)
	require.Equal(t, os.FileMode(0o751), info.Mode().Perm(), "existing directory changed")
}
