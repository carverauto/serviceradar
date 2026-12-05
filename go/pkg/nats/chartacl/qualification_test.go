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

package chartacl

import (
	"bytes"
	"context"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/json"
	"fmt"
	"math/big"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"syscall"
	"testing"
	"time"

	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/nats-io/nkeys"
)

const shippedNATSVersion = "2.14.0"

func TestShippedNATSRouteAndLeafHybridQualification(t *testing.T) {
	brokerBinary := runfile(t, natsServerBinaryEnv)

	t.Run("mixed rolling route upgrade with JetStream quorum and delivery", func(t *testing.T) {
		pki := newTestPKI(t)
		otherPKI := newTestPKI(t)

		compatChart := renderChart(t, pki, map[string]any{
			"replicas":              3,
			"requireHybridRouteKex": false,
		})
		strictChart := renderChart(t, pki, map[string]any{
			"replicas": 3,
		})

		type replicaSpec struct {
			name        string
			clientPort  int
			httpPort    int
			clusterPort int
			storeDir    string
			confPath    string
		}

		specs := make([]replicaSpec, 3)
		for i := range specs {
			dir := t.TempDir()
			specs[i] = replicaSpec{
				name:        fmt.Sprintf("serviceradar-nats-%d", i),
				clientPort:  reservePort(t),
				httpPort:    reservePort(t),
				clusterPort: reservePort(t),
				storeDir:    filepath.Join(dir, "jetstream"),
				confPath:    filepath.Join(dir, "nats-server.conf"),
			}
		}

		routesFor := func(self int) []string {
			routes := make([]string, 0, len(specs)-1)
			for i, s := range specs {
				if i != self {
					routes = append(routes, fmt.Sprintf("nats://%s:%d", loopbackAddress, s.clusterPort))
				}
			}
			return routes
		}

		writeReplica := func(i int, chartBody string) {
			conf := renderReplicaConfig(t, chartBody, pki, replicaRenderSpec{
				name:        specs[i].name,
				clientPort:  specs[i].clientPort,
				httpPort:    specs[i].httpPort,
				clusterPort: specs[i].clusterPort,
				storeDir:    specs[i].storeDir,
				routes:      routesFor(i),
			})
			writeFile(t, specs[i].confPath, []byte(conf), 0o600)
		}

		brokers := make([]*shippedBroker, 3)
		for i := range specs {
			writeReplica(i, compatChart.body)
			brokers[i] = startShippedBroker(t, brokerBinary, specs[i].confPath, specs[i].httpPort)
		}

		waitForRoutes(t, brokers)
		waitForJSCluster(t, brokers)

		clusterURLs := []string{
			fmt.Sprintf("tls://%s:%d", loopbackAddress, specs[0].clientPort),
			fmt.Sprintf("tls://%s:%d", loopbackAddress, specs[1].clientPort),
			fmt.Sprintf("tls://%s:%d", loopbackAddress, specs[2].clientPort),
		}

		adminConn := connectURLAs(t, pki, strings.Join(clusterURLs, ","), toolsSubject, nil)
		adminJS, err := jetstream.New(adminConn)
		if err != nil {
			t.Fatalf("new jetstream client: %v", err)
		}

		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		stream, err := adminJS.CreateStream(ctx, jetstream.StreamConfig{
			Name:     "QUAL_ROUTES",
			Subjects: []string{"qual.routes.>"},
			Replicas: 3,
			Storage:  jetstream.FileStorage,
		})
		cancel()
		if err != nil {
			for i, b := range brokers {
				t.Logf("broker %d logs:\n%s", i, b.logs.String())
			}
			t.Fatalf("create R3 stream: %v", err)
		}

		ctx, cancel = context.WithTimeout(t.Context(), 15*time.Second)
		consumer, err := stream.CreateOrUpdateConsumer(ctx, jetstream.ConsumerConfig{
			Durable:   "qual-routes-reader",
			AckPolicy: jetstream.AckExplicitPolicy,
		})
		cancel()
		if err != nil {
			t.Fatalf("create consumer: %v", err)
		}

		publishAndConsumeJS(t, adminJS, consumer, "qual.routes.0", "before-rollout")

		for i := range specs {
			brokers[i].stop()
			writeReplica(i, strictChart.body)
			brokers[i] = startShippedBroker(t, brokerBinary, specs[i].confPath, specs[i].httpPort)

			waitForRoutes(t, brokers)
			waitForJSCluster(t, brokers)

			stepConn := connectURLAs(t, pki, clusterURLs[i], toolsSubject, nil)
			stepJS, err := jetstream.New(stepConn)
			if err != nil {
				t.Fatalf("step %d jetstream client: %v", i, err)
			}
			publishAndConsumeJS(t, stepJS, consumer, fmt.Sprintf("qual.routes.%d", i+1), fmt.Sprintf("rollout-step-%d", i))
			stepConn.Close()
		}

		routeAddr := &net.TCPAddr{IP: net.ParseIP(loopbackAddress), Port: specs[0].clusterPort}
		trustedPeer, _ := pki.issue(t, pkix.Name{CommonName: "synthetic-route-peer"}, x509.ExtKeyUsageClientAuth)
		untrustedPeer, _ := otherPKI.issue(t, pkix.Name{CommonName: "untrusted-route-peer"}, x509.ExtKeyUsageClientAuth)

		assertStrictListener(t, routeAddr, false, pki.pool, trustedPeer, untrustedPeer)
		// Strict policy must hold on subsequent attempts after a failed handshake.
		if err := checkTopologyTLS(t, routeAddr, false, peerTLSConfig(trustedPeer, pki.pool, tls.CurveP256, tls.VersionTLS13)); err == nil {
			t.Fatal("strict route listener accepted classical peer after prior failure")
		}
		if err := checkTopologyTLS(t, routeAddr, false, peerTLSConfig(trustedPeer, pki.pool, tls.X25519MLKEM768, tls.VersionTLS13)); err != nil {
			t.Fatalf("strict route listener rejected trusted hybrid peer on retry: %v", err)
		}

		// Client listener remains classical-compatible while routes are strict.
		for _, version := range []uint16{tls.VersionTLS13, tls.VersionTLS12} {
			classicalClient := connectURLAs(t, pki, clusterURLs[0], toolsSubject, &tls.Config{
				MinVersion:       version,
				MaxVersion:       version,
				CurvePreferences: []tls.CurveID{tls.CurveP256},
			})
			if err := classicalClient.FlushTimeout(3 * time.Second); err != nil {
				t.Fatalf("classical client failed on %#x while routes are strict: %v", version, err)
			}
			classicalClient.Close()
		}
	})

	t.Run("strict leaf with callout identity, scoped JetStream delivery, cert rotation, and classical rejection", func(t *testing.T) {
		pki := newTestPKI(t)
		otherPKI := newTestPKI(t)
		issuer := newKey(t, nkeys.CreateAccount)
		authUser := newKey(t, nkeys.CreateUser)
		systemUser := newKey(t, nkeys.CreateUser)
		writeCalloutFragments(t, pki, publicKey(t, issuer), publicKey(t, authUser), publicKey(t, systemUser))

		hubChart := renderChart(t, pki, map[string]any{
			"replicas":                 1,
			"certificateAuthorization": map[string]any{"enabled": true},
			"leafnodes":                map[string]any{"enabled": true},
		})

		hubDir := t.TempDir()
		hubClientPort := reservePort(t)
		hubHTTPPort := reservePort(t)
		hubLeafPort := reservePort(t)
		hubConfPath := filepath.Join(hubDir, "hub.conf")
		writeFile(t, hubConfPath, []byte(renderReplicaConfig(t, hubChart.body, pki, replicaRenderSpec{
			name:       "serviceradar-hub-0",
			clientPort: hubClientPort,
			httpPort:   hubHTTPPort,
			leafPort:   hubLeafPort,
			storeDir:   filepath.Join(hubDir, "jetstream"),
		})), 0o600)

		startShippedBroker(t, brokerBinary, hubConfPath, hubHTTPPort)

		const leafSubject = "CN=edge-leaf-01,O=ServiceRadar"
		grants := append([]staticUser(nil), hubChart.staticUsers...)
		grants = append(grants, staticUser{
			User: leafSubject,
			Publish: staticBlock{
				Allow: []string{"edge.telemetry.>", "$JS.API.>", "$JS.ACK.>", "_INBOX.>"},
				Deny:  []string{"$SYS.>", "edge.forbidden.>"},
			},
			Subscribe: staticBlock{
				Allow: []string{"$JS.API.>", "$JS.ACK.>", "_INBOX.>"},
				Deny:  []string{"$SYS.>"},
			},
		})

		var authMu sync.Mutex
		var leafSerials []*big.Int
		hubClientURL := fmt.Sprintf("tls://%s:%d", loopbackAddress, hubClientPort)
		serveCalloutURL(t, hubClientURL, pki, authUser, issuer, grants, func(subject string, serial *big.Int) {
			if subject == subjectKey(leafSubject) && serial != nil {
				authMu.Lock()
				leafSerials = append(leafSerials, new(big.Int).Set(serial))
				authMu.Unlock()
			}
		})

		leafAddr := &net.TCPAddr{IP: net.ParseIP(loopbackAddress), Port: hubLeafPort}
		trustedProbe, _ := pki.issue(t, pkix.Name{CommonName: "synthetic-leaf-probe"}, x509.ExtKeyUsageClientAuth)
		untrustedProbe, _ := otherPKI.issue(t, pkix.Name{CommonName: "untrusted-leaf-probe"}, x509.ExtKeyUsageClientAuth)
		assertStrictListener(t, leafAddr, true, pki.pool, trustedProbe, untrustedProbe)

		hubAdmin := connectURLAs(t, pki, hubClientURL, toolsSubject, nil)
		hubJS, err := jetstream.New(hubAdmin)
		if err != nil {
			t.Fatalf("hub jetstream client: %v", err)
		}

		ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
		edgeStream, err := hubJS.CreateStream(ctx, jetstream.StreamConfig{
			Name:     "EDGE_TELEMETRY",
			Subjects: []string{"edge.telemetry.>"},
			Replicas: 1,
			Storage:  jetstream.FileStorage,
		})
		cancel()
		if err != nil {
			t.Fatalf("create edge stream: %v", err)
		}

		ctx, cancel = context.WithTimeout(t.Context(), 15*time.Second)
		edgeConsumer, err := edgeStream.CreateOrUpdateConsumer(ctx, jetstream.ConsumerConfig{
			Durable:   "edge-telemetry-reader",
			AckPolicy: jetstream.AckExplicitPolicy,
		})
		cancel()
		if err != nil {
			t.Fatalf("create edge consumer: %v", err)
		}

		forbiddenCh := make(chan string, 1)
		if _, err := hubAdmin.Subscribe("edge.forbidden.>", func(m *nats.Msg) {
			forbiddenCh <- string(m.Data)
		}); err != nil {
			t.Fatalf("subscribe forbidden subject: %v", err)
		}
		if err := hubAdmin.FlushTimeout(3 * time.Second); err != nil {
			t.Fatalf("flush hub subscriber: %v", err)
		}

		leafDir := t.TempDir()
		leafCertPath := filepath.Join(leafDir, "leaf.pem")
		leafKeyPath := filepath.Join(leafDir, "leaf-key.pem")
		serial1 := writeIssuedCert(t, pki, clientSubject(t, leafSubject), leafCertPath, leafKeyPath)

		leafClientPort := reservePort(t)
		leafHTTPPort := reservePort(t)
		leafConfPath := filepath.Join(leafDir, "nats-leaf.conf")
		writeManagedLeafConfig(t, leafConfPath, managedLeafSpec{
			serverName:   "nats-edge-01",
			clientPort:   leafClientPort,
			httpPort:     leafHTTPPort,
			storeDir:     filepath.Join(leafDir, "jetstream"),
			domain:       "edge_qual_01",
			upstreamURL:  fmt.Sprintf("tls://localhost:%d", hubLeafPort),
			localCert:    filepath.Join(pki.dir, "nats.pem"),
			localKey:     filepath.Join(pki.dir, "nats-key.pem"),
			localCA:      filepath.Join(pki.dir, "root.pem"),
			upstreamCert: leafCertPath,
			upstreamKey:  leafKeyPath,
			upstreamCA:   filepath.Join(pki.dir, "root.pem"),
			strict:       true,
		})

		leafBroker := startShippedBroker(t, brokerBinary, leafConfPath, leafHTTPPort)
		waitForLeafCount(t, hubHTTPPort, 1)
		waitForAuthorizedSerial(t, &authMu, &leafSerials, serial1)

		leafClientURL := fmt.Sprintf("tls://%s:%d", loopbackAddress, leafClientPort)
		leafClient := connectURLAs(t, pki, leafClientURL, "CN=local-collector", nil)
		leafJS, err := jetstream.New(leafClient)
		if err != nil {
			t.Fatalf("leaf jetstream client: %v", err)
		}

		publishAndConsumeJS(t, leafJS, edgeConsumer, "edge.telemetry.initial", "before-rotation")

		if err := leafClient.Publish("edge.forbidden.secret", []byte("must-not-cross")); err != nil {
			t.Fatalf("publish forbidden from leaf: %v", err)
		}
		_ = leafClient.FlushTimeout(2 * time.Second)
		select {
		case leaked := <-forbiddenCh:
			t.Fatalf("forbidden subject crossed leaf boundary: %q", leaked)
		case <-time.After(300 * time.Millisecond):
		}
		leafClient.Close()

		// Rotate leaf upstream certificate and verify reconnect with the new serial and fresh delivery.
		leafBroker.stop()
		waitForLeafCount(t, hubHTTPPort, 0)

		serial2 := writeIssuedCert(t, pki, clientSubject(t, leafSubject), leafCertPath, leafKeyPath)
		if serial1.Cmp(serial2) == 0 {
			t.Fatal("rotated certificate did not receive a distinct serial number")
		}

		leafBroker = startShippedBroker(t, brokerBinary, leafConfPath, leafHTTPPort)
		waitForLeafCount(t, hubHTTPPort, 1)
		waitForAuthorizedSerial(t, &authMu, &leafSerials, serial2)

		leafClient2 := connectURLAs(t, pki, leafClientURL, "CN=local-collector", nil)
		leafJS2, err := jetstream.New(leafClient2)
		if err != nil {
			t.Fatalf("leaf jetstream client after rotation: %v", err)
		}
		publishAndConsumeJS(t, leafJS2, edgeConsumer, "edge.telemetry.rotated", "after-rotation")
		leafClient2.Close()

		// Real shipped v2.14.0 classical-only leaf must be rejected by the strict hub.
		classicalLeafDir := t.TempDir()
		classicalLeafHTTP := reservePort(t)
		classicalLeafConf := filepath.Join(classicalLeafDir, "classical-leaf.conf")
		writeManagedLeafConfig(t, classicalLeafConf, managedLeafSpec{
			serverName:    "nats-edge-classical",
			clientPort:    reservePort(t),
			httpPort:      classicalLeafHTTP,
			storeDir:      filepath.Join(classicalLeafDir, "jetstream"),
			domain:        "edge_qual_classical",
			upstreamURL:   fmt.Sprintf("tls://localhost:%d", hubLeafPort),
			localCert:     filepath.Join(pki.dir, "nats.pem"),
			localKey:      filepath.Join(pki.dir, "nats-key.pem"),
			localCA:       filepath.Join(pki.dir, "root.pem"),
			upstreamCert:  leafCertPath,
			upstreamKey:   leafKeyPath,
			upstreamCA:    filepath.Join(pki.dir, "root.pem"),
			classicalOnly: true,
		})
		startShippedBroker(t, brokerBinary, classicalLeafConf, classicalLeafHTTP)
		time.Sleep(600 * time.Millisecond)
		if got := leafCount(t, hubHTTPPort); got != 1 {
			t.Fatalf("strict hub accepted classical-only v2.14.0 leaf: leaf count = %d, want 1", got)
		}

		// Real shipped v2.14.0 strict leaf must reject a classical-only hub.
		classicalHubDir := t.TempDir()
		classicalHubHTTP := reservePort(t)
		classicalHubLeaf := reservePort(t)
		classicalHubConf := filepath.Join(classicalHubDir, "classical-hub.conf")
		writeFile(t, classicalHubConf, []byte(fmt.Sprintf(`server_name: "classical-hub"
listen: %s:%d
http: %s:%d
leafnodes {
  listen: %s:%d
  tls {
    cert_file: %q
    key_file: %q
    ca_file: %q
    verify: true
    curve_preferences: ["CurveP256"]
  }
}
`, loopbackAddress, reservePort(t), loopbackAddress, classicalHubHTTP, loopbackAddress, classicalHubLeaf,
			filepath.Join(pki.dir, "nats.pem"), filepath.Join(pki.dir, "nats-key.pem"), filepath.Join(pki.dir, "root.pem"))), 0o600)
		startShippedBroker(t, brokerBinary, classicalHubConf, classicalHubHTTP)

		strictVsClassicalDir := t.TempDir()
		strictVsClassicalHTTP := reservePort(t)
		strictVsClassicalConf := filepath.Join(strictVsClassicalDir, "strict-leaf.conf")
		writeManagedLeafConfig(t, strictVsClassicalConf, managedLeafSpec{
			serverName:   "nats-edge-strict-vs-classical",
			clientPort:   reservePort(t),
			httpPort:     strictVsClassicalHTTP,
			storeDir:     filepath.Join(strictVsClassicalDir, "jetstream"),
			domain:       "edge_qual_strict_vs_classical",
			upstreamURL:  fmt.Sprintf("tls://localhost:%d", classicalHubLeaf),
			localCert:    filepath.Join(pki.dir, "nats.pem"),
			localKey:     filepath.Join(pki.dir, "nats-key.pem"),
			localCA:      filepath.Join(pki.dir, "root.pem"),
			upstreamCert: leafCertPath,
			upstreamKey:  leafKeyPath,
			upstreamCA:   filepath.Join(pki.dir, "root.pem"),
			strict:       true,
		})
		startShippedBroker(t, brokerBinary, strictVsClassicalConf, strictVsClassicalHTTP)
		time.Sleep(600 * time.Millisecond)
		if got := leafCount(t, classicalHubHTTP); got != 0 {
			t.Fatalf("strict v2.14.0 leaf connected to classical-only hub: leaf count = %d, want 0", got)
		}
	})

	t.Run("independent route and leaf compatibility overrides on shipped brokers", func(t *testing.T) {
		for _, tc := range []struct {
			name            string
			routeCompatible bool
			leafCompatible  bool
		}{
			{name: "route compatible with strict leaf", routeCompatible: true},
			{name: "leaf compatible with strict route", leafCompatible: true},
		} {
			t.Run(tc.name, func(t *testing.T) {
				pki := newTestPKI(t)
				issuer := newKey(t, nkeys.CreateAccount)
				authUser := newKey(t, nkeys.CreateUser)
				systemUser := newKey(t, nkeys.CreateUser)
				writeCalloutFragments(t, pki, publicKey(t, issuer), publicKey(t, authUser), publicKey(t, systemUser))

				values := map[string]any{
					"replicas":                 3,
					"certificateAuthorization": map[string]any{"enabled": true},
					"leafnodes":                map[string]any{"enabled": true},
				}
				if tc.routeCompatible {
					values["requireHybridRouteKex"] = false
				}
				if tc.leafCompatible {
					values["leafnodes"].(map[string]any)["requireHybridKex"] = false
				}

				rendered := renderChart(t, pki, values)
				type compatNode struct {
					name        string
					clientPort  int
					httpPort    int
					clusterPort int
					leafPort    int
					storeDir    string
					confPath    string
				}
				nodes := make([]compatNode, 3)
				for i := range nodes {
					dir := t.TempDir()
					nodes[i] = compatNode{
						name:        fmt.Sprintf("serviceradar-compat-%d", i),
						clientPort:  reservePort(t),
						httpPort:    reservePort(t),
						clusterPort: reservePort(t),
						leafPort:    reservePort(t),
						storeDir:    filepath.Join(dir, "jetstream"),
						confPath:    filepath.Join(dir, "nats-server.conf"),
					}
				}
				brokers := make([]*shippedBroker, len(nodes))
				for i := range nodes {
					routes := make([]string, 0, len(nodes)-1)
					for j, peerNode := range nodes {
						if j != i {
							routes = append(routes, fmt.Sprintf("nats://%s:%d", loopbackAddress, peerNode.clusterPort))
						}
					}
					writeFile(t, nodes[i].confPath, []byte(renderReplicaConfig(t, rendered.body, pki, replicaRenderSpec{
						name:        nodes[i].name,
						clientPort:  nodes[i].clientPort,
						httpPort:    nodes[i].httpPort,
						clusterPort: nodes[i].clusterPort,
						leafPort:    nodes[i].leafPort,
						storeDir:    nodes[i].storeDir,
						routes:      routes,
					})), 0o600)
					brokers[i] = startShippedBroker(t, brokerBinary, nodes[i].confPath, nodes[i].httpPort)
				}
				waitForRoutes(t, brokers)
				waitForJSCluster(t, brokers)

				clientPort := nodes[0].clientPort
				httpPort := nodes[0].httpPort
				clusterPort := nodes[0].clusterPort
				leafPort := nodes[0].leafPort

				peer, _ := pki.issue(t, pkix.Name{CommonName: "synthetic-compat-peer"}, x509.ExtKeyUsageClientAuth)
				routeAddr := &net.TCPAddr{IP: net.ParseIP(loopbackAddress), Port: clusterPort}
				leafAddr := &net.TCPAddr{IP: net.ParseIP(loopbackAddress), Port: leafPort}

				for _, link := range []struct {
					name       string
					addr       net.Addr
					readInfo   bool
					compatible bool
				}{
					{"route", routeAddr, false, tc.routeCompatible},
					{"leaf", leafAddr, true, tc.leafCompatible},
				} {
					if err := checkTopologyTLS(t, link.addr, link.readInfo, peerTLSConfig(peer, pki.pool, tls.X25519MLKEM768, tls.VersionTLS13)); err != nil {
						t.Fatalf("%s rejected trusted hybrid peer: %v", link.name, err)
					}
					for _, version := range []uint16{tls.VersionTLS13, tls.VersionTLS12} {
						err := checkTopologyTLS(t, link.addr, link.readInfo, peerTLSConfig(peer, pki.pool, tls.CurveP256, version))
						if link.compatible && err != nil {
							t.Fatalf("%s compatibility rejected trusted classical peer on %#x: %v", link.name, version, err)
						}
						if !link.compatible && err == nil {
							t.Fatalf("%s strict listener accepted classical peer on %#x", link.name, version)
						}
					}
				}

				if tc.leafCompatible {
					const leafSubject = "CN=edge-compat-leaf,O=ServiceRadar"
					grants := append([]staticUser(nil), rendered.staticUsers...)
					grants = append(grants, staticUser{
						User: leafSubject,
						Publish: staticBlock{
							Allow: []string{"edge.telemetry.>", "$JS.API.>", "$JS.ACK.>", "_INBOX.>"},
							Deny:  []string{"$SYS.>"},
						},
						Subscribe: staticBlock{
							Allow: []string{"$JS.API.>", "$JS.ACK.>", "_INBOX.>"},
							Deny:  []string{"$SYS.>"},
						},
					})

					hubURL := fmt.Sprintf("tls://%s:%d", loopbackAddress, clientPort)
					serveCalloutURL(t, hubURL, pki, authUser, issuer, grants, nil)

					hubAdmin := connectURLAs(t, pki, hubURL, toolsSubject, nil)
					hubJS, err := jetstream.New(hubAdmin)
					if err != nil {
						t.Fatalf("hub jetstream: %v", err)
					}
					ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
					stream, err := hubJS.CreateStream(ctx, jetstream.StreamConfig{
						Name:     "EDGE_COMPAT",
						Subjects: []string{"edge.telemetry.>"},
						Replicas: 1,
						Storage:  jetstream.FileStorage,
					})
					cancel()
					if err != nil {
						t.Fatalf("create compat stream: %v", err)
					}
					ctx, cancel = context.WithTimeout(t.Context(), 15*time.Second)
					consumer, err := stream.CreateOrUpdateConsumer(ctx, jetstream.ConsumerConfig{
						Durable:   "edge-compat-reader",
						AckPolicy: jetstream.AckExplicitPolicy,
					})
					cancel()
					if err != nil {
						t.Fatalf("create compat consumer: %v", err)
					}

					leafDir := t.TempDir()
					leafCert := filepath.Join(leafDir, "leaf.pem")
					leafKey := filepath.Join(leafDir, "leaf-key.pem")
					writeIssuedCert(t, pki, clientSubject(t, leafSubject), leafCert, leafKey)

					leafClientPort := reservePort(t)
					leafHTTPPort := reservePort(t)
					leafConf := filepath.Join(leafDir, "compat-leaf.conf")
					writeManagedLeafConfig(t, leafConf, managedLeafSpec{
						serverName:    "nats-edge-compat",
						clientPort:    leafClientPort,
						httpPort:      leafHTTPPort,
						storeDir:      filepath.Join(leafDir, "jetstream"),
						domain:        "edge_compat",
						upstreamURL:   fmt.Sprintf("tls://localhost:%d", leafPort),
						localCert:     filepath.Join(pki.dir, "nats.pem"),
						localKey:      filepath.Join(pki.dir, "nats-key.pem"),
						localCA:       filepath.Join(pki.dir, "root.pem"),
						upstreamCert:  leafCert,
						upstreamKey:   leafKey,
						upstreamCA:    filepath.Join(pki.dir, "root.pem"),
						classicalOnly: true,
					})
					startShippedBroker(t, brokerBinary, leafConf, leafHTTPPort)
					waitForLeafCount(t, httpPort, 1)

					leafClient := connectURLAs(t, pki, fmt.Sprintf("tls://%s:%d", loopbackAddress, leafClientPort), "CN=local-collector", nil)
					leafJS, err := jetstream.New(leafClient)
					if err != nil {
						t.Fatalf("compat leaf jetstream: %v", err)
					}
					publishAndConsumeJS(t, leafJS, consumer, "edge.telemetry.compat", "compat-leaf-delivery")
					leafClient.Close()
				}
			})
		}
	})
}

type replicaRenderSpec struct {
	name        string
	clientPort  int
	httpPort    int
	clusterPort int
	leafPort    int
	storeDir    string
	routes      []string
}

func renderReplicaConfig(t *testing.T, chartBody string, pki *testPKI, spec replicaRenderSpec) string {
	t.Helper()

	var routesBlock strings.Builder
	for _, route := range spec.routes {
		fmt.Fprintf(&routesBlock, "    %s,\n", route)
	}

	replacements := []string{
		`\$`, `$`,
		"${POD_NAME}", spec.name,
		"${POD_NAMESPACE}", "synthetic",
		`$(printf "%b" "${ROUTES_BLOCK}")`, routesBlock.String(),
		"/etc/serviceradar/certs", pki.dir,
		"/data/jetstream", spec.storeDir,
		"listen: 0.0.0.0:4222", fmt.Sprintf("listen: %s:%d", loopbackAddress, spec.clientPort),
		"http: 0.0.0.0:8222", fmt.Sprintf("http: %s:%d", loopbackAddress, spec.httpPort),
	}
	if spec.clusterPort > 0 {
		replacements = append(replacements,
			"listen: 0.0.0.0:6222", fmt.Sprintf("listen: %s:%d", loopbackAddress, spec.clusterPort),
			fmt.Sprintf("advertise: %s.serviceradar-nats-headless.synthetic.svc.cluster.local:6222", spec.name),
			fmt.Sprintf("advertise: %s:%d", loopbackAddress, spec.clusterPort),
		)
	}
	if spec.leafPort > 0 {
		replacements = append(replacements, "port: 7422", fmt.Sprintf("listen: %s:%d", loopbackAddress, spec.leafPort))
	}

	conf := strings.NewReplacer(replacements...).Replace(chartBody)
	conf = catSubstitution.ReplaceAllStringFunc(conf, func(match string) string {
		path := catSubstitution.FindStringSubmatch(match)[1]
		contents, err := os.ReadFile(path)
		if err != nil {
			t.Fatalf("rendered config reads %s: %v", path, err)
		}
		return strings.TrimRight(string(contents), "\n")
	})

	return conf
}

type managedLeafSpec struct {
	serverName    string
	clientPort    int
	httpPort      int
	storeDir      string
	domain        string
	upstreamURL   string
	localCert     string
	localKey      string
	localCA       string
	upstreamCert  string
	upstreamKey   string
	upstreamCA    string
	strict        bool
	classicalOnly bool
}

func writeManagedLeafConfig(t *testing.T, path string, spec managedLeafSpec) {
	t.Helper()

	var policy string
	switch {
	case spec.strict:
		policy = "        min_version: \"1.3\"\n        curve_preferences: [\"X25519MLKEM768\"]\n"
	case spec.classicalOnly:
		policy = "        curve_preferences: [\"CurveP256\"]\n"
	}

	conf := fmt.Sprintf(`server_name: %q
listen: %s:%d
http: %s:%d

tls {
  cert_file: %q
  key_file: %q
  ca_file: %q
  verify_and_map: true
}

accounts {
  EDGE {
    jetstream: enabled
    users: [
      { user: "CN=local-collector" }
    ]
  }
}

jetstream {
  store_dir: %q
  max_memory_store: 128M
  max_file_store: 1G
  domain: %s
}

leafnodes {
  remotes = [
    {
      url: %q
      account: "EDGE"
      tls {
        cert_file: %q
        key_file: %q
        ca_file: %q
%s      }
    }
  ]
}
`, spec.serverName, loopbackAddress, spec.clientPort, loopbackAddress, spec.httpPort,
		spec.localCert, spec.localKey, spec.localCA,
		spec.storeDir, spec.domain,
		spec.upstreamURL, spec.upstreamCert, spec.upstreamKey, spec.upstreamCA, policy)

	writeFile(t, path, []byte(conf), 0o600)
}

type lockedBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *lockedBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *lockedBuffer) String() string {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.String()
}

type shippedBroker struct {
	cmd      *exec.Cmd
	httpPort int
	logs     *lockedBuffer
	done     chan struct{}
	exitErr  error
	stopOnce sync.Once
}

func startShippedBroker(t *testing.T, binary, confPath string, httpPort int) *shippedBroker {
	t.Helper()

	logs := &lockedBuffer{}
	cmd := exec.Command(binary, "-c", confPath)
	cmd.Stdout = logs
	cmd.Stderr = logs

	if err := cmd.Start(); err != nil {
		t.Fatalf("start shipped nats-server: %v", err)
	}

	b := &shippedBroker{
		cmd:      cmd,
		httpPort: httpPort,
		logs:     logs,
		done:     make(chan struct{}),
	}
	go func() {
		b.exitErr = cmd.Wait()
		close(b.done)
	}()
	t.Cleanup(b.stop)

	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-b.done:
			t.Fatalf("shipped nats-server exited early (%v):\n%s", b.exitErr, b.logs.String())
		default:
		}

		var varz struct {
			Version string `json:"version"`
		}
		if fetchMonitorJSON(httpPort, "/varz", &varz) == nil && varz.Version != "" {
			if varz.Version != shippedNATSVersion {
				t.Fatalf("shipped nats-server version = %q, want %q", varz.Version, shippedNATSVersion)
			}
			return b
		}
		time.Sleep(50 * time.Millisecond)
	}

	t.Fatalf("shipped nats-server did not become ready on http port %d:\n%s", httpPort, b.logs.String())
	return nil
}

func (b *shippedBroker) stop() {
	b.stopOnce.Do(func() {
		if b.cmd.Process == nil {
			return
		}
		_ = b.cmd.Process.Signal(syscall.SIGTERM)
		select {
		case <-b.done:
		case <-time.After(5 * time.Second):
			_ = b.cmd.Process.Kill()
			<-b.done
		}
	})
}

func reservePort(t *testing.T) int {
	t.Helper()

	l, err := net.Listen("tcp", loopbackAddress+":0")
	if err != nil {
		t.Fatalf("reserve port: %v", err)
	}
	port := l.Addr().(*net.TCPAddr).Port
	_ = l.Close()
	return port
}

func fetchMonitorJSON(httpPort int, path string, out any) error {
	client := &http.Client{Timeout: time.Second}
	resp, err := client.Get(fmt.Sprintf("http://%s:%d%s", loopbackAddress, httpPort, path))
	if err != nil {
		return err
	}
	defer func() { _ = resp.Body.Close() }()
	if resp.StatusCode != http.StatusOK {
		return fmt.Errorf("status %d", resp.StatusCode)
	}
	return json.NewDecoder(resp.Body).Decode(out)
}

func waitForRoutes(t *testing.T, brokers []*shippedBroker) {
	t.Helper()

	want := len(brokers) - 1
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		ready := true
		for _, b := range brokers {
			var routez struct {
				NumRoutes int `json:"num_routes"`
			}
			if fetchMonitorJSON(b.httpPort, "/routez", &routez) != nil || routez.NumRoutes < want {
				ready = false
				break
			}
		}
		if ready {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	for i, b := range brokers {
		t.Logf("broker %d logs:\n%s", i, b.logs.String())
	}
	t.Fatalf("brokers did not establish %d routes each", want)
}

func waitForJSCluster(t *testing.T, brokers []*shippedBroker) {
	t.Helper()

	wantReplicas := len(brokers) - 1
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		leader := ""
		leaderHasReplicas := false
		allAgree := true
		for _, b := range brokers {
			var jsz struct {
				MetaCluster struct {
					Leader   string `json:"leader"`
					Replicas []struct {
						Current bool `json:"current"`
					} `json:"replicas"`
				} `json:"meta_cluster"`
			}
			if fetchMonitorJSON(b.httpPort, "/jsz", &jsz) != nil || jsz.MetaCluster.Leader == "" {
				allAgree = false
				break
			}
			if leader == "" {
				leader = jsz.MetaCluster.Leader
			} else if jsz.MetaCluster.Leader != leader {
				allAgree = false
				break
			}
			if len(jsz.MetaCluster.Replicas) >= wantReplicas {
				current := 0
				for _, r := range jsz.MetaCluster.Replicas {
					if r.Current {
						current++
					}
				}
				if current >= wantReplicas {
					leaderHasReplicas = true
				}
			}
		}
		if allAgree && leader != "" && leaderHasReplicas {
			return
		}
		time.Sleep(100 * time.Millisecond)
	}
	for i, b := range brokers {
		t.Logf("broker %d logs:\n%s", i, b.logs.String())
	}
	t.Fatal("JetStream cluster did not reach quorum")
}

func leafCount(t *testing.T, httpPort int) int {
	t.Helper()

	var leafz struct {
		Leafs []json.RawMessage `json:"leafs"`
	}
	if err := fetchMonitorJSON(httpPort, "/leafz", &leafz); err != nil {
		t.Fatalf("fetch /leafz: %v", err)
	}
	return len(leafz.Leafs)
}

func waitForLeafCount(t *testing.T, httpPort, want int) {
	t.Helper()

	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		var leafz struct {
			Leafs []json.RawMessage `json:"leafs"`
		}
		if fetchMonitorJSON(httpPort, "/leafz", &leafz) == nil && len(leafz.Leafs) == want {
			return
		}
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("hub leaf count did not reach %d (got %d)", want, leafCount(t, httpPort))
}

func waitForAuthorizedSerial(t *testing.T, mu *sync.Mutex, serials *[]*big.Int, want *big.Int) {
	t.Helper()

	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		for _, s := range *serials {
			if s.Cmp(want) == 0 {
				mu.Unlock()
				return
			}
		}
		mu.Unlock()
		time.Sleep(50 * time.Millisecond)
	}
	t.Fatalf("callout never authorized certificate serial %s", want.String())
}

func publishAndConsumeJS(t *testing.T, js jetstream.JetStream, consumer jetstream.Consumer, subject, payload string) {
	t.Helper()

	var pubErr error
	deadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(deadline) {
		ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
		_, pubErr = js.Publish(ctx, subject, []byte(payload))
		cancel()
		if pubErr == nil {
			break
		}
		time.Sleep(150 * time.Millisecond)
	}
	if pubErr != nil {
		t.Fatalf("JetStream publish %s: %v", subject, pubErr)
	}

	var msg jetstream.Msg
	var nextErr error
	nextDeadline := time.Now().Add(15 * time.Second)
	for time.Now().Before(nextDeadline) {
		msg, nextErr = consumer.Next(jetstream.FetchMaxWait(2 * time.Second))
		if nextErr == nil {
			break
		}
		time.Sleep(150 * time.Millisecond)
	}
	if nextErr != nil {
		t.Fatalf("JetStream consume %s: %v", subject, nextErr)
	}
	if string(msg.Data()) != payload {
		t.Fatalf("JetStream payload = %q, want %q", string(msg.Data()), payload)
	}
	if err := msg.Ack(); err != nil {
		t.Fatalf("JetStream ack %s: %v", subject, err)
	}
}

func connectURLAs(t *testing.T, pki *testPKI, url, dn string, extraTLS *tls.Config) *nats.Conn {
	t.Helper()

	cert, _ := pki.issue(t, clientSubject(t, dn), x509.ExtKeyUsageClientAuth)
	tlsCfg := &tls.Config{
		Certificates: []tls.Certificate{cert},
		RootCAs:      pki.pool,
		ServerName:   "localhost",
		MinVersion:   tls.VersionTLS12,
	}
	if extraTLS != nil {
		tlsCfg.MinVersion = extraTLS.MinVersion
		tlsCfg.MaxVersion = extraTLS.MaxVersion
		tlsCfg.CurvePreferences = extraTLS.CurvePreferences
	}

	nc, err := nats.Connect(url, nats.Secure(tlsCfg), nats.Timeout(10*time.Second))
	if err != nil {
		t.Fatalf("connect %s as %s: %v", url, dn, err)
	}
	t.Cleanup(nc.Close)
	return nc
}

func writeIssuedCert(t *testing.T, pki *testPKI, subject pkix.Name, certPath, keyPath string) *big.Int {
	t.Helper()

	cert, keyPEM := pki.issue(t, subject, x509.ExtKeyUsageClientAuth)
	parsed, err := x509.ParseCertificate(cert.Certificate[0])
	if err != nil {
		t.Fatalf("parse issued certificate: %v", err)
	}
	writeFile(t, certPath, pemBlock("CERTIFICATE", cert.Certificate[0]), 0o644)
	writeFile(t, keyPath, keyPEM, 0o600)
	return parsed.SerialNumber
}

func peerTLSConfig(cert tls.Certificate, pool *x509.CertPool, curve tls.CurveID, version uint16) *tls.Config {
	return &tls.Config{
		Certificates:     []tls.Certificate{cert},
		RootCAs:          pool,
		ServerName:       "localhost",
		MinVersion:       version,
		MaxVersion:       version,
		CurvePreferences: []tls.CurveID{curve},
	}
}

func assertStrictListener(t *testing.T, addr net.Addr, readInfo bool, pool *x509.CertPool, trusted, untrusted tls.Certificate) {
	t.Helper()

	if err := checkTopologyTLS(t, addr, readInfo, peerTLSConfig(trusted, pool, tls.X25519MLKEM768, tls.VersionTLS13)); err != nil {
		t.Fatalf("strict listener rejected trusted hybrid peer: %v", err)
	}
	for _, version := range []uint16{tls.VersionTLS13, tls.VersionTLS12} {
		if err := checkTopologyTLS(t, addr, readInfo, peerTLSConfig(trusted, pool, tls.CurveP256, version)); err == nil {
			t.Fatalf("strict listener accepted trusted classical peer on %#x", version)
		}
	}
	if err := checkTopologyTLS(t, addr, readInfo, peerTLSConfig(untrusted, pool, tls.X25519MLKEM768, tls.VersionTLS13)); err == nil {
		t.Fatal("strict listener accepted hybrid peer from untrusted CA")
	}
}
