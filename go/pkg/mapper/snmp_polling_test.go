/*
 * Copyright 2025 Carver Automation Corporation.
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package mapper

import (
	"context"
	"errors"
	"math"
	"os"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/carverauto/serviceradar/go/pkg/logger"
)

const (
	wrongTypeError = "wrong type"
	originalValue  = "original"
)

var (
	errTestSNMPTimeout        = errors.New("timeout")
	errTestIfTableWalkTimeout = errors.New("ifTable walk timeout")
	errTestIfXTableTimeout    = errors.New("ifXTable walk timeout")
)

func TestSetupSNMPClientDoesNotConnect(t *testing.T) {
	engine := &DiscoveryEngine{
		config: &Config{Timeout: 100 * time.Millisecond, Retries: 1},
		logger: logger.NewTestLogger(),
	}
	job := testSNMPDiscoveryJob()

	client, err := engine.setupSNMPClient(job, "127.0.0.1")
	require.NoError(t, err)
	require.NotNil(t, client)
	assert.Nil(t, client.Conn)
}

func TestSNMPConnectPathDoesNotLeakFDs(t *testing.T) {
	before, ok := openFDCount()
	if !ok {
		t.Skip("open FD count is not available on this platform")
	}

	engine := &DiscoveryEngine{
		config: &Config{Timeout: 100 * time.Millisecond, Retries: 1},
		logger: logger.NewTestLogger(),
	}

	for i := 0; i < 8; i++ {
		job := testSNMPDiscoveryJob()
		client, err := engine.setupSNMPClient(job, "127.0.0.1")
		require.NoError(t, err)
		require.Nil(t, client.Conn)

		ctx, cancel := context.WithTimeout(context.Background(), time.Second)
		err = engine.connectSNMPClient(ctx, client, job, "127.0.0.1")
		cancel()
		require.NoError(t, err)
		require.NotNil(t, client.Conn)
		require.NoError(t, client.Conn.Close())
	}

	after, ok := openFDCount()
	require.True(t, ok)
	assert.LessOrEqual(t, after, before+1)
}

func testSNMPDiscoveryJob() *DiscoveryJob {
	return &DiscoveryJob{
		ID: "test-snmp-connect",
		Params: &DiscoveryParams{
			Credentials: &SNMPCredentials{
				Version:   SNMPVersion2c,
				Community: "public",
			},
			Timeout: 100 * time.Millisecond,
			Retries: 1,
		},
	}
}

func openFDCount() (int, bool) {
	for _, dir := range []string{"/proc/self/fd", "/dev/fd"} {
		entries, err := os.ReadDir(dir)
		if err == nil {
			return len(entries), true
		}
	}

	return 0, false
}

func TestSafeInt32(t *testing.T) {
	tests := []struct {
		name     string
		input    int
		expected int32
	}{
		{
			name:     "normal value",
			input:    42,
			expected: 42,
		},
		{
			name:     "zero",
			input:    0,
			expected: 0,
		},
		{
			name:     "negative value",
			input:    -42,
			expected: -42,
		},
		{
			name:     "max int32",
			input:    math.MaxInt32,
			expected: math.MaxInt32,
		},
		{
			name:     "min int32",
			input:    math.MinInt32,
			expected: math.MinInt32,
		},
		{
			name:     "exceeds max int32",
			input:    math.MaxInt32 + 1,
			expected: math.MaxInt32,
		},
		{
			name:     "below min int32",
			input:    math.MinInt32 - 1,
			expected: math.MinInt32,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := safeInt32(tt.input)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestGetInt32FromPDU(t *testing.T) {
	tests := []struct {
		name      string
		pdu       gosnmp.SnmpPDU
		fieldName string
		expected  int32
		ok        bool
	}{
		{
			name: "valid integer",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			fieldName: "testField",
			expected:  42,
			ok:        true,
		},
		{
			name: "zero integer",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 0,
			},
			fieldName: "testField",
			expected:  0,
			ok:        true,
		},
		{
			name: "negative integer",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: -42,
			},
			fieldName: "testField",
			expected:  -42,
			ok:        true,
		},
		{
			name: "max int32",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: math.MaxInt32,
			},
			fieldName: "testField",
			expected:  math.MaxInt32,
			ok:        true,
		},
		{
			name: "min int32",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: math.MinInt32,
			},
			fieldName: "testField",
			expected:  math.MinInt32,
			ok:        true,
		},
		{
			name: "gauge32 uint32",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Gauge32,
				Value: uint32(42),
			},
			fieldName: "testField",
			expected:  42,
			ok:        true,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: "not an integer",
			},
			fieldName: "testField",
			expected:  0,
			ok:        false,
		},
		{
			name: "value not int",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: "42", // String instead of int
			},
			fieldName: "testField",
			expected:  0,
			ok:        false,
		},
	}

	engine := &DiscoveryEngine{
		logger: logger.NewTestLogger(),
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result, ok := engine.getInt32FromPDU(tt.pdu, tt.fieldName)
			assert.Equal(t, tt.ok, ok)

			if ok {
				assert.Equal(t, tt.expected, result)
			}
		})
	}
}

func TestConvertToUint64(t *testing.T) {
	tests := []struct {
		name     string
		input    interface{}
		expected uint64
		ok       bool
	}{
		{
			name:     "uint",
			input:    uint(42),
			expected: 42,
			ok:       true,
		},
		{
			name:     "uint32",
			input:    uint32(42),
			expected: 42,
			ok:       true,
		},
		{
			name:     "uint64",
			input:    uint64(42),
			expected: 42,
			ok:       true,
		},
		{
			name:     "int positive",
			input:    42,
			expected: 42,
			ok:       true,
		},
		{
			name:     "int32 positive",
			input:    int32(42),
			expected: 42,
			ok:       true,
		},
		{
			name:     "int64 positive",
			input:    int64(42),
			expected: 42,
			ok:       true,
		},
		{
			name:     "int negative",
			input:    -42,
			expected: 0,
			ok:       false,
		},
		{
			name:     "int32 negative",
			input:    int32(-42),
			expected: 0,
			ok:       false,
		},
		{
			name:     "int64 negative",
			input:    int64(-42),
			expected: 0,
			ok:       false,
		},
		{
			name:     "string",
			input:    "42",
			expected: 0,
			ok:       false,
		},
		{
			name:     "nil",
			input:    nil,
			expected: 0,
			ok:       false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result, ok := convertToUint64(tt.input)
			assert.Equal(t, tt.ok, ok)

			if ok {
				assert.Equal(t, tt.expected, result)
			}
		})
	}
}

func TestFetchSystemVariables_FallsBackToPerOIDFetchOnUnsupportedBatch(t *testing.T) {
	t.Parallel()

	calls := 0
	variables, err := fetchSystemVariables(func(oids []string) (*gosnmp.SnmpPacket, error) {
		calls++

		if len(oids) > 1 {
			return &gosnmp.SnmpPacket{Error: gosnmp.NoSuchName}, nil
		}

		switch oids[0] {
		case oidSysDescr:
			return &gosnmp.SnmpPacket{
				Error: gosnmp.NoError,
				Variables: []gosnmp.SnmpPDU{{
					Name:  oidSysDescr,
					Type:  gosnmp.OctetString,
					Value: []byte("RouterOS RB5009"),
				}},
			}, nil
		case oidSysObjectID:
			return &gosnmp.SnmpPacket{Error: gosnmp.NoSuchName}, nil
		case oidSysName:
			return &gosnmp.SnmpPacket{
				Error: gosnmp.NoError,
				Variables: []gosnmp.SnmpPDU{{
					Name:  oidSysName,
					Type:  gosnmp.OctetString,
					Value: []byte("mikrotik-6-167"),
				}},
			}, nil
		default:
			return &gosnmp.SnmpPacket{Error: gosnmp.NoError}, nil
		}
	}, []string{oidSysDescr, oidSysObjectID, oidSysName})

	require.NoError(t, err)
	require.Len(t, variables, 2)
	assert.Equal(t, oidSysDescr, variables[0].Name)
	assert.Equal(t, oidSysName, variables[1].Name)
	assert.Equal(t, 4, calls)
}

func TestFetchSystemVariables_ReturnsFatalBatchError(t *testing.T) {
	t.Parallel()

	_, err := fetchSystemVariables(func(_ []string) (*gosnmp.SnmpPacket, error) {
		return &gosnmp.SnmpPacket{Error: gosnmp.GenErr}, nil
	}, []string{oidSysDescr})

	require.Error(t, err)
	assert.ErrorIs(t, err, ErrSNMPError)
}

func TestFetchSystemVariables_ReturnsNoDataForAuthorizationError(t *testing.T) {
	t.Parallel()

	_, err := fetchSystemVariables(func(_ []string) (*gosnmp.SnmpPacket, error) {
		return &gosnmp.SnmpPacket{Error: gosnmp.AuthorizationError}, nil
	}, []string{oidSysDescr})

	require.Error(t, err)
	assert.ErrorIs(t, err, ErrNoSNMPDataReturned)
}

func TestLLDPManagementAddressLinkKey(t *testing.T) {
	t.Parallel()

	oid := ".1.0.8802.1.1.2.1.4.2.1.3.100.25.7.1.4.192.168.1.87"
	assert.Equal(t, "100.25.7", lldpManagementAddressLinkKey(oid))
}

func TestBridgeIfIndexByMACFromFDBPDUsRejectsAmbiguousMACPorts(t *testing.T) {
	t.Parallel()

	engine := &DiscoveryEngine{}
	bridgePorts := map[int32]int32{
		1: 7,
		2: 8,
		3: 9,
	}
	fdbPDUs := []gosnmp.SnmpPDU{
		{
			Name:  oidDot1dTpFdbPort + ".170.187.204.221.238.1",
			Type:  gosnmp.Integer,
			Value: 1,
		},
		{
			Name:  oidDot1dTpFdbPort + ".170.187.204.221.238.1",
			Type:  gosnmp.Integer,
			Value: 2,
		},
		{
			Name:  oidDot1dTpFdbPort + ".170.187.204.221.238.2",
			Type:  gosnmp.Integer,
			Value: 3,
		},
	}

	bridgeIfByMAC, fdbMacCountByIf := engine.bridgeIfIndexByMACFromFDBPDUs(bridgePorts, fdbPDUs)

	assert.NotContains(t, bridgeIfByMAC, "aabbccddee01")
	assert.Equal(t, int32(9), bridgeIfByMAC["aabbccddee02"])
	assert.Equal(t, 1, fdbMacCountByIf[7])
	assert.Equal(t, 1, fdbMacCountByIf[8])
	assert.Equal(t, 1, fdbMacCountByIf[9])
}

func TestProcessLLDPManagementAddressAssignsMatchingLink(t *testing.T) {
	t.Parallel()

	engine := &DiscoveryEngine{}
	linkMap := lldpRemoteTable{
		"100.25.7": {},
		"100.25.8": {},
	}

	pdu := gosnmp.SnmpPDU{
		Name:  ".1.0.8802.1.1.2.1.4.2.1.3.100.25.7.1.4.192.168.1.87",
		Type:  gosnmp.OctetString,
		Value: []byte{1, 192, 168, 1, 87},
	}

	require.NoError(t, engine.processLLDPManagementAddress(pdu, linkMap))
	assert.Equal(t, "192.168.1.87", linkMap["100.25.7"].NeighborMgmtAddr)
	assert.Empty(t, linkMap["100.25.8"].NeighborMgmtAddr)
}

func TestProcessLLDPManagementAddressReadsIPv4FromOIDIndex(t *testing.T) {
	t.Parallel()

	engine := &DiscoveryEngine{}
	linkMap := lldpRemoteTable{
		"100.78.2": {},
		"100.79.1": {},
	}

	// lldpd AgentX: INTEGER ifSubtype, IPv4 lives in the INDEX.
	pdu := gosnmp.SnmpPDU{
		Name:  ".1.0.8802.1.1.2.1.4.2.1.3.100.78.2.1.4.10.99.0.12",
		Type:  gosnmp.Integer,
		Value: 2,
	}

	require.NoError(t, engine.processLLDPManagementAddress(pdu, linkMap))
	assert.Equal(t, "10.99.0.12", linkMap["100.78.2"].NeighborMgmtAddr)
	assert.Empty(t, linkMap["100.79.1"].NeighborMgmtAddr)
}

func TestIsMaxUint32(t *testing.T) {
	tests := []struct {
		name     string
		input    uint64
		expected bool
	}{
		{
			name:     "max uint32",
			input:    4294967295, // 2^32 - 1
			expected: true,
		},
		{
			name:     "less than max uint32",
			input:    4294967294,
			expected: false,
		},
		{
			name:     "greater than max uint32",
			input:    4294967296,
			expected: false,
		},
		{
			name:     "zero",
			input:    0,
			expected: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := isMaxUint32(tt.input)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestExtractSpeedFromGauge32(t *testing.T) {
	tests := []struct {
		name     string
		input    interface{}
		expected uint64
	}{
		{
			name:     "normal value",
			input:    uint32(100000000), // 100 Mbps
			expected: 100000000,
		},
		{
			name:     "zero",
			input:    uint32(0),
			expected: 0,
		},
		{
			name:     "max uint32",
			input:    uint32(4294967295), // 2^32 - 1
			expected: 0,                  // Should return 0 for max uint32 as it indicates we need to check ifHighSpeed
		},
		{
			name:     wrongTypeError,
			input:    "not a number",
			expected: 0,
		},
	}

	engine := &DiscoveryEngine{
		logger: logger.NewTestLogger(),
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := engine.extractSpeedFromGauge32(tt.input)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestExtractSpeedFromCounter32(t *testing.T) {
	tests := []struct {
		name     string
		input    interface{}
		expected uint64
	}{
		{
			name:     "normal value",
			input:    uint32(100000000), // 100 Mbps
			expected: 100000000,
		},
		{
			name:     "zero",
			input:    uint32(0),
			expected: 0,
		},
		{
			name:     wrongTypeError,
			input:    "not a number",
			expected: 0,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := extractSpeedFromCounter32(tt.input)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestUpdateIfDescr(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected string
	}{
		{
			name: "valid octet string",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte("GigabitEthernet0/1"),
			},
			expected: "GigabitEthernet0/1",
		},
		{
			name: "empty octet string",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte(""),
			},
			expected: "",
		},
		{
			name: "object description string",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.ObjectDescription,
				Value: []byte("object description"),
			},
			expected: "object description",
		},
		{
			name: "malformed octet string payload",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: 42,
			},
			expected: originalValue,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			expected: "", // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{}
			if tt.name == "malformed octet string payload" {
				iface.IfDescr = originalValue
			}
			updateIfDescr(iface, tt.pdu)
			assert.Equal(t, tt.expected, iface.IfDescr)
		})
	}
}

func TestUpdateIfType(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected int32
	}{
		{
			name: "valid integer",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 6, // ethernetCsmacd
			},
			expected: 6,
		},
		{
			name: "zero",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 0,
			},
			expected: 0,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte("not an integer"),
			},
			expected: 0, // Should not change
		},
	}

	engine := &DiscoveryEngine{
		logger: logger.NewTestLogger(),
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{}
			engine.updateIfType(iface, tt.pdu)
			assert.Equal(t, tt.expected, iface.IfType)
		})
	}
}

func TestMatchesOIDPrefix(t *testing.T) {
	tests := []struct {
		name     string
		fullOID  string
		prefix   string
		expected bool
	}{
		{
			name:     "exact match",
			fullOID:  ".1.3.6.1.2.1.2.2.1.1",
			prefix:   ".1.3.6.1.2.1.2.2.1.1",
			expected: true,
		},
		{
			name:     "prefix match",
			fullOID:  ".1.3.6.1.2.1.2.2.1.1.1",
			prefix:   ".1.3.6.1.2.1.2.2.1.1",
			expected: true,
		},
		{
			name:     "no match",
			fullOID:  ".1.3.6.1.2.1.2.2.1.2.1",
			prefix:   ".1.3.6.1.2.1.2.2.1.1",
			expected: false,
		},
		{
			name:     "empty prefix",
			fullOID:  ".1.3.6.1.2.1.2.2.1.1.1",
			prefix:   "",
			expected: false,
		},
		{
			name:     "empty full OID",
			fullOID:  "",
			prefix:   ".1.3.6.1.2.1.2.2.1.1",
			expected: false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := matchesOIDPrefix(tt.fullOID, tt.prefix)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestFormatMACAddress(t *testing.T) {
	tests := []struct {
		name     string
		input    []byte
		expected string
	}{
		{
			name:     "valid MAC",
			input:    []byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55},
			expected: "00:11:22:33:44:55",
		},
		{
			name:     "empty MAC",
			input:    []byte{},
			expected: "",
		},
		{
			name:     "invalid length",
			input:    []byte{0x00, 0x11, 0x22, 0x33, 0x44}, // Only 5 bytes
			expected: "",
		},
		{
			name:     "all zeros",
			input:    []byte{0x00, 0x00, 0x00, 0x00, 0x00, 0x00},
			expected: "00:00:00:00:00:00",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result := formatMACAddress(tt.input)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestExtractIPFromOID(t *testing.T) {
	tests := []struct {
		name     string
		oid      string
		expected string
		ok       bool
	}{
		{
			name:     "valid IP OID",
			oid:      ".1.3.6.1.2.1.4.20.1.1.192.168.1.1",
			expected: "192.168.1.1",
			ok:       true,
		},
		{
			name:     "invalid IP OID - too short",
			oid:      ".1.3.6.1.2.1.4.20.1.1.192.168.1",
			expected: "",
			ok:       false,
		},
		{
			name:     "invalid IP OID - not an IP",
			oid:      ".1.3.6.1.2.1.4.20.1.1.not.an.ip.address",
			expected: "",
			ok:       false,
		},
		{
			name:     "empty OID",
			oid:      "",
			expected: "",
			ok:       false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			result, ok := extractIPFromOID(tt.oid)
			assert.Equal(t, tt.ok, ok)
			assert.Equal(t, tt.expected, result)
		})
	}
}

func TestProcessSNMPVariables(t *testing.T) {
	tests := []struct {
		name           string
		variables      []gosnmp.SnmpPDU
		expectedResult bool
		expectedDevice *DiscoveredDevice
	}{
		{
			name: "valid variables",
			variables: []gosnmp.SnmpPDU{
				{
					Name:  oidSysDescr,
					Type:  gosnmp.OctetString,
					Value: []byte("Test System Description"),
				},
				{
					Name:  oidSysObjectID,
					Type:  gosnmp.ObjectIdentifier,
					Value: ".1.3.6.1.4.1.9.1.1",
				},
				{
					Name:  oidSysUptime,
					Type:  gosnmp.TimeTicks,
					Value: uint32(12345),
				},
				{
					Name:  oidSysContact,
					Type:  gosnmp.OctetString,
					Value: []byte("admin@example.com"),
				},
				{
					Name:  oidSysName,
					Type:  gosnmp.OctetString,
					Value: []byte("test-device"),
				},
				{
					Name:  oidSysLocation,
					Type:  gosnmp.OctetString,
					Value: []byte("Test Location"),
				},
			},
			expectedResult: true,
			expectedDevice: &DiscoveredDevice{
				SysDescr:    "Test System Description",
				SysObjectID: ".1.3.6.1.4.1.9.1.1",
				Uptime:      12345,
				SysContact:  "admin@example.com",
				Hostname:    "test-device",
				SysLocation: "Test Location",
				Metadata:    map[string]string{},
			},
		},
		{
			name: "no valid variables",
			variables: []gosnmp.SnmpPDU{
				{
					Name: oidSysDescr,
					Type: gosnmp.NoSuchObject,
				},
				{
					Name: oidSysObjectID,
					Type: gosnmp.NoSuchInstance,
				},
			},
			expectedResult: false,
			expectedDevice: &DiscoveredDevice{
				Metadata: map[string]string{},
			},
		},
		{
			name:           "empty variables",
			variables:      []gosnmp.SnmpPDU{},
			expectedResult: false,
			expectedDevice: &DiscoveredDevice{
				Metadata: map[string]string{},
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			engine := &DiscoveryEngine{
				logger: logger.NewTestLogger(),
			}
			device := &DiscoveredDevice{
				Metadata: map[string]string{},
			}

			result := engine.processSNMPVariables(device, tt.variables)

			assert.Equal(t, tt.expectedResult, result)
			assert.Equal(t, tt.expectedDevice.SysDescr, device.SysDescr)
			assert.Equal(t, tt.expectedDevice.SysObjectID, device.SysObjectID)
			assert.Equal(t, tt.expectedDevice.Uptime, device.Uptime)
			assert.Equal(t, tt.expectedDevice.SysContact, device.SysContact)
			assert.Equal(t, tt.expectedDevice.Hostname, device.Hostname)
			assert.Equal(t, tt.expectedDevice.SysLocation, device.SysLocation)
		})
	}
}

func TestSetStringValue(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected string
	}{
		{
			name: "valid octet string",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte("test string"),
			},
			expected: "test string",
		},
		{
			name: "empty octet string",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte(""),
			},
			expected: "",
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			expected: originalValue, // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			engine := &DiscoveryEngine{
				logger: logger.NewTestLogger(),
			}

			var target string

			if tt.name == wrongTypeError {
				target = originalValue
			}

			engine.setStringValue(&target, tt.pdu)
			assert.Equal(t, tt.expected, target)
		})
	}
}

func TestSetObjectIDValue(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected string
	}{
		{
			name: "valid object identifier",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.ObjectIdentifier,
				Value: ".1.3.6.1.4.1.9.1.1",
			},
			expected: ".1.3.6.1.4.1.9.1.1",
		},
		{
			name: "empty object identifier",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.ObjectIdentifier,
				Value: "",
			},
			expected: "",
		},
		{
			name: "object identifier bytes",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.ObjectIdentifier,
				Value: []byte(".1.3.6.1.4.1.41112"),
			},
			expected: ".1.3.6.1.4.1.41112",
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			expected: originalValue, // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			engine := &DiscoveryEngine{
				logger: logger.NewTestLogger(),
			}

			var target string

			if tt.name == wrongTypeError {
				target = originalValue
			}

			engine.setObjectIDValue(&target, tt.pdu)
			assert.Equal(t, tt.expected, target)
		})
	}
}

func TestSetUptimeValue(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected int64
	}{
		{
			name: "valid timeticks",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.TimeTicks,
				Value: uint32(12345),
			},
			expected: 12345,
		},
		{
			name: "zero timeticks",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.TimeTicks,
				Value: uint32(0),
			},
			expected: 0,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			expected: 9999, // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			engine := &DiscoveryEngine{
				logger: logger.NewTestLogger(),
			}

			var target int64

			if tt.name == wrongTypeError {
				target = 9999
			}

			engine.setUptimeValue(&target, tt.pdu)
			assert.Equal(t, tt.expected, target)
		})
	}
}

func TestUpdateIfPhysAddress(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected string
	}{
		{
			name: "valid MAC address",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55},
			},
			expected: "00:11:22:33:44:55",
		},
		{
			name: "empty MAC address",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte{},
			},
			expected: "",
		},
		{
			name: "invalid MAC address length",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte{0x00, 0x11, 0x22, 0x33, 0x44}, // Only 5 bytes
			},
			expected: "",
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 42,
			},
			expected: originalValue, // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{}
			if tt.name == wrongTypeError {
				iface.IfPhysAddress = originalValue
			}

			updateIfPhysAddress(iface, tt.pdu)
			assert.Equal(t, tt.expected, iface.IfPhysAddress)
		})
	}
}

// testStatusHelper is a helper for status update tests
func testStatusHelper(t *testing.T, statusType string, updateFunc func(*DiscoveryEngine, *DiscoveredInterface, gosnmp.SnmpPDU), getStatus func(*DiscoveredInterface) int32) {
	t.Helper()
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected int32
	}{
		{
			name: statusType + " up",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 1, // up
			},
			expected: 1,
		},
		{
			name: statusType + " down",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 2, // down
			},
			expected: 2,
		},
		{
			name: statusType + " testing",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 3, // testing
			},
			expected: 3,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte("not an integer"),
			},
			expected: 0, // Should not change from default
		},
	}

	engine := &DiscoveryEngine{
		logger: logger.NewTestLogger(),
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{}

			updateFunc(engine, iface, tt.pdu)
			assert.Equal(t, tt.expected, getStatus(iface))
		})
	}
}

func TestUpdateIfAdminStatus(t *testing.T) {
	testStatusHelper(t, "admin status",
		(*DiscoveryEngine).updateIfAdminStatus,
		func(iface *DiscoveredInterface) int32 { return iface.IfAdminStatus })
}

func TestUpdateIfOperStatus(t *testing.T) {
	testStatusHelper(t, "oper status",
		(*DiscoveryEngine).updateIfOperStatus,
		func(iface *DiscoveredInterface) int32 { return iface.IfOperStatus })
}

func TestUpdateInterfaceHighSpeed(t *testing.T) {
	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected uint64
	}{
		{
			name: "valid high speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 1000, // 1 Gbps
			},
			expected: 1000000000, // 1 Gbps in bps
		},
		{
			name: "zero high speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 0,
			},
			expected: 0,
		},
		{
			name: wrongTypeError,
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte("not an integer"),
			},
			expected: 100000000, // Should not change from initial value
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{
				IfSpeed: 100000000, // Initial value
			}

			updateInterfaceHighSpeed(iface, tt.pdu)
			assert.Equal(t, tt.expected, iface.IfSpeed)
		})
	}
}

func TestUpdateIfSpeed(t *testing.T) {
	// Define the maxUint32Value constant if it's not accessible from the test
	const maxUint32Value = 4294967295

	tests := []struct {
		name     string
		pdu      gosnmp.SnmpPDU
		expected uint64
	}{
		{
			name: "gauge32 normal speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Gauge32,
				Value: uint32(100000000), // 100 Mbps
			},
			expected: 100000000,
		},
		{
			name: "gauge32 max value",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Gauge32,
				Value: uint32(maxUint32Value),
			},
			expected: 0, // Should be 0 as it indicates we need to check ifHighSpeed
		},
		{
			name: "counter32 speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Counter32,
				Value: uint32(100000000), // 100 Mbps
			},
			expected: 100000000,
		},
		{
			name: "counter64 speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Counter64,
				Value: uint64(10000000000), // 10 Gbps
			},
			expected: 10000000000,
		},
		{
			name: "integer speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Integer,
				Value: 100000000, // 100 Mbps
			},
			expected: 100000000,
		},
		{
			name: "uinteger32 speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.Uinteger32,
				Value: uint32(100000000), // 100 Mbps
			},
			expected: 100000000,
		},
		{
			name: "octet string speed",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.OctetString,
				Value: []byte{0x05, 0xF5, 0xE1, 0x00}, // 100000000 in big-endian
			},
			expected: 100000000,
		},
		{
			name: "unsupported type",
			pdu: gosnmp.SnmpPDU{
				Type:  gosnmp.IPAddress,
				Value: "192.168.1.1",
			},
			expected: 0, // Should not change from default
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			iface := &DiscoveredInterface{}
			engine := &DiscoveryEngine{
				logger: logger.NewTestLogger(),
			}

			engine.updateIfSpeed(iface, tt.pdu)
			assert.Equal(t, tt.expected, iface.IfSpeed)
		})
	}
}

func TestUpdateInterfaceFromOID(t *testing.T) {
	engine := &DiscoveryEngine{
		logger: logger.NewTestLogger(),
	}

	tests := []struct {
		name      string
		iface     *DiscoveredInterface
		oidPrefix string
		pdu       gosnmp.SnmpPDU
		expected  *DiscoveredInterface
	}{
		{
			name:      "ifDescr update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfDescr,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfDescr + ".1",
				Type:  gosnmp.OctetString,
				Value: []byte("GigabitEthernet0/1"),
			},
			expected: &DiscoveredInterface{
				IfDescr: "GigabitEthernet0/1",
			},
		},
		{
			name:      "ifType update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfType,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfType + ".1",
				Type:  gosnmp.Integer,
				Value: 6, // ethernetCsmacd
			},
			expected: &DiscoveredInterface{
				IfType: 6,
			},
		},
		{
			name:      "ifSpeed update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfSpeed,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfSpeed + ".1",
				Type:  gosnmp.Gauge32,
				Value: uint32(100000000), // 100 Mbps
			},
			expected: &DiscoveredInterface{
				IfSpeed: 100000000,
			},
		},
		{
			name:      "ifPhysAddress update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfPhysAddress,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfPhysAddress + ".1",
				Type:  gosnmp.OctetString,
				Value: []byte{0x00, 0x11, 0x22, 0x33, 0x44, 0x55},
			},
			expected: &DiscoveredInterface{
				IfPhysAddress: "00:11:22:33:44:55",
			},
		},
		{
			name:      "ifAdminStatus update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfAdminStatus,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfAdminStatus + ".1",
				Type:  gosnmp.Integer,
				Value: 1, // up
			},
			expected: &DiscoveredInterface{
				IfAdminStatus: 1,
			},
		},
		{
			name:      "ifOperStatus update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfOperStatus,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfOperStatus + ".1",
				Type:  gosnmp.Integer,
				Value: 1, // up
			},
			expected: &DiscoveredInterface{
				IfOperStatus: 1,
			},
		},
		{
			name:      "ifName update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfName,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfName + ".1",
				Type:  gosnmp.OctetString,
				Value: []byte("Gi0/1"),
			},
			expected: &DiscoveredInterface{
				IfName: "Gi0/1",
			},
		},
		{
			name:      "ifAlias update",
			iface:     &DiscoveredInterface{},
			oidPrefix: oidIfAlias,
			pdu: gosnmp.SnmpPDU{
				Name:  oidIfAlias + ".1",
				Type:  gosnmp.OctetString,
				Value: []byte("Uplink to Router"),
			},
			expected: &DiscoveredInterface{
				IfAlias: "Uplink to Router",
			},
		},
		{
			name: "unknown OID",
			iface: &DiscoveredInterface{
				IfName: "Original",
			},
			oidPrefix: ".1.3.6.1.2.1.99.999", // Unknown OID
			pdu: gosnmp.SnmpPDU{
				Name:  ".1.3.6.1.2.1.99.999.1",
				Type:  gosnmp.OctetString,
				Value: []byte("Should not update"),
			},
			expected: &DiscoveredInterface{
				IfName: "Original", // Should not change
			},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			engine.updateInterfaceFromOID(tt.iface, tt.oidPrefix, tt.pdu)

			// Check specific field that should have been updated
			switch tt.oidPrefix {
			case oidIfDescr:
				assert.Equal(t, tt.expected.IfDescr, tt.iface.IfDescr)
			case oidIfType:
				assert.Equal(t, tt.expected.IfType, tt.iface.IfType)
			case oidIfSpeed:
				assert.Equal(t, tt.expected.IfSpeed, tt.iface.IfSpeed)
			case oidIfPhysAddress:
				assert.Equal(t, tt.expected.IfPhysAddress, tt.iface.IfPhysAddress)
			case oidIfAdminStatus:
				assert.Equal(t, tt.expected.IfAdminStatus, tt.iface.IfAdminStatus)
			case oidIfOperStatus:
				assert.Equal(t, tt.expected.IfOperStatus, tt.iface.IfOperStatus)
			case oidIfName:
				assert.Equal(t, tt.expected.IfName, tt.iface.IfName)
			case oidIfAlias:
				assert.Equal(t, tt.expected.IfAlias, tt.iface.IfAlias)
			default:
				// For unknown OID, verify nothing changed
				assert.Equal(t, tt.expected.IfName, tt.iface.IfName)
			}
		})
	}
}

func TestProcessIfXTablePDUUpdatesNamesAliasAndHighSpeed(t *testing.T) {
	engine := &DiscoveryEngine{logger: logger.NewTestLogger()}
	ifMap := map[int]*DiscoveredInterface{
		7: {
			IfIndex: 7,
		},
	}

	pdus := []gosnmp.SnmpPDU{
		{
			Name:  oidIfName + ".7",
			Type:  gosnmp.OctetString,
			Value: []byte("xe-0/0/7"),
		},
		{
			Name:  oidIfAlias + ".7",
			Type:  gosnmp.OctetString,
			Value: []byte("Backbone uplink"),
		},
		{
			Name:  oidIfHighSpeed + ".7",
			Type:  gosnmp.Gauge32,
			Value: uint(10_000),
		},
	}

	for _, pdu := range pdus {
		require.NoError(t, engine.processIfXTablePDU(pdu, ifMap))
	}

	assert.Equal(t, "xe-0/0/7", ifMap[7].IfName)
	assert.Equal(t, "Backbone uplink", ifMap[7].IfAlias)
	assert.Equal(t, uint64(10_000_000_000), ifMap[7].IfSpeed)
}

func TestHandleIPAdEntIfIndex(t *testing.T) {
	tests := []struct {
		name        string
		pdu         gosnmp.SnmpPDU
		ipToIfIndex map[string]int
		expected    map[string]int
	}{
		{
			name: "valid IP and ifIndex",
			pdu: gosnmp.SnmpPDU{
				Name:  oidIPAdEntIfIndex + ".192.168.1.1",
				Type:  gosnmp.Integer,
				Value: 1,
			},
			ipToIfIndex: make(map[string]int),
			expected: map[string]int{
				"192.168.1.1": 1,
			},
		},
		{
			name: "invalid OID format",
			pdu: gosnmp.SnmpPDU{
				Name:  oidIPAdEntIfIndex + ".invalid",
				Type:  gosnmp.Integer,
				Value: 1,
			},
			ipToIfIndex: make(map[string]int),
			expected:    map[string]int{}, // Should not change
		},
		{
			name: "wrong PDU type",
			pdu: gosnmp.SnmpPDU{
				Name:  oidIPAdEntIfIndex + ".192.168.1.1",
				Type:  gosnmp.OctetString,
				Value: []byte("not an integer"),
			},
			ipToIfIndex: make(map[string]int),
			expected:    map[string]int{}, // Should not change
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			handleIPAdEntIfIndex(tt.pdu, tt.ipToIfIndex)
			assert.Equal(t, tt.expected, tt.ipToIfIndex)
		})
	}
}

func TestGetStandardInterfaceMetrics(t *testing.T) {
	metrics := getStandardInterfaceMetrics()

	// Should have exactly 8 standard metrics
	assert.Len(t, metrics, 8)

	// Create a map for easier lookup
	metricMap := make(map[string]interfaceMetricDef)
	for _, m := range metrics {
		metricMap[m.Name] = m
	}

	// Test traffic metrics
	t.Run("traffic metrics", func(t *testing.T) {
		inOctets := metricMap["ifInOctets"]
		assert.Equal(t, oidIfInOctets, inOctets.OID32)
		assert.Equal(t, oidIfHCInOctets, inOctets.OID64)
		assert.Equal(t, "counter", inOctets.DataType)
		assert.Equal(t, "traffic", inOctets.Category)
		assert.Equal(t, "bytes", inOctets.Unit)

		outOctets := metricMap["ifOutOctets"]
		assert.Equal(t, oidIfOutOctets, outOctets.OID32)
		assert.Equal(t, oidIfHCOutOctets, outOctets.OID64)
		assert.Equal(t, "counter", outOctets.DataType)
		assert.Equal(t, "traffic", outOctets.Category)
		assert.Equal(t, "bytes", outOctets.Unit)
	})

	// Test error metrics
	t.Run("error metrics", func(t *testing.T) {
		inErrors := metricMap["ifInErrors"]
		assert.Equal(t, oidIfInErrors, inErrors.OID32)
		assert.Empty(t, inErrors.OID64) // No 64-bit variant
		assert.Equal(t, "counter", inErrors.DataType)
		assert.Equal(t, "errors", inErrors.Category)
		assert.Equal(t, "errors", inErrors.Unit)

		outErrors := metricMap["ifOutErrors"]
		assert.Equal(t, oidIfOutErrors, outErrors.OID32)
		assert.Empty(t, outErrors.OID64) // No 64-bit variant
		assert.Equal(t, "counter", outErrors.DataType)
		assert.Equal(t, "errors", outErrors.Category)
		assert.Equal(t, "errors", outErrors.Unit)

		inDiscards := metricMap["ifInDiscards"]
		assert.Equal(t, oidIfInDiscards, inDiscards.OID32)
		assert.Empty(t, inDiscards.OID64) // No 64-bit variant
		assert.Equal(t, "counter", inDiscards.DataType)
		assert.Equal(t, "errors", inDiscards.Category)
		assert.Equal(t, "packets", inDiscards.Unit)

		outDiscards := metricMap["ifOutDiscards"]
		assert.Equal(t, oidIfOutDiscards, outDiscards.OID32)
		assert.Empty(t, outDiscards.OID64) // No 64-bit variant
		assert.Equal(t, "counter", outDiscards.DataType)
		assert.Equal(t, "errors", outDiscards.Category)
		assert.Equal(t, "packets", outDiscards.Unit)
	})

	// Test packet metrics
	t.Run("packet metrics", func(t *testing.T) {
		inPkts := metricMap["ifInUcastPkts"]
		assert.Equal(t, oidIfInUcastPkts, inPkts.OID32)
		assert.Equal(t, oidIfHCInUcastPkts, inPkts.OID64)
		assert.Equal(t, "counter", inPkts.DataType)
		assert.Equal(t, "packets", inPkts.Category)
		assert.Equal(t, "packets", inPkts.Unit)

		outPkts := metricMap["ifOutUcastPkts"]
		assert.Equal(t, oidIfOutUcastPkts, outPkts.OID32)
		assert.Equal(t, oidIfHCOutUcastPkts, outPkts.OID64)
		assert.Equal(t, "counter", outPkts.DataType)
		assert.Equal(t, "packets", outPkts.Category)
		assert.Equal(t, "packets", outPkts.Unit)
	})
}

func TestInterfaceMetricStruct(t *testing.T) {
	metric := InterfaceMetric{
		Name:          "ifInOctets",
		OID:           ".1.3.6.1.2.1.2.2.1.10",
		DataType:      "counter",
		Supports64Bit: true,
		OID64Bit:      ".1.3.6.1.2.1.31.1.1.1.6",
		Category:      "traffic",
		Unit:          "bytes",
	}

	assert.Equal(t, "ifInOctets", metric.Name)
	assert.Equal(t, ".1.3.6.1.2.1.2.2.1.10", metric.OID)
	assert.Equal(t, "counter", metric.DataType)
	assert.True(t, metric.Supports64Bit)
	assert.Equal(t, ".1.3.6.1.2.1.31.1.1.1.6", metric.OID64Bit)
	assert.Equal(t, "traffic", metric.Category)
	assert.Equal(t, "bytes", metric.Unit)
}

func TestInterfaceMetricCategories(t *testing.T) {
	// Test that all metrics have valid categories
	validCategories := map[string]bool{
		"traffic":       true,
		"errors":        true,
		"packets":       true,
		"environmental": true,
		"status":        true,
	}

	metrics := getStandardInterfaceMetrics()
	for _, m := range metrics {
		assert.True(t, validCategories[m.Category],
			"Metric %s has invalid category: %s", m.Name, m.Category)
	}
}

func TestInterfaceMetricUnits(t *testing.T) {
	// Test that all metrics have valid units
	validUnits := map[string]bool{
		"bytes":   true,
		"packets": true,
		"errors":  true,
		"celsius": true,
		"rpm":     true,
		"percent": true,
		"watts":   true,
	}

	metrics := getStandardInterfaceMetrics()
	for _, m := range metrics {
		assert.True(t, validUnits[m.Unit],
			"Metric %s has invalid unit: %s", m.Name, m.Unit)
	}
}

func TestMetric64BitVariants(t *testing.T) {
	metrics := getStandardInterfaceMetrics()

	// Count metrics with 64-bit support
	with64Bit := 0
	without64Bit := 0

	for _, m := range metrics {
		if m.OID64 != "" {
			with64Bit++
		} else {
			without64Bit++
		}
	}

	// Traffic metrics (ifInOctets, ifOutOctets) and packet metrics
	// (ifInUcastPkts, ifOutUcastPkts) should have 64-bit variants
	assert.Equal(t, 4, with64Bit, "Expected 4 metrics with 64-bit support")

	// Error metrics (ifInErrors, ifOutErrors, ifInDiscards, ifOutDiscards)
	// should not have 64-bit variants
	assert.Equal(t, 4, without64Bit, "Expected 4 metrics without 64-bit support")
}

func TestDiscoveredInterfaceAvailableMetrics(t *testing.T) {
	iface := &DiscoveredInterface{
		DeviceIP:     "192.168.1.1",
		IfIndex:      1,
		IfName:       "eth0",
		IfOperStatus: 1,
	}

	// Initially nil
	assert.Nil(t, iface.AvailableMetrics)

	// Add metrics
	iface.AvailableMetrics = []InterfaceMetric{
		{
			Name:          "ifInOctets",
			OID:           oidIfInOctets,
			DataType:      "counter",
			Supports64Bit: true,
			OID64Bit:      oidIfHCInOctets,
			Category:      "traffic",
			Unit:          "bytes",
		},
		{
			Name:          "ifOutOctets",
			OID:           oidIfOutOctets,
			DataType:      "counter",
			Supports64Bit: true,
			OID64Bit:      oidIfHCOutOctets,
			Category:      "traffic",
			Unit:          "bytes",
		},
	}

	assert.Len(t, iface.AvailableMetrics, 2)
	assert.Equal(t, "ifInOctets", iface.AvailableMetrics[0].Name)
	assert.Equal(t, "ifOutOctets", iface.AvailableMetrics[1].Name)
	assert.True(t, iface.AvailableMetrics[0].Supports64Bit)
	assert.True(t, iface.AvailableMetrics[1].Supports64Bit)
}

func TestBuildSNMPFingerprintFromDevice(t *testing.T) {
	device := &DiscoveredDevice{
		SysName:       "farm01",
		SysDescr:      "Ubiquiti UniFi UDM-Pro 4.4.6 Linux 4.19.152 al324",
		SysObjectID:   ".1.3.6.1.4.1.8072.3.2.10",
		SysContact:    "mfreeman",
		SysLocation:   "office",
		IPForwarding:  1,
		BridgeBaseMAC: "F4:92:BF:75:C7:2B",
	}

	fp := buildSNMPFingerprintFromDevice(device, map[string]string{"system.sys_name": "malformed"})
	require.NotNil(t, fp)
	require.NotNil(t, fp.System)
	require.NotNil(t, fp.Bridge)
	assert.Equal(t, "farm01", fp.System.SysName)
	assert.Equal(t, int32(1), fp.System.IPForwarding)
	assert.Equal(t, "F4:92:BF:75:C7:2B", fp.Bridge.BridgeBaseMAC)
	assert.Equal(t, "malformed", fp.ExtractionErrors["system.sys_name"])
}

func TestBuildSNMPFingerprintFromDeviceNil(t *testing.T) {
	assert.Nil(t, buildSNMPFingerprintFromDevice(nil, nil))
}

func TestParseVLANIDFromOID(t *testing.T) {
	tests := []struct {
		name     string
		oid      string
		expected int32
		ok       bool
	}{
		{
			name:     "static table vlan",
			oid:      ".1.3.6.1.2.1.17.7.1.4.3.1.2.100",
			expected: 100,
			ok:       true,
		},
		{
			name:     "current table vlan",
			oid:      ".1.3.6.1.2.1.17.7.1.4.2.1.4.0.3",
			expected: 3,
			ok:       true,
		},
		{
			name: "invalid oid",
			oid:  ".1.3.6.1.2.1.17.invalid",
			ok:   false,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			got, ok := parseVLANIDFromOID(tt.oid)
			assert.Equal(t, tt.ok, ok)
			if ok {
				assert.Equal(t, tt.expected, got)
			}
		})
	}
}

func TestBytesToHexString(t *testing.T) {
	assert.Equal(t, "01FE", bytesToHexString([]byte{0x01, 0xFE}))
	assert.Empty(t, bytesToHexString(nil))
}

func TestSNMPSeedFailureTrackingAndCIDREvaluation(t *testing.T) {
	engine := &DiscoveryEngine{
		config: &Config{Timeout: 50 * time.Millisecond, Retries: 0},
		logger: logger.NewTestLogger(),
	}

	t.Run("cidr 0-hit failure", func(t *testing.T) {
		job := &DiscoveryJob{
			ID:     "job-cidr-fail",
			Status: &DiscoveryStatus{Status: DiscoveryStatusRunning},
			Params: &DiscoveryParams{
				Type:  DiscoveryTypeFull,
				Mode:  "snmp",
				Seeds: []string{"192.0.2.0/29"},
			},
			Results: &DiscoveryResults{},
		}
		engine.recordSNMPTargetFailure(job, "192.0.2.1", snmpPollingModeIdentity, errTestSNMPTimeout)
		engine.recordSNMPTargetFailure(job, "192.0.2.2", snmpPollingModeIdentity, errTestSNMPTimeout)

		report := engine.buildRunReportLocked(job)
		assert.Equal(t, "error", report.Status)
		assert.Equal(t, 1, report.TotalSeeds)
		assert.Equal(t, 1, report.FailedSeeds)
		assert.Contains(t, report.Error, "192.0.2.0/29: 0 devices found")
	})

	t.Run("cidr partial hit succeeds and /32 checks interface enrichment", func(t *testing.T) {
		job := &DiscoveryJob{
			ID:     "job-cidr-ok",
			Status: &DiscoveryStatus{Status: DiscoveryStatusRunning},
			Params: &DiscoveryParams{
				Type:  DiscoveryTypeFull,
				Mode:  "snmp",
				Seeds: []string{"192.0.2.0/29", "198.51.100.10/32"},
			},
			Results: &DiscoveryResults{
				Devices: []*DiscoveredDevice{{DeviceID: "mac-001122334455", IP: "192.0.2.2"}},
			},
		}
		engine.recordSNMPTargetFailure(job, "192.0.2.1", snmpPollingModeIdentity, errTestSNMPTimeout)
		engine.recordSNMPTargetSysInfoSuccess(job, "192.0.2.2")
		engine.recordSNMPTargetInterfaceSuccess(job, "192.0.2.2")

		// /32 answered sysinfo but failed interface enrichment
		engine.recordSNMPTargetSysInfoSuccess(job, "198.51.100.10")
		engine.recordSNMPTargetInterfaceFailure(job, "198.51.100.10", errTestIfTableWalkTimeout)

		report := engine.buildRunReportLocked(job)
		assert.Equal(t, "error", report.Status)
		assert.Equal(t, 2, report.TotalSeeds)
		assert.Equal(t, 1, report.FailedSeeds)
		assert.Contains(t, report.Error, "198.51.100.10/32: ifTable walk timeout")
	})

	t.Run("topology sysinfo success keeps enrichment interface error", func(t *testing.T) {
		job := &DiscoveryJob{
			ID:     "job-full-phases",
			Status: &DiscoveryStatus{Status: DiscoveryStatusRunning},
			Params: &DiscoveryParams{
				Type:  DiscoveryTypeFull,
				Mode:  "snmp",
				Seeds: []string{"198.51.100.20"},
			},
			Results: &DiscoveryResults{},
		}
		engine.recordSNMPTargetSysInfoSuccess(job, "198.51.100.20")
		engine.recordSNMPTargetInterfaceFailure(job, "198.51.100.20", errTestIfXTableTimeout)
		engine.recordSNMPTargetSysInfoSuccess(job, "198.51.100.20")

		report := engine.buildRunReportLocked(job)
		assert.Equal(t, "error", report.Status)
		assert.Equal(t, 1, report.FailedSeeds)
		assert.Contains(t, report.Error, "198.51.100.20: ifXTable walk timeout")
	})

	t.Run("api_only skips SNMP seed tracking", func(t *testing.T) {
		job := &DiscoveryJob{
			ID:     "job-api-only",
			Status: &DiscoveryStatus{Status: DiscoveryStatusRunning},
			Params: &DiscoveryParams{
				Type:  DiscoveryTypeFull,
				Mode:  "api_only",
				Seeds: []string{"192.0.2.10"},
			},
			Results: &DiscoveryResults{
				Devices: []*DiscoveredDevice{{DeviceID: "mac-aabbccddeeff", IP: "192.0.2.10"}},
			},
		}

		report := engine.buildRunReportLocked(job)
		assert.Equal(t, "success", report.Status)
		assert.Equal(t, 0, report.TotalSeeds)
		assert.Equal(t, 0, report.FailedSeeds)
	})
}

func TestSNMPScanTargetRecordsClientSetupAndQueryFailures(t *testing.T) {
	engine := &DiscoveryEngine{
		config: &Config{Timeout: 50 * time.Millisecond, Retries: 0},
		logger: logger.NewTestLogger(),
	}

	job := &DiscoveryJob{
		ID:     "job-scan-fail",
		ctx:    context.Background(),
		Status: &DiscoveryStatus{Status: DiscoveryStatusRunning},
		Params: &DiscoveryParams{
			Type:        DiscoveryTypeInterfaces,
			Mode:        "snmp",
			Seeds:       []string{"192.0.2.44"},
			Credentials: &SNMPCredentials{}, // Unsupported empty version -> setupSNMPClient fails
		},
		Results: &DiscoveryResults{},
	}

	engine.scanTargetForSNMP(context.Background(), job, "192.0.2.44", snmpPollingModeIdentity)

	outcome := job.targetSNMPOutcomes["192.0.2.44"]
	require.NotNil(t, outcome)
	assert.False(t, outcome.sysInfoOK)
	assert.Contains(t, outcome.sysInfoErr, "unsupported SNMP version")

	// Also verify handleInterfaceDiscoverySNMP records queryInterfaces failure.
	job2 := &DiscoveryJob{
		ID:      "job-iface-fail",
		ctx:     context.Background(),
		Status:  &DiscoveryStatus{Status: DiscoveryStatusRunning},
		Params:  &DiscoveryParams{Type: DiscoveryTypeInterfaces, Mode: "snmp", Seeds: []string{"192.0.2.45"}},
		Results: &DiscoveryResults{},
	}
	engine.recordSNMPTargetSysInfoSuccess(job2, "192.0.2.45")
	engine.handleInterfaceDiscoverySNMP(job2, &gosnmp.GoSNMP{Target: "192.0.2.45"}, "192.0.2.45")

	outcome2 := job2.targetSNMPOutcomes["192.0.2.45"]
	require.NotNil(t, outcome2)
	assert.True(t, outcome2.sysInfoOK)
	assert.False(t, outcome2.interfacesOK)
	assert.NotEmpty(t, outcome2.interfacesErr)
}

func TestTruncateUTF8BytesRespectsRuneBoundary(t *testing.T) {
	input := strings.Repeat("é", 200) // 400 bytes, 200 runes
	got := truncateUTF8Bytes(input, 256)
	assert.LessOrEqual(t, len(got), 256)
	assert.True(t, utf8.ValidString(got))
	assert.True(t, strings.HasSuffix(got, "..."))
}
