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

package agent

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/agent/snmp"
	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

type fakeSNMPWalkRunner struct {
	pdus         []gosnmp.SnmpPDU
	usedWalk     bool
	usedBulkWalk bool
	walkErr      error
}

func (f *fakeSNMPWalkRunner) Walk(_ string, walkFn gosnmp.WalkFunc) error {
	f.usedWalk = true
	for _, pdu := range f.pdus {
		if err := walkFn(pdu); err != nil {
			return err
		}
	}
	return f.walkErr
}

func (f *fakeSNMPWalkRunner) BulkWalk(_ string, walkFn gosnmp.WalkFunc) error {
	f.usedBulkWalk = true
	for _, pdu := range f.pdus {
		if err := walkFn(pdu); err != nil {
			return err
		}
	}
	return f.walkErr
}

func TestValidateSNMPWalkRootOID(t *testing.T) {
	valid := []struct {
		in   string
		want string
	}{
		{"1.3.6.1.2.1.1", "1.3.6.1.2.1.1"},
		{".1.3.6.1.2.1.2.2", "1.3.6.1.2.1.2.2"},
		{"  .1.3.6.1  ", "1.3.6.1"},
	}
	for _, tc := range valid {
		got, err := validateSNMPWalkRootOID(tc.in)
		require.NoError(t, err, "input=%q", tc.in)
		assert.Equal(t, tc.want, got)
	}

	invalid := []string{"", ".", "1..3", "1.3.", "iso.org.dod", "1.3.6.a", "1.3.6 1"}
	for _, raw := range invalid {
		_, err := validateSNMPWalkRootOID(raw)
		assert.Error(t, err, "expected invalid OID error for %q", raw)
	}
}

func TestNormalizeSNMPWalkRequest_ClampsLimitsAndMapsVersions(t *testing.T) {
	req, err := normalizeSNMPWalkRequest(snmpWalkPayload{
		TargetIP:       "192.0.2.10",
		Version:        "2c",
		Community:      "synth-comm",
		RootOID:        ".1.3.6.1.2.1.1",
		MaxVarbinds:    5000,
		TimeoutSeconds: 120,
		MaxRepetitions: 200,
	})
	require.NoError(t, err)
	assert.Equal(t, defaultSNMPWalkPort, req.Port)
	assert.Equal(t, snmp.Version2c, req.Version)
	assert.Equal(t, "1.3.6.1.2.1.1", req.RootOID)
	assert.Equal(t, maxSNMPWalkMaxVarbinds, req.MaxVarbinds)
	assert.Equal(t, maxSNMPWalkTimeoutSeconds, req.TimeoutSeconds)
	assert.Equal(t, maxSNMPWalkMaxRepetitions, req.MaxRepetitions)

	// Defaults when omitted
	reqDefault, err := normalizeSNMPWalkRequest(snmpWalkPayload{
		TargetIP:  "192.0.2.11",
		Community: "synth-comm",
		RootOID:   "1.3.6.1.2.1.1",
	})
	require.NoError(t, err)
	assert.Equal(t, snmp.Version2c, reqDefault.Version)
	assert.Equal(t, defaultSNMPWalkMaxVarbinds, reqDefault.MaxVarbinds)
	assert.Equal(t, defaultSNMPWalkTimeoutSeconds, reqDefault.TimeoutSeconds)
	assert.Equal(t, defaultSNMPWalkMaxRepetitions, reqDefault.MaxRepetitions)

	// SNMPv3 mapping preserves auth/priv configuration for snmp.NewSession
	v3 := synthV3Config(12)
	reqV3, err := normalizeSNMPWalkRequest(snmpWalkPayload{
		TargetIP: "192.0.2.12",
		Version:  "v3",
		RootOID:  "1.3.6.1.2.1.1",
		V3Auth:   v3,
	})
	require.NoError(t, err)
	session, err := snmp.NewSession(buildSNMPWalkTarget(reqV3, 5*time.Second))
	require.NoError(t, err)
	assert.Equal(t, gosnmp.Version3, session.Version)
	assert.Equal(t, gosnmp.AuthPriv, session.MsgFlags)

	// Rejects missing credentials & invalid version / IP
	_, err = normalizeSNMPWalkRequest(snmpWalkPayload{TargetIP: "192.0.2.10", RootOID: "1.3.6.1"})
	assert.Error(t, err)
	_, err = normalizeSNMPWalkRequest(snmpWalkPayload{TargetIP: "not-an-ip", Community: "c", RootOID: "1.3.6.1"})
	assert.Error(t, err)
	_, err = normalizeSNMPWalkRequest(snmpWalkPayload{TargetIP: "192.0.2.10", Version: "v4", Community: "c", RootOID: "1.3.6.1"})
	assert.Error(t, err)
}

func TestExecuteSNMPWalk_V1WalkVsV2cBulkWalkAndTruncation(t *testing.T) {
	pdus := []gosnmp.SnmpPDU{
		{Name: ".1.3.6.1.2.1.1.1.0", Type: gosnmp.OctetString, Value: []byte("Synthetic Switch OS")},
		{Name: ".1.3.6.1.2.1.1.3.0", Type: gosnmp.TimeTicks, Value: uint32(12345)},
		{Name: ".1.3.6.1.2.1.1.4.0", Type: gosnmp.OctetString, Value: []byte("noc@example.test")},
		{Name: ".1.3.6.1.2.1.2.2.1.10.1", Type: gosnmp.Counter64, Value: uint64(9876543210)},
	}

	v1Runner := &fakeSNMPWalkRunner{pdus: pdus}
	resV1, err := executeSNMPWalk(context.Background(), v1Runner, snmpWalkRequest{
		TargetIP:    "192.0.2.10",
		Version:     snmp.Version1,
		RootOID:     "1.3.6.1.2.1.1",
		MaxVarbinds: 10,
	})
	require.NoError(t, err)
	assert.True(t, v1Runner.usedWalk)
	assert.False(t, v1Runner.usedBulkWalk)
	assert.False(t, resV1.Truncated)
	assert.Equal(t, 4, resV1.VarbindCount)
	assert.Equal(t, "1.3.6.1.2.1.1.1.0", resV1.Varbinds[0].OID)
	assert.Equal(t, "OCTET STRING", resV1.Varbinds[0].Type)
	assert.Equal(t, "Synthetic Switch OS", resV1.Varbinds[0].Value)
	assert.Equal(t, "TimeTicks", resV1.Varbinds[1].Type)
	assert.Equal(t, "12345", resV1.Varbinds[1].Value)
	assert.Equal(t, "Counter64", resV1.Varbinds[3].Type)
	assert.Equal(t, "9876543210", resV1.Varbinds[3].Value)

	v2Runner := &fakeSNMPWalkRunner{pdus: pdus}
	resV2, err := executeSNMPWalk(context.Background(), v2Runner, snmpWalkRequest{
		TargetIP:    "192.0.2.10",
		Version:     snmp.Version2c,
		RootOID:     "1.3.6.1.2.1.1",
		MaxVarbinds: 2,
	})
	require.NoError(t, err)
	assert.False(t, v2Runner.usedWalk)
	assert.True(t, v2Runner.usedBulkWalk)
	assert.True(t, resV2.Truncated)
	assert.Equal(t, 2, resV2.VarbindCount)
}

func TestExecuteSNMPWalk_StopsAtByteBudget(t *testing.T) {
	largeVal := []byte(strings.Repeat("x", 200*1024))
	pdus := make([]gosnmp.SnmpPDU, 5)
	for i := range pdus {
		pdus[i] = gosnmp.SnmpPDU{
			Name:  fmt.Sprintf(".1.3.6.1.2.1.1.%d.0", i+1),
			Type:  gosnmp.OctetString,
			Value: largeVal,
		}
	}

	runner := &fakeSNMPWalkRunner{pdus: pdus}
	res, err := executeSNMPWalk(context.Background(), runner, snmpWalkRequest{
		TargetIP:    "192.0.2.10",
		Version:     snmp.Version2c,
		RootOID:     "1.3.6.1.2.1.1",
		MaxVarbinds: 100,
	})
	require.NoError(t, err)
	assert.True(t, res.Truncated)
	assert.Equal(t, 2, res.VarbindCount)
}

func synthV3Config(n int) *snmp.V3Auth {
	cfg := &snmp.V3Auth{
		Username:      "synth-user",
		SecurityLevel: snmp.SecurityLevelAuthPriv,
		AuthProtocol:  snmp.AuthProtocolSHA256,
		PrivProtocol:  snmp.PrivProtocolAES,
	}
	cfg.AuthPassword = strings.Repeat("x", n)
	cfg.PrivPassword = strings.Repeat("y", n)
	return cfg
}

func TestSanitizeSNMPWalkError_RedactsSecrets(t *testing.T) {
	comm := strings.Repeat("c", 14)
	v3 := synthV3Config(14)
	req := snmpWalkRequest{
		Community: comm,
		V3Auth:    v3,
	}

	raw := errors.New("auth failed for " + comm + " / " + v3.AuthPassword + " / " + v3.PrivPassword)
	cleaned := sanitizeSNMPWalkError(raw, req)
	assert.NotContains(t, cleaned, comm)
	assert.NotContains(t, cleaned, v3.AuthPassword)
	assert.NotContains(t, cleaned, v3.PrivPassword)
	assert.Contains(t, cleaned, "[REDACTED]")
}
