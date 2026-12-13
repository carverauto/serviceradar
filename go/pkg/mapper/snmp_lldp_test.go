package mapper

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"google.golang.org/protobuf/proto"

	discoverypb "github.com/carverauto/serviceradar/proto/discovery"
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
	client := connectLLDPTestClient(t, agent)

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

func connectLLDPTestClient(t *testing.T, agent *fakeSNMPAgent) *gosnmp.GoSNMP {
	t.Helper()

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

	return client
}

func TestLLDPIdentifiersSurvivePublicationAndSerialization(t *testing.T) {
	t.Parallel()

	const (
		chassisLocal = 7
		portLocal    = 7
		portIfName   = 5
	)

	tests := []struct {
		name           string
		chassisSubtype int
		chassis        []byte
		portSubtype    int
		port           []byte
		wantChassis    string
		wantMAC        string
		wantPort       string
	}{
		{
			name:           "MAC-shaped text and trailing whitespace",
			chassisSubtype: chassisLocal, chassis: []byte("ABCDEF123456"),
			portSubtype: portIfName, port: []byte("port1 "),
			wantChassis: "ABCDEF123456", wantPort: "port1 ",
		},
		{
			name:           "surrounding whitespace and MAC-shaped port",
			chassisSubtype: chassisLocal, chassis: []byte(" rack Q "),
			portSubtype: portLocal, port: []byte("ABCDEF123456"),
			wantChassis: " rack Q ", wantPort: "ABCDEF123456",
		},
		{
			name:           "binary chassis beside MAC port",
			chassisSubtype: chassisLocal, chassis: []byte{2, 0xff, 0, 0, 0x50, 0x6a},
			portSubtype: lldpPortMAC, port: []byte{2, 0, 0, 0, 0x50, 0x6b},
			wantChassis: "base64:Av8AAFBq", wantPort: "02:00:00:00:50:6b",
		},
		{
			name:           "MAC chassis beside binary port",
			chassisSubtype: lldpChassisMAC, chassis: []byte{2, 0, 0, 0, 0x50, 0x6c},
			portSubtype: portLocal, port: []byte{0xff, 'p', 'o', 'r', 't', '1'},
			wantChassis: "02:00:00:00:50:6c", wantMAC: "02:00:00:00:50:6c", wantPort: "base64:/3BvcnQx",
		},
		{
			name:           "literal text using the binary tag and embedded NUL",
			chassisSubtype: chassisLocal, chassis: []byte("base64:Av8AAFBq"),
			portSubtype: portLocal, port: []byte{2, 0, 0, 0, 0x50, 0x6a},
			wantChassis: "base64:YmFzZTY0OkF2OEFBRkJx", wantPort: "base64:AgAAAFBq",
		},
		{
			name:           "binary identifier without subtype evidence",
			chassisSubtype: 0, chassis: []byte{0xff, 1, 2},
			portSubtype: 0, port: []byte{2, 0, 0, 0, 0x50, 0x6d},
			wantChassis: "base64:/wEC", wantPort: "02:00:00:00:50:6d",
		},
		{
			name:    "padded tag text chassis beside binary port without subtypes",
			chassis: []byte(" base64:/wEC"), port: []byte{0xff, 1, 2},
			wantChassis: "base64:IGJhc2U2NDovd0VD", wantPort: "base64:/wEC",
		},
		{
			name:    "binary chassis beside padded tag text port without subtypes",
			chassis: []byte{0xff, 1, 2}, port: []byte(" base64:/wEC"),
			wantChassis: "base64:/wEC", wantPort: "base64:IGJhc2U2NDovd0VD",
		},
		{
			name:           "padded tag text with MAC subtypes",
			chassisSubtype: lldpChassisMAC, chassis: []byte(" base64:/wEC"),
			portSubtype: lldpPortMAC, port: []byte(" base64:/wEC"),
			wantChassis: "base64:IGJhc2U2NDovd0VD", wantPort: "base64:IGJhc2U2NDovd0VD",
		},
		{
			name:           "padded tag text with explicit non-MAC subtypes",
			chassisSubtype: chassisLocal, chassis: []byte(" base64:/wEC"),
			portSubtype: portLocal, port: []byte(" base64:/wEC"),
			wantChassis: " base64:/wEC", wantPort: " base64:/wEC",
		},
		{
			name:    "ordinary padded text without subtypes",
			chassis: []byte(" switch01 "), port: []byte(" Gi1/0/24 "),
			wantChassis: "switch01", wantMAC: "switch01", wantPort: "Gi1/0/24",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			t.Parallel()

			pdus := []gosnmp.SnmpPDU{
				{Name: oidLLDPRemTable + ".5.73.41.1", Type: gosnmp.OctetString, Value: tt.chassis},
				{Name: oidLLDPRemTable + ".7.73.41.1", Type: gosnmp.OctetString, Value: tt.port},
			}
			if tt.chassisSubtype != 0 {
				pdus = append(pdus, gosnmp.SnmpPDU{
					Name: oidLLDPRemTable + ".4.73.41.1", Type: gosnmp.Integer, Value: tt.chassisSubtype})
			}
			if tt.portSubtype != 0 {
				pdus = append(pdus, gosnmp.SnmpPDU{
					Name: oidLLDPRemTable + ".6.73.41.1", Type: gosnmp.Integer, Value: tt.portSubtype})
			}
			client := connectLLDPTestClient(t, startFakeSNMPAgent(t, pdus))

			publisher := &recordingPublisher{}
			engine := &DiscoveryEngine{publisher: publisher}
			job := &DiscoveryJob{ID: "synthetic-lldp", Results: &DiscoveryResults{Status: &DiscoveryStatus{}}}
			links, err := engine.queryLLDP(client, client.Target, job)
			require.NoError(t, err)
			engine.publishTopologyLinks(job, links, client.Target, "LLDP")

			// Publishers normalize the link they receive a second time.
			require.Len(t, publisher.topologyLinks, 1)
			published := publisher.topologyLinks[0]
			identity := NormalizeTopologyLinkNeighborIdentity(published)
			require.NotNil(t, identity)
			assert.Equal(t, tt.wantChassis, published.NeighborChassisID)
			assert.Equal(t, tt.wantPort, published.NeighborPortID)
			assert.Equal(t, tt.wantChassis, identity.ChassisID)
			assert.Equal(t, tt.wantPort, identity.PortID)

			results, err := convertResultsToProto(job.Results, job.ID, false)
			require.NoError(t, err)
			wire, err := proto.Marshal(results)
			require.NoError(t, err)
			var decoded discoverypb.ResultsResponse
			require.NoError(t, proto.Unmarshal(wire, &decoded))
			require.Len(t, decoded.Topology, 1)
			assert.Equal(t, tt.wantChassis, decoded.Topology[0].NeighborChassisId)
			assert.Equal(t, tt.wantPort, decoded.Topology[0].NeighborPortId)

			var observation TopologyObservationV2
			require.NoError(t, json.Unmarshal(
				[]byte(decoded.Topology[0].Metadata["observation_v2_json"]), &observation))
			assert.Equal(t, tt.wantChassis, observation.TargetEndpoint.UID)
			assert.Equal(t, tt.wantMAC, observation.TargetEndpoint.MAC)
			assert.Equal(t, tt.wantPort, observation.TargetEndpoint.PortID)
		})
	}
}

func TestLLDPRemoteTableIgnoresUnexpectedWireTypes(t *testing.T) {
	t.Parallel()

	engine := &DiscoveryEngine{}
	job := &DiscoveryJob{ID: "synthetic-lldp", Results: &DiscoveryResults{}}
	table := make(lldpRemoteTable)
	for _, pdu := range []gosnmp.SnmpPDU{
		{Name: oidLLDPRemTable + ".4.73.41.1", Type: gosnmp.Gauge32, Value: uint(7)},
		{Name: oidLLDPRemTable + ".5.73.41.1", Type: gosnmp.OctetString, Value: []byte{2, 0, 0, 0, 0x50, 0x6a}},
		{Name: oidLLDPRemTable + ".6.73.41.1", Type: gosnmp.Counter32, Value: uint(5)},
		{Name: oidLLDPRemTable + ".7.73.41.1", Type: gosnmp.OctetString, Value: []byte{2, 0, 0, 0, 0x50, 0x6b}},
		{Name: oidLLDPRemTable + ".8.73.41.1", Type: gosnmp.ObjectDescription, Value: []byte("uplink")},
		{Name: oidLLDPRemTable + ".9.73.41.1", Type: gosnmp.ObjectDescription, Value: []byte("host01")},
		{Name: oidLLDPRemTable + ".5.73.42.1", Type: gosnmp.ObjectDescription, Value: []byte("rack-Q")},
		{Name: oidLLDPRemTable + ".7.73.42.1", Type: gosnmp.ObjectDescription, Value: []byte("lan-X7")},
	} {
		require.NoError(t, engine.processLLDPRemoteTableEntry(pdu, table, "192.0.2.10", job))
	}

	links, err := engine.finalizeLLDPLinks(table, job)
	require.NoError(t, err)
	require.Len(t, links, 1)
	assert.Equal(t, "02:00:00:00:50:6a", links[0].NeighborChassisID)
	assert.Equal(t, "02:00:00:00:50:6b", links[0].NeighborPortID)
	assert.Empty(t, links[0].NeighborPortDescr)
	assert.Empty(t, links[0].NeighborSystemName)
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
