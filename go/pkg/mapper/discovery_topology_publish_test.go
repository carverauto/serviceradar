package mapper

import (
	"context"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"go.uber.org/mock/gomock"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

func TestResolveLocalInterfaceName(t *testing.T) {
	t.Parallel()

	job := &DiscoveryJob{
		Results: &DiscoveryResults{
			Interfaces: []*DiscoveredInterface{
				{DeviceID: "example", IfIndex: 22, IfDescr: "Slot: 0 Port: 22 Gigabit - Level"},
				{DeviceID: "example", IfIndex: 7, IfName: "Gi0/7", IfDescr: "GigabitEthernet0/7"},
				{DeviceID: "example", IfIndex: 5, IfAlias: "uplink-to-core"},
			},
		},
	}

	// An LLDP/CDP link that only carried a local ifindex gets its name resolved
	// from the interface table — so core keys the named vertex, not a phantom.
	link := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 22}
	resolveLocalInterfaceName(job, link)
	assert.Equal(t, "Slot: 0 Port: 22 Gigabit - Level", link.LocalIfName)

	// IfName wins over IfDescr.
	link2 := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 7}
	resolveLocalInterfaceName(job, link2)
	assert.Equal(t, "Gi0/7", link2.LocalIfName)

	// An already-named link is left untouched.
	named := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 22, LocalIfName: "explicit"}
	resolveLocalInterfaceName(job, named)
	assert.Equal(t, "explicit", named.LocalIfName)

	// IfAlias-only port: must mirror the scan (IfName->IfDescr->"Interface-N",
	// never IfAlias) so it converges with the vertex the scan keys, not a 3rd label.
	aliasOnly := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 5}
	resolveLocalInterfaceName(job, aliasOnly)
	assert.Equal(t, "Interface-5", aliasOnly.LocalIfName)

	// Unknown ifindex / no match -> stays blank (core keeps the ifindex fallback).
	miss := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 99}
	resolveLocalInterfaceName(job, miss)
	assert.Empty(t, miss.LocalIfName)

	// ifindex <= 0 is not a stable identity -> no-op.
	zero := &TopologyLink{LocalDeviceID: "example", LocalIfIndex: 0}
	resolveLocalInterfaceName(job, zero)
	assert.Empty(t, zero.LocalIfName)
}

func TestResolveLocalInterfaceNameScopesIndexToDevice(t *testing.T) {
	t.Parallel()
	job := &DiscoveryJob{Results: &DiscoveryResults{Interfaces: []*DiscoveredInterface{
		{DeviceID: "other", DeviceIP: "192.0.2.70", IfIndex: 9, IfName: "wrong"},
		{DeviceID: "local", DeviceIP: "192.0.2.71", IfIndex: 9, IfName: "local-port"},
	}}}
	for _, tt := range []struct{ id, ip, want string }{
		{"local", "", "local-port"},
		{"", "192.0.2.71", "local-port"},
		{"absent", "192.0.2.70", ""},
		{"", "192.0.2.72", ""},
		{"", "", ""},
	} {
		link := &TopologyLink{LocalDeviceID: tt.id, LocalDeviceIP: tt.ip, LocalIfIndex: 9}
		resolveLocalInterfaceName(job, link)
		assert.Equal(t, tt.want, link.LocalIfName, "device %q at %q", tt.id, tt.ip)
	}
}

// The job is named by the engine, so a source that reports nothing about it is attributed
// all the same, and two jobs on one agent stay apart.
func TestFindingsNameTheirJobWhateverTheSource(t *testing.T) {
	for _, jobID := range []string{"mapper-job-a", "mapper-job-b"} {
		publisher := NewMockPublisher(gomock.NewController(t))
		engine := &DiscoveryEngine{logger: logger.NewTestLogger(), publisher: publisher}
		job := &DiscoveryJob{
			ID:        "run-of-" + jobID,
			ctx:       t.Context(),
			Params:    &DiscoveryParams{Options: map[string]string{"mapper_job_id": jobID}},
			Results:   &DiscoveryResults{},
			deviceMap: map[string]*DeviceInterfaceMap{},
		}

		var published []map[string]string
		publisher.EXPECT().PublishDevice(gomock.Any(), gomock.Any()).
			DoAndReturn(func(_ context.Context, device *DiscoveredDevice) error {
				published = append(published, device.Metadata)
				return nil
			})

		engine.addOrUpdateDeviceToResults(job, &DiscoveredDevice{IP: "192.0.2.10"})
		engine.upsertInterface(job, &DiscoveredInterface{DeviceIP: "192.0.2.10", IfIndex: 1})
		published = append(published, job.Results.Interfaces[0].Metadata)

		require.Len(t, published, 2)
		for _, metadata := range published {
			assert.Equal(t, jobID, metadata["mapper_job_id"])
			assert.Equal(t, job.ID, metadata["discovery_id"])
		}
	}
}
