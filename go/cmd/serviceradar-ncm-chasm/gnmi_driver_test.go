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

package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/base64"
	"encoding/json"
	"encoding/pem"
	"fmt"
	"math/big"
	"net"
	"strconv"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/carverauto/serviceradar/go/pkg/addon"
	"github.com/openconfig/gnmi/proto/gnmi"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/status"
)

type syntheticCertBundle struct {
	caPEM         []byte
	serverCert    tls.Certificate
	clientCertPEM []byte
	clientKeyPEM  []byte
	caPool        *x509.CertPool
}

func generateSyntheticCerts(t *testing.T, serverDNS string) syntheticCertBundle {
	t.Helper()
	now := time.Now().Add(-time.Minute)
	notAfter := now.Add(time.Hour)

	caKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("ca key: %v", err)
	}
	caTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Synthetic Test CA"},
		NotBefore:             now,
		NotAfter:              notAfter,
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	caDER, err := x509.CreateCertificate(rand.Reader, caTmpl, caTmpl, &caKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("ca cert: %v", err)
	}
	caCert, err := x509.ParseCertificate(caDER)
	if err != nil {
		t.Fatalf("parse ca: %v", err)
	}
	caPEM := pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: caDER})
	caPool := x509.NewCertPool()
	caPool.AddCert(caCert)

	srvKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("server key: %v", err)
	}
	srvTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(2),
		Subject:      pkix.Name{CommonName: serverDNS},
		DNSNames:     []string{serverDNS, "localhost"},
		IPAddresses:  []net.IP{net.ParseIP("127.0.0.1")},
		NotBefore:    now,
		NotAfter:     notAfter,
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
	}
	srvDER, err := x509.CreateCertificate(rand.Reader, srvTmpl, caCert, &srvKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("server cert: %v", err)
	}
	srvKeyDER, err := x509.MarshalECPrivateKey(srvKey)
	if err != nil {
		t.Fatalf("server key der: %v", err)
	}
	serverCert, err := tls.X509KeyPair(
		pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: srvDER}),
		pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: srvKeyDER}),
	)
	if err != nil {
		t.Fatalf("server keypair: %v", err)
	}

	cliKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("client key: %v", err)
	}
	cliTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(3),
		Subject:      pkix.Name{CommonName: "ncm-client.example.net"},
		NotBefore:    now,
		NotAfter:     notAfter,
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageClientAuth},
	}
	cliDER, err := x509.CreateCertificate(rand.Reader, cliTmpl, caCert, &cliKey.PublicKey, caKey)
	if err != nil {
		t.Fatalf("client cert: %v", err)
	}
	cliKeyDER, err := x509.MarshalECPrivateKey(cliKey)
	if err != nil {
		t.Fatalf("client key der: %v", err)
	}

	return syntheticCertBundle{
		caPEM:         caPEM,
		serverCert:    serverCert,
		clientCertPEM: pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: cliDER}),
		clientKeyPEM:  pem.EncodeToMemory(&pem.Block{Type: "EC PRIVATE KEY", Bytes: cliKeyDER}),
		caPool:        caPool,
	}
}

type fakeGNMIServer struct {
	gnmi.UnimplementedGNMIServer
	mu           sync.Mutex
	wantUser     string
	wantPass     string
	lastGetReq   *gnmi.GetRequest
	setRequests  []*gnmi.SetRequest
	forceErrMsg  string
	setErr       error
	getResponses map[string]*gnmi.TypedValue
	getOverride  func(*gnmi.GetRequest) (*gnmi.GetResponse, error)
}

func (s *fakeGNMIServer) checkAuth(ctx context.Context) error {
	if s.wantUser == "" && s.wantPass == "" {
		return nil
	}
	md, ok := metadata.FromIncomingContext(ctx)
	if !ok {
		return status.Error(codes.Unauthenticated, "missing metadata")
	}
	users := md.Get("username")
	passes := md.Get("password")
	if len(users) == 0 || users[0] != s.wantUser || len(passes) == 0 || passes[0] != s.wantPass {
		return status.Errorf(codes.Unauthenticated, "bad credentials user=%v pass=%v", users, passes)
	}
	return nil
}

func (s *fakeGNMIServer) Capabilities(ctx context.Context, _ *gnmi.CapabilityRequest) (*gnmi.CapabilityResponse, error) {
	if err := s.checkAuth(ctx); err != nil {
		return nil, err
	}
	if s.forceErrMsg != "" {
		return nil, status.Error(codes.Internal, s.forceErrMsg)
	}
	return &gnmi.CapabilityResponse{
		SupportedModels: []*gnmi.ModelData{
			{Name: "openconfig-interfaces", Organization: "OpenConfig working group", Version: "3.1.0"},
			{Name: "openconfig-network-instance", Organization: "OpenConfig working group", Version: "2.4.0"},
		},
		SupportedEncodings: []gnmi.Encoding{gnmi.Encoding_JSON_IETF, gnmi.Encoding_JSON, gnmi.Encoding_ASCII},
		GNMIVersion:        "0.10.0",
	}, nil
}

func (s *fakeGNMIServer) Get(ctx context.Context, req *gnmi.GetRequest) (*gnmi.GetResponse, error) {
	if err := s.checkAuth(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.lastGetReq = req
	if s.getOverride != nil {
		return s.getOverride(req)
	}
	if s.forceErrMsg != "" {
		return nil, status.Error(codes.FailedPrecondition, s.forceErrMsg)
	}
	var updates []*gnmi.Update
	for _, p := range req.GetPath() {
		key := formatGNMIPath(nil, p)
		tv, ok := s.getResponses[key]
		if !ok {
			switch req.GetEncoding() {
			case gnmi.Encoding_JSON:
				tv = &gnmi.TypedValue{Value: &gnmi.TypedValue_JsonVal{JsonVal: []byte(`{"mtu":9000}`)}}
			case gnmi.Encoding_ASCII:
				tv = &gnmi.TypedValue{Value: &gnmi.TypedValue_AsciiVal{AsciiVal: "hostname edge-01.example.net"}}
			case gnmi.Encoding_BYTES, gnmi.Encoding_PROTO:
				return nil, status.Error(codes.Unimplemented, "unsupported encoding")
			case gnmi.Encoding_JSON_IETF:
				tv = &gnmi.TypedValue{Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: []byte(`{"openconfig-interfaces:config":{"name":"Ethernet1/1","mtu":9216}}`)}}
			}
		}
		updates = append(updates, &gnmi.Update{Path: p, Val: tv})
	}
	return &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{Timestamp: time.Now().UnixNano(), Update: updates}},
	}, nil
}

func (s *fakeGNMIServer) Set(ctx context.Context, req *gnmi.SetRequest) (*gnmi.SetResponse, error) {
	if err := s.checkAuth(ctx); err != nil {
		return nil, err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	s.setRequests = append(s.setRequests, req)
	if s.setErr != nil {
		return nil, s.setErr
	}
	if s.forceErrMsg != "" {
		return nil, status.Error(codes.PermissionDenied, s.forceErrMsg)
	}
	var results []*gnmi.UpdateResult
	for _, p := range req.GetDelete() {
		results = append(results, &gnmi.UpdateResult{Path: p, Op: gnmi.UpdateResult_DELETE})
	}
	for _, u := range req.GetReplace() {
		results = append(results, &gnmi.UpdateResult{Path: u.GetPath(), Op: gnmi.UpdateResult_REPLACE})
	}
	for _, u := range req.GetUpdate() {
		results = append(results, &gnmi.UpdateResult{Path: u.GetPath(), Op: gnmi.UpdateResult_UPDATE})
	}
	return &gnmi.SetResponse{Response: results, Timestamp: time.Now().UnixNano()}, nil
}

func startFakeGNMIServer(t *testing.T, srv *fakeGNMIServer, tlsCfg *tls.Config) (string, int) {
	t.Helper()
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen: %v", err)
	}
	var opts []grpc.ServerOption
	if tlsCfg != nil {
		opts = append(opts, grpc.Creds(credentials.NewTLS(tlsCfg)))
	}
	gs := grpc.NewServer(opts...)
	gnmi.RegisterGNMIServer(gs, srv)
	go func() { _ = gs.Serve(lis) }()
	t.Cleanup(gs.Stop)
	host, portStr, err := net.SplitHostPort(lis.Addr().String())
	if err != nil {
		t.Fatalf("split addr: %v", err)
	}
	port, err := strconv.Atoi(portStr)
	if err != nil {
		t.Fatalf("atoi port: %v", err)
	}
	return host, port
}

func runGNMICmd(t *testing.T, cfg ncmConfig, key []byte, req commandRequest, bundle secretBundle) executionResult {
	t.Helper()
	env, err := sealSecrets(key, req.ReturnID, bundle)
	if err != nil {
		t.Fatalf("sealSecrets: %v", err)
	}
	req.SealedSecrets = env
	payload, err := json.Marshal(req)
	if err != nil {
		t.Fatalf("marshal req: %v", err)
	}
	exec := newExecutor(nil)
	return exec.runReturn(context.Background(), req.ReturnID, payload, cfg, nil)
}

const testOpenConfigOrigin = "openconfig"

func TestGNMICapabilitiesGetSetAndRelayFraming(t *testing.T) {
	certs := generateSyntheticCerts(t, "edge-01.example.net")
	testPass := t.Name() + "-pw"
	srv := &fakeGNMIServer{wantUser: "netops-ro", wantPass: testPass}
	host, port := startFakeGNMIServer(t, srv, &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{certs.serverCert},
		ClientAuth:   tls.RequireAndVerifyClientCert,
		ClientCAs:    certs.caPool,
	})
	cfg, key := testConfigWithKey(t)
	bundle := secretBundle{
		Username:      "netops-ro",
		Password:      testPass,
		ClientCertPEM: string(certs.clientCertPEM),
		ClientKeyPEM:  string(certs.clientKeyPEM),
		CACertPEM:     string(certs.caPEM),
	}

	// 1. Capabilities over mTLS + metadata auth + SNI override.
	capsRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID:       "ret-caps-1",
		Operation:      "gnmi_capabilities",
		DeviceUID:      "dev-192-0-2-10",
		Host:           host,
		Port:           port,
		Transport:      "gnmi",
		GNMITLSMode:    "mtls",
		GNMIServerName: "edge-01.example.net",
		GNMIEncoding:   "json_ietf",
	}, bundle)
	checkGNMICapabilities(t, capsRes)

	// 2. Get(CONFIG) JSON_IETF returns serviceradar.gnmi_config_snapshot.v1 envelope preserving origin/path/verbatim bytes.
	getCfg := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID:       "ret-get-cfg",
		Operation:      "gnmi_get",
		DeviceUID:      "dev-192-0-2-10",
		Host:           host,
		Port:           port,
		Transport:      "gnmi",
		GNMITLSMode:    "mtls",
		GNMIServerName: "edge-01.example.net",
		GNMIOrigin:     "openconfig",
		GNMIDataType:   "CONFIG",
		GNMIEncoding:   "json_ietf",
		GNMIPaths:      []string{`/interfaces/interface[name=Ethernet1\/1]/config`},
	}, bundle)
	checkGNMIConfigSnapshot(t, getCfg, srv)

	// 3. Get(STATE) JSON and ASCII encodings.
	getJSON := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-get-json", Operation: "gnmi_get", DeviceUID: "dev-192-0-2-10",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "mtls",
		GNMIServerName: "edge-01.example.net", GNMIDataType: "STATE", GNMIEncoding: "json",
		GNMIPaths: []string{"/system/config"},
	}, bundle)
	if getJSON.Status != testSucceeded || getJSON.ConfigFormat != "yang_json" {
		t.Fatalf("get json failed: %+v", getJSON)
	}
	var jsonEnv gnmiConfigSnapshotEnvelope
	if err := json.Unmarshal([]byte(getJSON.Body), &jsonEnv); err != nil {
		t.Fatalf("unmarshal json envelope: %v", err)
	}
	if jsonEnv.Updates[0].ValJSON != `{"mtu":9000}` {
		t.Fatalf("unexpected json update value: %+v", jsonEnv.Updates[0])
	}
	getASCII := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-get-ascii", Operation: "gnmi_get", DeviceUID: "dev-192-0-2-10",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "mtls",
		GNMIServerName: "edge-01.example.net", GNMIDataType: "STATE", GNMIEncoding: "ascii",
		GNMIPaths: []string{"/system/config"},
	}, bundle)
	if getASCII.Status != testSucceeded || getASCII.ConfigFormat != "cli_text" || getASCII.Body != "hostname edge-01.example.net" {
		t.Fatalf("get ascii failed: %+v", getASCII)
	}

	// 4. Atomic Set combining delete + replace + update in ONE RPC (sealed inside envelope, ASN in 64496-64511).
	setBundle := bundle
	setBundle.GNMIOperations = []gnmiOperation{
		{Op: "delete", Path: "/interfaces/interface[name=Ethernet2]/config/description"},
		{Op: "replace", Path: "/interfaces/interface[name=Ethernet1]/config/mtu", ValueJSON: json.RawMessage(`9216`)},
		{Op: "update", Path: "/network-instances/network-instance[name=default]/protocols/protocol/bgp/global/config/as", ValueJSON: json.RawMessage(`64496`)},
	}
	setRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-set-1", Operation: "gnmi_set", DeviceUID: "dev-192-0-2-10",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "mtls",
		GNMIServerName: "edge-01.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
	}, setBundle)
	if setRes.Status != testSucceeded || len(srv.setRequests) != 1 {
		t.Fatalf("atomic set failed: res=%+v count=%d", setRes, len(srv.setRequests))
	}
	sr := srv.setRequests[0]
	if len(sr.GetDelete()) != 1 || len(sr.GetReplace()) != 1 || len(sr.GetUpdate()) != 1 {
		t.Fatalf("expected 1 delete, 1 replace, 1 update in single SetRequest, got %+v", sr)
	}

	// 5. Rollback replace in a single RPC (sealed inside envelope).
	rbBundle := bundle
	rbBundle.GNMIOperations = []gnmiOperation{
		{Op: "replace", Path: "/interfaces/interface[name=Ethernet1]/config", ValueJSON: json.RawMessage(`{"name":"Ethernet1","mtu":1500}`)},
	}
	rbRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-rb-1", Operation: "gnmi_set", DeviceUID: "dev-192-0-2-10",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "mtls",
		GNMIServerName: "edge-01.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
	}, rbBundle)
	if rbRes.Status != testSucceeded || len(srv.setRequests) != 2 {
		t.Fatalf("rollback replace failed: %+v", rbRes)
	}

	// 6. Set rejects non-JSON_IETF encodings (json, ascii).
	for _, enc := range []string{"json", "ascii"} {
		badSet := runGNMICmd(t, cfg, key, commandRequest{
			ReturnID: "ret-set-bad-" + enc, Operation: "gnmi_set", DeviceUID: "dev-192-0-2-10",
			Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "mtls",
			GNMIServerName: "edge-01.example.net", GNMIOrigin: "openconfig", GNMIEncoding: enc,
		}, rbBundle)
		if badSet.Status != testFailed || !strings.Contains(badSet.Error, errInvalidGNMIEnc.Error()) {
			t.Fatalf("expected gnmi_set to reject encoding %q, got %+v", enc, badSet)
		}
	}
}

func checkGNMICapabilities(t *testing.T, capsRes executionResult) {
	t.Helper()
	if capsRes.Status != testSucceeded {
		t.Fatalf("capabilities failed: %+v", capsRes)
	}
	if capsRes.TransportUsed != transportGNMI || capsRes.ConfigFormat != "yang_json_ietf" {
		t.Fatalf("unexpected metadata: transport=%q format=%q", capsRes.TransportUsed, capsRes.ConfigFormat)
	}
	if capsRes.GNMIVersion != "0.10.0" || len(capsRes.YANGModels) != 2 || len(capsRes.SupportedEncodings) != 3 {
		t.Fatalf("unexpected capabilities: %+v", capsRes)
	}
	if capsRes.Body != capsRes.CapabilitiesJSON {
		t.Fatalf("expected Body to match CapabilitiesJSON")
	}
	var capsPayload gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(capsRes.CapabilitiesJSON), &capsPayload); err != nil {
		t.Fatalf("unmarshal capabilities payload: %v", err)
	}
	if !capsPayload.ReadVerified || len(capsPayload.VerifiedPaths) != 1 || capsPayload.VerifiedPaths[0] != "/" {
		t.Fatalf("expected read_verified=true for /, got %+v", capsPayload)
	}

	// Verify chunked record-relay:v1 framing carries transport_used/config_format/yang_models.
	sp := newSpool(1, nil)
	if err := enqueueChunkedForTest(sp, capsRes, 64); err != nil {
		t.Fatalf("enqueueChunkedForTest: %v", err)
	}
	frames, _ := sp.after(0)
	if len(frames) == 0 {
		t.Fatalf("expected relay frames")
	}
	var chunk relayChunk
	if err := json.Unmarshal(frames[0].GetPayload(), &chunk); err != nil {
		t.Fatalf("unmarshal relay chunk: %v", err)
	}
	if chunk.TransportUsed != transportGNMI || chunk.ConfigFormat != "yang_json_ietf" || len(chunk.YANGModels) != 2 {
		t.Fatalf("relay chunk missing gNMI fields: %+v", chunk)
	}
	if _, err := base64.StdEncoding.DecodeString(chunk.DataB64); err != nil {
		t.Fatalf("invalid base64 data: %v", err)
	}
}

func checkGNMIConfigSnapshot(t *testing.T, getCfg executionResult, srv *fakeGNMIServer) {
	t.Helper()
	if getCfg.Status != testSucceeded {
		t.Fatalf("get config failed: %+v", getCfg)
	}
	var env gnmiConfigSnapshotEnvelope
	if err := json.Unmarshal([]byte(getCfg.Body), &env); err != nil {
		t.Fatalf("unmarshal snapshot envelope: %v (body=%s)", err, getCfg.Body)
	}
	wantVerbatim := `{"openconfig-interfaces:config":{"name":"Ethernet1/1","mtu":9216}}`
	if env.Schema != gnmiSnapshotEnvelopeSchema || env.Encoding != "JSON_IETF" || env.DataType != "CONFIG" {
		t.Fatalf("unexpected envelope header: %+v", env)
	}
	if len(env.Updates) != 1 {
		t.Fatalf("expected 1 update, got %+v", env.Updates)
	}
	upd := env.Updates[0]
	if upd.Origin != testOpenConfigOrigin || upd.Path != `/interfaces/interface[name=Ethernet1\/1]/config` || upd.ValJSONIETF != wantVerbatim {
		t.Fatalf("unexpected update entry: %+v", upd)
	}
	wantScope := gnmiScopePath{Origin: "openconfig", Path: `/interfaces/interface[name=Ethernet1\/1]/config`}
	if len(getCfg.ScopePaths) != 1 || getCfg.ScopePaths[0] != wantScope {
		t.Fatalf("unexpected scope_paths: %+v", getCfg.ScopePaths)
	}
	if srv.lastGetReq.GetType() != gnmi.GetRequest_CONFIG || srv.lastGetReq.GetEncoding() != gnmi.Encoding_JSON_IETF {
		t.Fatalf("unexpected GetRequest type/encoding: %+v", srv.lastGetReq)
	}
	if got := srv.lastGetReq.GetPath()[0].GetElem()[1].GetKey()["name"]; got != "Ethernet1/1" {
		t.Fatalf("escaped key mismatch: got %q", got)
	}

	// Verify chunked record-relay:v1 framing carries scope_paths for Get snapshots.
	getSpool := newSpool(1, nil)
	if err := enqueueChunkedForTest(getSpool, getCfg, 64); err != nil {
		t.Fatalf("enqueueChunkedForTest getCfg: %v", err)
	}
	getFrames, _ := getSpool.after(0)
	var getChunk relayChunk
	if err := json.Unmarshal(getFrames[0].GetPayload(), &getChunk); err != nil {
		t.Fatalf("unmarshal get relay chunk: %v", err)
	}
	if len(getChunk.ScopePaths) != 1 || getChunk.ScopePaths[0] != wantScope {
		t.Fatalf("relay chunk missing scope_paths: %+v", getChunk.ScopePaths)
	}
}

func TestGNMITLSMultiUpdateEnvelopeRejectionAndRedaction(t *testing.T) {
	certs := generateSyntheticCerts(t, "edge-02.example.net")
	srv := &fakeGNMIServer{
		getResponses: map[string]*gnmi.TypedValue{
			"openconfig:/interfaces/interface[name=Ethernet1]/config/mtu": {Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: []byte(`9216`)}},
			"openconfig:/interfaces/interface[name=Ethernet2]/config/mtu": {Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: []byte(`9216`)}},
		},
	}
	host, port := startFakeGNMIServer(t, srv, &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{certs.serverCert},
	})
	cfg, key := testConfigWithKey(t)

	// Server-verified TLS (without client cert) + multi-update snapshot preserves distinct paths with identical values.
	res := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-tls-multi", Operation: "gnmi_get", DeviceUID: "dev-192-0-2-20",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-02.example.net", GNMIOrigin: "openconfig",
		GNMIEncoding: "json_ietf",
		GNMIPaths: []string{
			"/interfaces/interface[name=Ethernet1]/config/mtu",
			"/interfaces/interface[name=Ethernet2]/config/mtu",
		},
	}, secretBundle{CACertPEM: string(certs.caPEM)})
	if res.Status != testSucceeded {
		t.Fatalf("tls multi-update failed: %+v", res)
	}
	var env gnmiConfigSnapshotEnvelope
	if err := json.Unmarshal([]byte(res.Body), &env); err != nil {
		t.Fatalf("unmarshal multi-update envelope: %v", err)
	}
	if len(env.Updates) != 2 {
		t.Fatalf("expected 2 updates in envelope, got %+v", env)
	}
	u0, u1 := env.Updates[0], env.Updates[1]
	if u0.Path != "/interfaces/interface[name=Ethernet1]/config/mtu" || u1.Path != "/interfaces/interface[name=Ethernet2]/config/mtu" {
		t.Fatalf("distinct paths lost in envelope: %+v %+v", u0, u1)
	}
	if u0.ValJSONIETF != "9216" || u1.ValJSONIETF != "9216" {
		t.Fatalf("unexpected verbatim values: %s / %s", u0.ValJSONIETF, u1.ValJSONIETF)
	}

	// Forbidden plaintext/unverified TLS modes are rejected before dialing.
	for _, badMode := range []string{"insecure", "tls_insecure_skip_verify"} {
		badRes := runGNMICmd(t, cfg, key, commandRequest{
			ReturnID: "ret-bad-tls-" + badMode, Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-20",
			Host: host, Port: port, Transport: "gnmi", GNMITLSMode: badMode,
		}, secretBundle{CACertPEM: string(certs.caPEM)})
		if badRes.Status != testFailed || !strings.Contains(badRes.Error, errInvalidGNMITLS.Error()) {
			t.Fatalf("expected %q TLS mode to be rejected, got %+v", badMode, badRes)
		}
	}

	// Secret redaction in errors when server echoes password/username/client_key/secret_var over verified TLS.
	secretPass := t.Name() + "-gnmi-pw"
	secretUser := t.Name() + "-gnmi-user"
	secretKey := "-----BEGIN " + "EC PRIVATE KEY-----\n" + t.Name() + "-key\n-----END " + "EC PRIVATE KEY-----"
	secretVar := t.Name() + "-var"
	srv.forceErrMsg = "rejected user=" + secretUser + " pass=" + secretPass + " key=" + secretKey + " var=" + secretVar
	errRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-redact-1", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-20",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-02.example.net",
	}, secretBundle{
		Username:        secretUser,
		Password:        secretPass,
		ClientKeyPEM:    secretKey,
		CACertPEM:       string(certs.caPEM),
		SecretVariables: map[string]string{"md5": secretVar},
	})
	if errRes.Status != testFailed {
		t.Fatalf("expected failure, got %+v", errRes)
	}
	for _, s := range []string{secretPass, secretUser, secretKey, secretVar} {
		if strings.Contains(errRes.Error, s) || strings.Contains(errRes.TraceRedacted, s) {
			t.Fatalf("secret leaked in error/trace: %q / %q", errRes.Error, errRes.TraceRedacted)
		}
	}
}

func TestGNMIPlaintextRejectionAndPathValidation(t *testing.T) {
	cfg, key := testConfigWithKey(t)
	exec := newExecutor(nil)

	for _, tc := range []struct {
		name string
		req  commandRequest
	}{
		{"client_cert_pem", commandRequest{ReturnID: "r1", Operation: "gnmi_capabilities", Host: "192.0.2.1", ClientCertPEM: "PEM"}},
		{"client_key_pem", commandRequest{ReturnID: "r2", Operation: "gnmi_capabilities", Host: "192.0.2.1", ClientKeyPEM: "PEM"}},
		{"ca_cert_pem", commandRequest{ReturnID: "r3", Operation: "gnmi_capabilities", Host: "192.0.2.1", CACertPEM: "PEM"}},
		{"gnmi_operations", commandRequest{
			ReturnID: "r4", Operation: "gnmi_set", Host: "192.0.2.1",
			GNMIOperations: []gnmiOperation{{Op: "update", Path: "/system/config/hostname", ValueJSON: json.RawMessage(`"edge.example.net"`)}},
		}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			payload, _ := json.Marshal(tc.req)
			res := exec.runReturn(context.Background(), tc.req.ReturnID, payload, cfg, nil)
			if res.Status != testFailed || res.Error != "plaintext_secrets_rejected" {
				t.Fatalf("expected plaintext_secrets_rejected, got %+v", res)
			}
		})
	}

	// Default port for gNMI is 9339 and for Telnet is 23.
	req := commandRequest{ReturnID: "r-port", Operation: "gnmi_capabilities", Host: "192.0.2.10"}
	if reason := req.validateAndSetDefaults(); reason != "" {
		t.Fatalf("unexpected validation error: %s", reason)
	}
	if req.Transport != transportGNMI || req.Port != 9339 {
		t.Fatalf("expected gnmi:9339 defaults, got %s:%d", req.Transport, req.Port)
	}

	telnetReq := commandRequest{ReturnID: "r-telnet", Operation: "backup", Host: "192.0.2.11", Transport: "telnet", VendorSyntax: "cisco_ios"}
	if reason := telnetReq.validateAndSetDefaults(); reason != "" {
		t.Fatalf("unexpected telnet validation error: %s", reason)
	}
	if telnetReq.Transport != "telnet" || telnetReq.Port != 23 {
		t.Fatalf("expected telnet:23 defaults, got %s:%d", telnetReq.Transport, telnetReq.Port)
	}

	// Path escaping and injection rejection.
	badPaths := []string{
		"",
		"system/config",
		"/system/config/",
		"//system/config",
		"/interfaces/interface[name=Ethernet1",
		"/interfaces/interface[name=Ethernet1]]",
		"/interfaces/interface[name=eth\n0]",
		"/interfaces/interface[name=eth\x000]",
		"/interfaces/interface[=val]",
		"/interfaces/interface[name=a][name=b]",
		"/interfaces//interface",
	}
	for _, bad := range badPaths {
		if _, err := parseGNMIPath("openconfig", bad); err == nil {
			t.Fatalf("expected parseGNMIPath to reject %q", bad)
		}
	}
	rootPath, err := parseGNMIPath("openconfig", "/")
	if err != nil || len(rootPath.GetElem()) != 0 {
		t.Fatalf("expected explicit root '/' to parse, got %+v err=%v", rootPath, err)
	}

	// Valid escaped selector round-trips cleanly.
	p, err := parseGNMIPath("openconfig", `/interfaces/interface[name=Gig\[0\/1\]=foo\\bar]/config`)
	if err != nil {
		t.Fatalf("valid escaped path rejected: %v", err)
	}
	if got := p.GetElem()[1].GetKey()["name"]; got != `Gig[0/1]=foo\bar` {
		t.Fatalf("unescaped key mismatch: got %q", got)
	}

	// Verify missing mTLS client cert fails cleanly through sealed envelope.
	mtlsErr := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "r-mtls-missing", Operation: "gnmi_capabilities", Host: "192.0.2.10", GNMITLSMode: "mtls",
	}, secretBundle{})
	if mtlsErr.Status != testFailed || mtlsErr.Error != errMissingClientCert.Error() {
		t.Fatalf("expected missing_gnmi_client_cert, got %+v", mtlsErr)
	}
}

func TestTelnetSessionBackupOverLoopback(t *testing.T) {
	lis, err := (&net.ListenConfig{}).Listen(t.Context(), "tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen telnet: %v", err)
	}
	t.Cleanup(func() { _ = lis.Close() })

	go func() {
		conn, err := lis.Accept()
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
		// Send IAC WILL ECHO + login prompt.
		_, _ = conn.Write([]byte{telnetIAC, telnetWILL, 1})
		_, _ = conn.Write([]byte("\r\nUsername: "))
		buf := make([]byte, 256)
		// Drain IAC negotiation + username line.
		var acc string
		for !strings.Contains(acc, "netops") {
			n, rerr := conn.Read(buf)
			if rerr != nil {
				return
			}
			acc += string(buf[:n])
		}
		_, _ = conn.Write([]byte("Password: "))
		acc = ""
		for !strings.Contains(acc, t.Name()+"-telnet-pw") {
			n, rerr := conn.Read(buf)
			if rerr != nil {
				return
			}
			acc += string(buf[:n])
		}
		_, _ = conn.Write([]byte("\r\nedge01# "))
		// Read show running-config command.
		acc = ""
		for !strings.Contains(acc, "\n") && !strings.Contains(acc, "\r") {
			n, rerr := conn.Read(buf)
			if rerr != nil {
				return
			}
			acc += string(buf[:n])
		}
		_, _ = conn.Write([]byte("show running-config\r\nhostname edge01.example.net\r\n!\r\nedge01# "))
	}()

	host, portStr, _ := net.SplitHostPort(lis.Addr().String())
	port, _ := strconv.Atoi(portStr)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	sc, err := dialTelnet(ctx, commandRequest{Host: host, Port: port, Transport: "telnet"}, resolvedSecrets{
		Username: "netops",
		Password: t.Name() + "-telnet-pw",
	})
	if err != nil {
		t.Fatalf("dialTelnet failed: %v", err)
	}
	defer func() { _ = sc.Close() }()

	if _, err := sc.Write([]byte("show running-config\r\n")); err != nil {
		t.Fatalf("write cmd: %v", err)
	}
	var got strings.Builder
	buf := make([]byte, 512)
	for !strings.Contains(got.String(), "hostname edge01.example.net") {
		n, err := sc.Read(buf)
		if n > 0 {
			got.Write(buf[:n])
		}
		if err != nil {
			break
		}
	}
	if !strings.Contains(got.String(), "hostname edge01.example.net") {
		t.Fatalf("unexpected telnet response: %q", got.String())
	}
}

func TestGNMITypedValueDecodingAmbiguousSetAndSplitTelnetIAC(t *testing.T) {
	// Scalar TypedValues decode to real JSON scalars (never Go oneof wrapper structs),
	// and unsupported variants are rejected.
	resp := &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{
			Update: []*gnmi.Update{
				{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "system"}, {Name: "config"}, {Name: "hostname"}}},
					Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_StringVal{StringVal: "edge01.example.net"}},
				},
				{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "interfaces"}, {Name: "interface", Key: map[string]string{"name": "Eth1"}}, {Name: "config"}, {Name: "enabled"}}},
					Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_BoolVal{BoolVal: true}},
				},
			},
		}},
	}
	body, err := extractGNMIGetBody(resp, "json_ietf", "CONFIG", nil)
	if err != nil {
		t.Fatalf("extractGNMIGetBody scalars: %v", err)
	}
	var env gnmiConfigSnapshotEnvelope
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		t.Fatalf("unmarshal scalar envelope: %v", err)
	}
	if env.Updates[0].ValJSONIETF != `"edge01.example.net"` || env.Updates[1].ValJSONIETF != `true` {
		t.Fatalf("expected real JSON scalars, got %+v", env.Updates)
	}

	unsupported := &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{
			Update: []*gnmi.Update{{
				Path: &gnmi.Path{Elem: []*gnmi.PathElem{{Name: "system"}}},
				Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_ProtoBytes{ProtoBytes: []byte{1, 2}}},
			}},
		}},
	}
	if _, err := extractGNMIGetBody(unsupported, "json_ietf", "CONFIG", nil); err == nil {
		t.Fatalf("expected ProtoBytes to be rejected in JSON_IETF Get")
	}
	if _, err := extractGNMIGetBody(unsupported, "ascii", "CONFIG", nil); err == nil {
		t.Fatalf("expected ProtoBytes to be rejected in ASCII Get")
	}

	// Ambiguous vs pre-commit gRPC Set errors are classified distinctly.
	if !isAmbiguousSetError(status.Error(codes.Unavailable, "transport closed")) {
		t.Fatalf("expected Unavailable Set error to be ambiguous")
	}
	if isAmbiguousSetError(status.Error(codes.PermissionDenied, "denied")) {
		t.Fatalf("expected PermissionDenied Set error to be non-ambiguous")
	}

	// Stateful Telnet IAC parser handles commands split across TCP reads and escapes raw 0xff writes.
	c1, c2 := net.Pipe()
	t.Cleanup(func() { _ = c1.Close(); _ = c2.Close() })
	tc := newTelnetConn(context.Background(), c1)
	var peerGot []byte
	done := make(chan struct{})
	go func() {
		defer close(done)
		buf := make([]byte, 64)
		for len(peerGot) < 6 {
			n, rerr := c2.Read(buf)
			if n > 0 {
				peerGot = append(peerGot, buf[:n]...)
			}
			if rerr != nil {
				return
			}
		}
	}()
	// Feed split IAC DO 1 + split IAC SB 24 1 IAC SE + clean text "ok".
	out := append([]byte{}, tc.stripIAC([]byte{telnetIAC, telnetDO})...)
	out = append(out, tc.stripIAC([]byte{1, telnetIAC, telnetSB, 24})...)
	out = append(out, tc.stripIAC([]byte{1, telnetIAC})...)
	out = append(out, tc.stripIAC([]byte{telnetSE, 'o', 'k'})...)
	if string(out) != "ok" {
		t.Fatalf("split IAC leaked bytes into stream: %q", out)
	}
	// Write a raw 0xff byte and confirm wire doubling (0xff 0xff).
	if n, err := tc.Write([]byte{'a', telnetIAC, 'b'}); err != nil || n != 3 {
		t.Fatalf("Write raw 0xff failed: n=%d err=%v", n, err)
	}
	<-done
	wantWire := []byte{telnetIAC, telnetWONT, 1, 'a', telnetIAC, telnetIAC, 'b'}
	if string(peerGot) != string(wantWire) {
		t.Fatalf("wire bytes mismatch: got %x want %x", peerGot, wantWire)
	}
}

func TestGNMIDecimalPrecisionAmbiguousPrefixRedactionAndLargeCapabilitiesChunking(t *testing.T) {
	// 1. Decimal64 and FloatVal (top-level and inside LeaflistVal) convert without float64 rounding.
	decResp := &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{
			Update: []*gnmi.Update{
				{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "system"}, {Name: "config"}, {Name: "metric"}}},
					Val: &gnmi.TypedValue{Value: &gnmi.TypedValue_DecimalVal{
						DecimalVal: &gnmi.Decimal64{Digits: 9007199254740993, Precision: 1}, //nolint:staticcheck // Exercise legacy wire Decimal64.
					}},
				},
				{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "system"}, {Name: "config"}, {Name: "weights"}}},
					Val: &gnmi.TypedValue{Value: &gnmi.TypedValue_LeaflistVal{LeaflistVal: &gnmi.ScalarArray{Element: []*gnmi.TypedValue{
						{Value: &gnmi.TypedValue_DecimalVal{DecimalVal: &gnmi.Decimal64{Digits: -9007199254740993, Precision: 2}}}, //nolint:staticcheck // Exercise legacy wire DecimalVal.
						{Value: &gnmi.TypedValue_DecimalVal{DecimalVal: &gnmi.Decimal64{Digits: 5, Precision: 3}}},                 //nolint:staticcheck // Exercise legacy wire DecimalVal.
					}}}},
				},
				{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "system"}, {Name: "config"}, {Name: "ratio"}}},
					Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_FloatVal{FloatVal: 1.5}}, //nolint:staticcheck // Exercise legacy wire FloatVal.
				},
			},
		}},
	}
	decBody, err := extractGNMIGetBody(decResp, "json_ietf", "CONFIG", nil)
	if err != nil {
		t.Fatalf("extractGNMIGetBody decimal: %v", err)
	}
	var decEnv gnmiConfigSnapshotEnvelope
	if err := json.Unmarshal([]byte(decBody), &decEnv); err != nil {
		t.Fatalf("unmarshal decimal envelope: %v", err)
	}
	if decEnv.Updates[0].ValJSONIETF != `900719925474099.3` {
		t.Fatalf("decimal precision lost: got %s", decEnv.Updates[0].ValJSONIETF)
	}
	if decEnv.Updates[1].ValJSONIETF != `[-90071992547409.93,0.005]` {
		t.Fatalf("leaflist decimal precision lost: got %s", decEnv.Updates[1].ValJSONIETF)
	}
	if decEnv.Updates[2].ValJSONIETF != `1.5` {
		t.Fatalf("float value mismatch: got %s", decEnv.Updates[2].ValJSONIETF)
	}

	// 2. Redacting a credential equal to "set" must not corrupt the "ambiguous_set_outcome: " prefix.
	certs := generateSyntheticCerts(t, "edge-04.example.net")
	srv := &fakeGNMIServer{
		setErr: status.Error(codes.Unavailable, "transport closed for user set"),
	}
	host, port := startFakeGNMIServer(t, srv, &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{certs.serverCert},
	})
	cfg, key := testConfigWithKey(t)
	res := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-ambig-redact", Operation: "gnmi_set", DeviceUID: "dev-192-0-2-40",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-04.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
	}, secretBundle{
		Username:  "set",
		Password:  t.Name() + "-pw",
		CACertPEM: string(certs.caPEM),
		GNMIOperations: []gnmiOperation{
			{Op: "update", Path: "/system/config/hostname", ValueJSON: json.RawMessage(`"edge-04.example.net"`)},
		},
	})
	if res.Status != testFailed || !strings.HasPrefix(res.Error, "ambiguous_set_outcome: ") {
		t.Fatalf("expected intact ambiguous_set_outcome prefix, got %+v", res)
	}
	if strings.Contains(strings.TrimPrefix(res.Error, "ambiguous_set_outcome: "), "user set") {
		t.Fatalf("expected username credential redacted from detail, got %q", res.Error)
	}

	// 3. Large YANG model inventory in capabilities response chunks cleanly without exceeding 256 KiB header budget.
	bigModels := make([]yangModelInfo, 0, 2500)
	for i := range 2500 {
		bigModels = append(bigModels, yangModelInfo{
			Name:         fmt.Sprintf("openconfig-synthetic-model-%04d", i),
			Organization: "OpenConfig Working Group Synthetic Organization Name",
			Version:      "2026-01-01",
		})
	}
	bigCapsBody, err := json.Marshal(gnmiCapabilitiesPayload{
		SupportedModels:    bigModels,
		SupportedEncodings: []string{"JSON_IETF"},
		GNMIVersion:        "0.10.0",
		ReadVerified:       true,
	})
	if err != nil {
		t.Fatalf("marshal big caps: %v", err)
	}
	sp := newSpool(1, nil)
	bigRes := executionResult{
		ReturnID:           "ret-big-caps",
		Operation:          operationGNMICapabilities,
		DeviceUID:          "dev-192-0-2-40",
		ConfigKind:         "scoped_gnmi",
		VendorSyntax:       "arista_eos",
		Status:             testSucceeded,
		TransportUsed:      transportGNMI,
		ConfigFormat:       "yang_json_ietf",
		GNMIVersion:        "0.10.0",
		YANGModels:         bigModels,
		SupportedEncodings: []string{"JSON_IETF"},
		CapabilitiesJSON:   string(bigCapsBody),
		Body:               string(bigCapsBody),
	}
	payloads, err := sp.buildChunkPayloads(bigRes, bigRes.Body, sp.sha256HexString(bigRes.Body), "", defaultRawChunkBytes)
	if err != nil {
		t.Fatalf("large capabilities chunking failed: %v", err)
	}
	if len(payloads) < 2 {
		t.Fatalf("expected multiple chunks for large capabilities body, got %d", len(payloads))
	}
	for i, p := range payloads {
		if len(p) > addon.MaxAddonRecordPayloadBytes {
			t.Fatalf("chunk %d exceeded max payload bytes: %d", i, len(p))
		}
		if strings.Contains(string(p), `"capabilities_json"`) {
			t.Fatalf("chunk %d duplicated capabilities_json in header", i)
		}
	}
}

func TestGNMIReadVerificationCoverageAndExplicitEmptyOrigin(t *testing.T) {
	certs := generateSyntheticCerts(t, "edge-05.example.net")
	srv := &fakeGNMIServer{}
	host, port := startFakeGNMIServer(t, srv, &tls.Config{
		MinVersion:   tls.VersionTLS12,
		Certificates: []tls.Certificate{certs.serverCert},
	})
	cfg, key := testConfigWithKey(t)
	bundle := secretBundle{CACertPEM: string(certs.caPEM)}

	// 1. Empty GetResponse must not verify read eligibility or succeed extractGNMIGetBody.
	srv.getOverride = func(_ *gnmi.GetRequest) (*gnmi.GetResponse, error) {
		return &gnmi.GetResponse{}, nil
	}
	emptyCapsRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-empty-verify", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIPaths: []string{"/interfaces"},
	}, bundle)
	if emptyCapsRes.Status != testSucceeded {
		t.Fatalf("capabilities rpc failed unexpectedly: %+v", emptyCapsRes)
	}
	var emptyPayload gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(emptyCapsRes.CapabilitiesJSON), &emptyPayload); err != nil {
		t.Fatalf("unmarshal empty caps: %v", err)
	}
	if emptyPayload.ReadVerified || len(emptyPayload.VerifiedPaths) != 0 {
		t.Fatalf("expected empty GetResponse to leave read_verified=false, got %+v", emptyPayload)
	}

	// 2. Partial GetResponse covering only one of two requested subtrees must not verify read eligibility.
	srv.getOverride = func(_ *gnmi.GetRequest) (*gnmi.GetResponse, error) {
		return &gnmi.GetResponse{
			Notification: []*gnmi.Notification{{
				Update: []*gnmi.Update{{
					Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "interfaces"}}},
					Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: []byte(`{"interface":[]}`)}},
				}},
			}},
		}, nil
	}
	partialCapsRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-partial-verify", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIPaths: []string{"/interfaces", "/system"},
	}, bundle)
	var partialPayload gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(partialCapsRes.CapabilitiesJSON), &partialPayload); err != nil {
		t.Fatalf("unmarshal partial caps: %v", err)
	}
	if partialPayload.ReadVerified || len(partialPayload.VerifiedPaths) != 0 {
		t.Fatalf("expected partial GetResponse to leave read_verified=false, got %+v", partialPayload)
	}

	// 3. Explicit empty origin ("") is preserved on Get and Set instead of defaulting to req.GNMIOrigin.
	srv.getOverride = nil
	emptyOrigin := ""
	getEmptyOrigin := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-empty-origin-get", Operation: "gnmi_get", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIScopePaths: []gnmiScopePathInput{
			{Origin: &emptyOrigin, Path: "/system/config/hostname"},
			{Path: "/interfaces/interface[name=Ethernet1]/config"},
		},
	}, bundle)
	if getEmptyOrigin.Status != testSucceeded {
		t.Fatalf("get with explicit empty origin failed: %+v", getEmptyOrigin)
	}
	if got := srv.lastGetReq.GetPath()[0].GetOrigin(); got != "" {
		t.Fatalf("expected explicit empty origin on Get path 0, got %q", got)
	}
	if got := srv.lastGetReq.GetPath()[1].GetOrigin(); got != testOpenConfigOrigin {
		t.Fatalf("expected omitted origin on Get path 1 to inherit openconfig, got %q", got)
	}

	setBundle := bundle
	setBundle.GNMIOperations = []gnmiOperation{
		{Op: "update", Origin: &emptyOrigin, Path: "/system/config/hostname", ValueJSON: json.RawMessage(`"edge-05.example.net"`)},
		{Op: "update", Path: "/interfaces/interface[name=Ethernet1]/config/mtu", ValueJSON: json.RawMessage(`9216`)},
	}
	setEmptyOrigin := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-empty-origin-set", Operation: "gnmi_set", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
	}, setBundle)
	if setEmptyOrigin.Status != testSucceeded {
		t.Fatalf("set with explicit empty origin failed: %+v", setEmptyOrigin)
	}
	sr := srv.setRequests[len(srv.setRequests)-1]
	if got := sr.GetUpdate()[0].GetPath().GetOrigin(); got != "" {
		t.Fatalf("expected explicit empty origin on Set op 0, got %q", got)
	}
	if got := sr.GetUpdate()[1].GetPath().GetOrigin(); got != testOpenConfigOrigin {
		t.Fatalf("expected omitted origin on Set op 1 to inherit openconfig, got %q", got)
	}

	// 4. Nil TypedValue and conflicting prefix/path origins are rejected by extractGNMIGetBody.
	nilValResp := &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{
			Update: []*gnmi.Update{{Path: &gnmi.Path{Origin: "openconfig", Elem: []*gnmi.PathElem{{Name: "system"}}}}},
		}},
	}
	if _, err := extractGNMIGetBody(nilValResp, "json_ietf", "CONFIG", nil); err == nil {
		t.Fatalf("expected nil TypedValue to be rejected")
	}
	conflictOriginResp := &gnmi.GetResponse{
		Notification: []*gnmi.Notification{{
			Prefix: &gnmi.Path{Origin: "openconfig"},
			Update: []*gnmi.Update{{
				Path: &gnmi.Path{Origin: "vendor-x", Elem: []*gnmi.PathElem{{Name: "system"}}},
				Val:  &gnmi.TypedValue{Value: &gnmi.TypedValue_JsonIetfVal{JsonIetfVal: []byte(`{}`)}},
			}},
		}},
	}
	if _, err := extractGNMIGetBody(conflictOriginResp, "json_ietf", "CONFIG", nil); err == nil {
		t.Fatalf("expected conflicting prefix/update origins to be rejected")
	}

	// 5. Ancestor root "/" update only covers subtrees actually present in its JSON payload.
	srv.getOverride = func(_ *gnmi.GetRequest) (*gnmi.GetResponse, error) {
		return &gnmi.GetResponse{
			Notification: []*gnmi.Notification{{
				Update: []*gnmi.Update{{
					Path: &gnmi.Path{Origin: "openconfig"},
					Val: &gnmi.TypedValue{
						Value: &gnmi.TypedValue_JsonIetfVal{
							JsonIetfVal: []byte(`{"openconfig-interfaces:interfaces":{"interface":[{"name":"Ethernet1","config":{"mtu":9216}}]}}`),
						},
					},
				}},
			}},
		}, nil
	}
	rootPartialRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-root-partial-verify", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIPaths: []string{"/interfaces", "/system"},
	}, bundle)
	var rootPartial gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(rootPartialRes.CapabilitiesJSON), &rootPartial); err != nil {
		t.Fatalf("unmarshal root partial caps: %v", err)
	}
	if rootPartial.ReadVerified || len(rootPartial.VerifiedPaths) != 0 {
		t.Fatalf("expected root update missing /system to leave read_verified=false, got %+v", rootPartial)
	}
	if !strings.Contains(rootPartial.ReadVerifyError, "/system") {
		t.Fatalf("expected /system in read_verify_error, got %q", rootPartial.ReadVerifyError)
	}

	rootKeyedRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-root-keyed-verify", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIPaths: []string{"/interfaces/interface[name=Ethernet1]/config"},
	}, bundle)
	var rootKeyed gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(rootKeyedRes.CapabilitiesJSON), &rootKeyed); err != nil {
		t.Fatalf("unmarshal root keyed caps: %v", err)
	}
	if !rootKeyed.ReadVerified || len(rootKeyed.VerifiedPaths) != 1 || rootKeyed.VerifiedPaths[0] != "/interfaces/interface[name=Ethernet1]/config" {
		t.Fatalf("expected root update containing Ethernet1/config to verify, got %+v", rootKeyed)
	}

	rootMissingKeyRes := runGNMICmd(t, cfg, key, commandRequest{
		ReturnID: "ret-root-missing-key-verify", Operation: "gnmi_capabilities", DeviceUID: "dev-192-0-2-50",
		Host: host, Port: port, Transport: "gnmi", GNMITLSMode: "tls",
		GNMIServerName: "edge-05.example.net", GNMIOrigin: "openconfig", GNMIEncoding: "json_ietf",
		GNMIPaths: []string{"/interfaces/interface[name=Ethernet2]/config"},
	}, bundle)
	var rootMissingKey gnmiCapabilitiesPayload
	if err := json.Unmarshal([]byte(rootMissingKeyRes.CapabilitiesJSON), &rootMissingKey); err != nil {
		t.Fatalf("unmarshal root missing key caps: %v", err)
	}
	if rootMissingKey.ReadVerified {
		t.Fatalf("expected missing keyed list item Ethernet2 to fail read verify, got %+v", rootMissingKey)
	}
}
