// Copyright 2026 Carver Automation Corporation.
// SPDX-License-Identifier: Apache-2.0

package agent

import (
	"context"
	"os"
	"path/filepath"
	"testing"
	"testing/synctest"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/sysmon"
	"github.com/stretchr/testify/require"
)

const localRefreshSource = "local"

// Keep platform lookups, the profile cache, and optional Docker snapshots
// under the fixture directory even when an agent is installed on this host.
func isolatedSysmonService(t *testing.T, dir string) *SysmonService {
	t.Helper()
	require.NoError(t, os.WriteFile(filepath.Join(dir, "workload-identity-snapshot.path"), []byte(filepath.Join(dir, "latest.json")), 0600))
	svc, err := NewSysmonService(SysmonServiceConfig{ConfigDir: dir, CachePath: filepath.Join(dir, "cache.json")})
	require.NoError(t, err)
	svc.platformConfigPath = func() string { return filepath.Join(dir, "platform.json") }
	t.Cleanup(func() { require.NoError(t, svc.Stop(context.Background())) })
	return svc
}

func TestSysmonRefreshAfterDisabledBoot(t *testing.T) {
	for _, source := range []string{localRefreshSource, "gateway"} {
		t.Run(source, func(t *testing.T) {
			dir := t.TempDir()
			local := filepath.Join(dir, "sysmon.json")
			platform := filepath.Join(dir, "platform.json")
			synctest.Test(t, func(t *testing.T) {
				ctx, cancel := context.WithCancel(t.Context())
				defer cancel()
				svc := isolatedSysmonService(t, dir)

				// A disabled platform profile wins even with an unused interval.
				require.NoError(t, os.WriteFile(local, []byte(`{"enabled":true,"sample_interval":"1m"}`), 0600))
				require.NoError(t, os.WriteFile(platform, []byte(`{"enabled":false,"sample_interval":"unused"}`), 0600))
				require.NoError(t, svc.Start(ctx))
				require.Equal(t, "local:"+platform, svc.GetConfigSource())
				require.False(t, svc.IsEnabled())
				synctest.Wait()

				if source == localRefreshSource {
					require.NoError(t, os.Remove(platform))
					time.Sleep(defaultRefreshInterval + refreshJitterMax)
					require.Equal(t, "local:"+local, svc.GetConfigSource())
				} else {
					require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: true, SampleInterval: "1m"}))
				}
				synctest.Wait()
				require.True(t, svc.IsEnabled())
				require.NotEmpty(t, svc.DrainMetrics())

				// A lazily started collector belongs to the original service context.
				cancel()
				synctest.Wait()
				time.Sleep(2 * time.Minute)
				synctest.Wait()
				require.Empty(t, svc.DrainMetrics())
				require.False(t, svc.IsEnabled())
				status, err := svc.GetStatus(t.Context())
				require.NoError(t, err)
				require.False(t, status.Available)
			})
		})
	}
}

func TestSysmonRefreshAfterRestartIntoDisabledConfig(t *testing.T) {
	dir := t.TempDir()
	local := filepath.Join(dir, "sysmon.json")
	synctest.Test(t, func(t *testing.T) {
		svc := isolatedSysmonService(t, dir)

		writeConfig := func(enabled bool) {
			t.Helper()
			body := `{"enabled":false}`
			if enabled {
				body = `{"enabled":true,"sample_interval":"1m"}`
			}
			require.NoError(t, os.WriteFile(local, []byte(body), 0600))
		}
		writeConfig(true)
		require.NoError(t, svc.Start(t.Context()))
		synctest.Wait()
		require.NotEmpty(t, svc.DrainMetrics())
		require.NoError(t, svc.Stop(t.Context()))

		writeConfig(false)
		require.NoError(t, svc.Start(t.Context()))
		synctest.Wait()
		if svc.GetLatestSample() != nil {
			t.Fatal("a disabled restart returned a sample from the previous run")
		}
		writeConfig(true)
		time.Sleep(defaultRefreshInterval + refreshJitterMax)
		synctest.Wait()
		require.NotEmpty(t, svc.DrainMetrics())
	})
}

func TestSysmonDisableRefreshIgnoresUnusedSamplingOptions(t *testing.T) {
	for _, source := range []string{localRefreshSource, "gateway"} {
		t.Run(source, func(t *testing.T) {
			dir := t.TempDir()
			local := filepath.Join(dir, "sysmon.json")
			synctest.Test(t, func(t *testing.T) {
				svc := isolatedSysmonService(t, dir)

				require.NoError(t, os.WriteFile(local, []byte(`{"enabled":true,"sample_interval":"1m"}`), 0600))
				require.NoError(t, svc.Start(t.Context()))
				synctest.Wait()
				require.True(t, svc.IsEnabled())
				require.NotEmpty(t, svc.DrainMetrics())

				if source == localRefreshSource {
					require.NoError(t, os.WriteFile(local, []byte(`{"enabled":false,"sample_interval":"unused"}`), 0600))
					time.Sleep(defaultRefreshInterval + refreshJitterMax)
				} else {
					require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: false, SampleInterval: "unused"}))
				}
				synctest.Wait()
				require.False(t, svc.IsEnabled())
				status, err := svc.GetStatus(t.Context())
				require.NoError(t, err)
				require.False(t, status.Available)

				_ = svc.DrainMetrics()
				time.Sleep(2 * time.Minute)
				synctest.Wait()
				require.Empty(t, svc.DrainMetrics())

				if source == localRefreshSource {
					require.NoError(t, os.WriteFile(local, []byte(`{"enabled":true,"sample_interval":"1m"}`), 0600))
					time.Sleep(defaultRefreshInterval + refreshJitterMax + time.Minute)
				} else {
					require.NoError(t, svc.ApplyRemoteConfig(sysmon.Config{Enabled: true, SampleInterval: "1m"}))
					time.Sleep(time.Minute)
				}
				synctest.Wait()
				require.True(t, svc.IsEnabled())
				require.NotEmpty(t, svc.DrainMetrics())
			})
		})
	}
}
