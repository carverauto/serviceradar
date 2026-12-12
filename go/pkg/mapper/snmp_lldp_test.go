package mapper

import (
	"testing"
	"time"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestQueryLLDPKeepsNeighborIdentityAndAddressInTheirOwnRow(t *testing.T) {
	t.Parallel()

	// A local chassis label and a port name are both six bytes here. A MAC
	// can also be six printable bytes, so neither length nor text is enough.
	agent := startFakeSNMPAgent(t, []gosnmp.SnmpPDU{
		{Name: oidLLDPRemTable + ".4.73.41.1", Type: gosnmp.Integer, Value: 7},
		{Name: oidLLDPRemTable + ".5.73.41.1", Type: gosnmp.OctetString, Value: []byte("rack-Q")},
		{Name: oidLLDPRemTable + ".6.73.41.1", Type: gosnmp.Integer, Value: 5},
		{Name: oidLLDPRemTable + ".7.73.41.1", Type: gosnmp.OctetString, Value: []byte("lan-X7")},
		{Name: oidLLDPRemTable + ".4.73.42.1", Type: gosnmp.Integer, Value: 4},
		{Name: oidLLDPRemTable + ".5.73.42.1", Type: gosnmp.OctetString, Value: []byte{2, 0, 0, 0, 0x50, 0x6a}},
		{Name: oidLLDPRemTable + ".6.73.42.1", Type: gosnmp.Integer, Value: 3},
		{Name: oidLLDPRemTable + ".7.73.42.1", Type: gosnmp.OctetString, Value: []byte("B2cD0e")},
		{Name: oidLLDPRemTable + ".5.73.43.1", Type: gosnmp.OctetString, Value: []byte{2, 0, 0, 0, 0x50, 0x6b}},
		// Two addresses for the first neighbor and one for a row missing from the walk.
		{Name: oidLLDPRemManAddr + ".73.41.1.1.4.192.0.2.84", Type: gosnmp.Integer, Value: 2},
		{Name: oidLLDPRemManAddr + ".73.41.1.1.4.192.0.2.85", Type: gosnmp.Integer, Value: 2},
		{Name: oidLLDPRemManAddr + ".73.88.1.1.4.192.0.2.86", Type: gosnmp.Integer, Value: 2},
	})
	client := &gosnmp.GoSNMP{
		Target:         "127.0.0.1",
		Port:           agent.port(t),
		Community:      "public",
		Version:        gosnmp.Version2c,
		Timeout:        2 * time.Second,
		Retries:        1,
		MaxRepetitions: 3,
	}
	require.NoError(t, client.Connect())
	t.Cleanup(func() { _ = client.Conn.Close() })

	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{ID: "synthetic-lldp", Results: &DiscoveryResults{}}
	links, err := engine.queryLLDP(client, client.Target, job)
	require.NoError(t, err)
	require.Len(t, links, 3)
	byIndex := make(map[int32]*TopologyLink)
	for _, link := range links {
		byIndex[link.LocalIfIndex] = link
	}
	require.NotNil(t, byIndex[41])
	require.NotNil(t, byIndex[42])
	require.NotNil(t, byIndex[43])
	assert.Equal(t, "rack-Q", byIndex[41].NeighborChassisID)
	assert.Equal(t, "lan-X7", byIndex[41].NeighborPortID)
	assert.Equal(t, "192.0.2.84", byIndex[41].NeighborMgmtAddr)
	assert.Equal(t, "02:00:00:00:50:6a", byIndex[42].NeighborChassisID)
	assert.Equal(t, "42:32:63:44:30:65", byIndex[42].NeighborPortID)
	assert.Empty(t, byIndex[42].NeighborMgmtAddr)
	// A device omitting the subtype can still report a binary chassis MAC.
	assert.Equal(t, "02:00:00:00:50:6b", byIndex[43].NeighborChassisID)
	assert.Empty(t, byIndex[43].NeighborMgmtAddr)
}

func TestLLDPManagementIPv4FromOID(t *testing.T) {
	t.Parallel()

	tests := []struct {
		name string
		oid  string
		want string
	}{
		{
			name: "lldpd length-prefixed ipv4",
			oid:  ".1.0.8802.1.1.2.1.4.2.1.3.100.78.2.1.4.10.99.0.12",
			want: "10.99.0.12",
		},
		{
			name: "unprefixed ipv4",
			oid:  ".1.0.8802.1.1.2.1.4.2.1.3.100.25.7.1.192.168.1.87",
			want: "192.168.1.87",
		},
		{
			name: "ipv6 subtype ignored",
			oid:  ".1.0.8802.1.1.2.1.4.2.1.3.100.78.2.2.16.32.1.0.0.0.0.0.0.0.0.0.0.0.0.0.1",
			want: "",
		},
		{
			name: "too short",
			oid:  ".1.0.8802.1.1.2.1.4.2.1.3.100.78.2",
			want: "",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()
			if got := lldpManagementIPv4FromOID(tt.oid); got != tt.want {
				t.Fatalf("lldpManagementIPv4FromOID(%q) = %q, want %q", tt.oid, got, tt.want)
			}
		})
	}
}
