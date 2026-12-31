/*
 * Copyright 2026 Carver Automation Corporation.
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
	"testing"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

func TestDecodePortBitmap(t *testing.T) {
	// MSB of byte 0 is port 1; 0xA0 = 1010_0000 => ports 1, 3; 0x01 => port 16
	ports := decodePortBitmap([]byte{0xA0, 0x01})
	assert.Equal(t, []int32{1, 3, 16}, ports)
}

func TestExtractLAGMembersFromPDUs(t *testing.T) {
	ifNames := map[int32]string{
		100: "Port-Channel2000",
		55:  "Ethernet55/1",
		56:  "Ethernet56/1",
	}

	dot3ad := []gosnmp.SnmpPDU{
		{Name: oidDot3adAggPortSelectedAgg + ".55", Type: gosnmp.Integer, Value: 100},
	}
	ifStack := []gosnmp.SnmpPDU{
		{Name: oidIfStackStatus + ".100.56", Type: gosnmp.Integer, Value: 1},
	}

	members := extractLAGMembersFromPDUs(ifNames, dot3ad, ifStack)
	require.Len(t, members, 2)

	assert.Equal(t, "Port-Channel2000", members[0].LAGIfName)
	assert.Equal(t, "Ethernet55/1", members[0].MemberIfName)
	assert.Equal(t, "dot3ad", members[0].Source)

	assert.Equal(t, "Port-Channel2000", members[1].LAGIfName)
	assert.Equal(t, "Ethernet56/1", members[1].MemberIfName)
	assert.Equal(t, "ifStackTable", members[1].Source)
}

func TestSTPPortStateName(t *testing.T) {
	assert.Equal(t, "forwarding", stpPortStateName(5))
	assert.Equal(t, "blocking", stpPortStateName(2))
	assert.Equal(t, "unknown", stpPortStateName(99))
}
