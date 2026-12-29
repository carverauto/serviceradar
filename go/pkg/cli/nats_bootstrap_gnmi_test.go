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

package cli

import (
	"bytes"
	"encoding/base64"
	"path/filepath"
	"testing"
	"time"

	"github.com/nats-io/nats.go"
	"google.golang.org/protobuf/proto"

	"github.com/carverauto/serviceradar/go/pkg/telemetryfields"
	metricpb "github.com/carverauto/serviceradar/proto/metric/v1"
)

func assertGNMICollectorLiveACL(t *testing.T, serverURL string, platformJS nats.JetStreamContext, credsDir string) {
	t.Helper()

	if _, err := platformJS.UpdateStream(&nats.StreamConfig{
		Name:     "events",
		Subjects: []string{"logs.normalized.syslog", "logs.otel", "otel.>", "events.>"},
		MaxBytes: 16 * 1024 * 1024,
	}); err != nil {
		t.Fatalf("update events stream: %v", err)
	}
	if _, err := platformJS.AddStream(&nats.StreamConfig{
		Name:     "metrics",
		Subjects: []string{"metrics.v1.>"},
		MaxBytes: 16 * 1024 * 1024,
	}); err != nil {
		t.Fatalf("create metrics stream: %v", err)
	}
	desiredKV, err := platformJS.CreateKeyValue(&nats.KeyValueConfig{
		Bucket:   defaultGNMIDesiredBucket,
		MaxBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("create desired KV bucket: %v", err)
	}
	if _, err := desiredKV.Put("pool.pool-core-01.target.c3I6c3ludGhldGlj", []byte(`{"revision":1}`)); err != nil {
		t.Fatalf("seed desired KV bucket: %v", err)
	}

	var gnmiErrs permErrTracker
	gnmiErrCh := make(chan error, 8)
	gnmiConn, err := nats.Connect(
		serverURL,
		nats.UserCredentials(filepath.Join(credsDir, "gnmi-collector.creds")),
		nats.ErrorHandler(func(_ *nats.Conn, _ *nats.Subscription, e error) {
			gnmiErrs.record(e)
			select {
			case gnmiErrCh <- e:
			default:
			}
		}),
	)
	if err != nil {
		t.Fatalf("connect gnmi-collector.creds: %v", err)
	}
	defer gnmiConn.Close()

	gnmiJS, err := gnmiConn.JetStream()
	if err != nil {
		t.Fatal(err)
	}

	readDesired, err := gnmiJS.KeyValue(defaultGNMIDesiredBucket)
	if err != nil {
		t.Fatalf("gnmi-collector open desired bucket: %v", err)
	}
	entry, err := readDesired.Get("pool.pool-core-01.target.c3I6c3ludGhldGlj")
	if err != nil || entry == nil || string(entry.Value()) != `{"revision":1}` {
		t.Fatalf("gnmi-collector read desired bucket: err=%v val=%q", err, entry)
	}

	// gnmi-collector must not be able to mutate desired-state KV.
	if err := gnmiConn.Publish("$KV."+defaultGNMIDesiredBucket+".pool.pool-core-01.target.c3I6c3ludGhldGlj", []byte(`{"tampered":true}`)); err == nil {
		_ = gnmiConn.Flush()
		if !waitForAsyncErr(gnmiErrCh, 2*time.Second) || !isPermErr(gnmiErrs.last()) {
			t.Fatal("gnmi-collector must not be permitted to write to desired-state KV")
		}
	}

	leaseKV, err := gnmiJS.CreateKeyValue(&nats.KeyValueConfig{
		Bucket:   defaultGNMILeaseBucket,
		MaxBytes: 1024 * 1024,
	})
	if err != nil {
		t.Fatalf("gnmi-collector create lease bucket: %v", err)
	}
	rev, err := leaseKV.Create("pool.pool-core-01.block.107", []byte(`{"owner_id":"rep-01","fencing_token":1}`))
	if err != nil {
		t.Fatalf("gnmi-collector create lease key: %v", err)
	}
	if _, err := leaseKV.Update("pool.pool-core-01.block.107", []byte(`{"owner_id":"rep-01","fencing_token":2}`), rev); err != nil {
		t.Fatalf("gnmi-collector CAS update lease key: %v", err)
	}

	assertGNMIWireStorage(t, gnmiJS, platformJS)

	probeSub, err := gnmiConn.SubscribeSync("serviceradar.control.gnmi.probe.pool-core-01")
	if err != nil {
		t.Fatalf("gnmi-collector subscribe probe: %v", err)
	}
	defer func() { _ = probeSub.Unsubscribe() }()
	if err := gnmiConn.Flush(); err != nil {
		t.Fatal(err)
	}
	if waitForAsyncErr(gnmiErrCh, 200*time.Millisecond) {
		t.Fatalf("unexpected gnmi-collector async permission error: %v", gnmiErrs.snapshot())
	}

	// Cross-collector publish must be denied.
	if err := gnmiConn.Publish("logs.normalized.syslog", []byte("cross-publish")); err == nil {
		_ = gnmiConn.Flush()
		if !waitForAsyncErr(gnmiErrCh, 2*time.Second) || !isPermErr(gnmiErrs.last()) {
			t.Fatal("gnmi-collector must be denied publishing logs.normalized.syslog")
		}
	}
}

func assertGNMIWireStorage(t *testing.T, publisher, reader nats.JetStreamContext) {
	t.Helper()

	const (
		eventID      = "01a3185c-5000-7001-8000-000000000001"
		eventSubject = "events.ocsf.gnmi.v1"
		device       = "sr:synthetic"
		partition    = "default"
		collector    = "pool-core-01"
		sampleTimeMs = 1_800_000_000_000
		batchID      = "01a3185c500070018000000000000002"
	)
	event, ok := telemetryfields.Marshal(map[string]any{
		"id": eventID, "time": int64(sampleTimeMs),
		"category_uid": 1, "class_uid": 1008, "activity_id": 1, "type_uid": 100801,
		"severity_id": 1, "severity": "Informational", "status_id": 1, "status": "Success",
		"log_name": eventSubject, "log_provider": "gnmi-collector",
		"metadata":    map[string]any{"version": "1.7.0", "product": map[string]string{"name": "gnmi-collector", "uid": collector}},
		"device":      map[string]string{"uid": device},
		"observables": []map[string]any{{"name": "device.uid", "value": device, "type_id": 1}},
		"message":     "gNMI subscription synchronized",
	})
	if !ok {
		t.Fatal("encode gNMI OCSF event")
	}
	assertCollectorPublication(t, publisher, reader, "events", eventSubject, eventID, event)

	const schema = "serviceradar.metric.v1"
	const sampleTimeNs = sampleTimeMs * 1_000_000
	payload, err := proto.Marshal(&metricpb.MetricBatch{
		SchemaVersion:  schema,
		Resource:       &metricpb.MetricResource{Partition: partition, DeviceId: device},
		IngestIdentity: &metricpb.IngestIdentity{Source: "gnmi", PayloadKind: schema, ProducerId: collector, ProducerKind: "collector"},
		IngressId:      batchID, IngressTimestampUnixNano: sampleTimeNs, EmittedAtUnixNano: sampleTimeNs,
		Metrics: []*metricpb.Metric{{
			Name: "gnmi.interface.mtu", MetricType: "gnmi", Unit: "By", Kind: metricpb.MetricKind_METRIC_KIND_GAUGE,
			Points: []*metricpb.MetricPoint{{
				Value: 1500, RawValue: "1500", RawValueType: metricpb.MetricValueType_METRIC_VALUE_TYPE_UINT64,
				ObservedAtUnixNano: sampleTimeNs, Attributes: []*metricpb.StringMapEntry{{Key: "interface", Value: "Ethernet1"}},
			}},
		}},
	})
	if err != nil {
		t.Fatal(err)
	}
	// The v1 routing key for sr:synthetic belongs to lease block 107.
	token := func(value string) string { return base64.RawURLEncoding.EncodeToString([]byte(value)) }
	subject := "metrics.v1.b107.gnmi." + token(partition) + "." + token(collector) + "." + token(device)
	assertCollectorPublication(t, publisher, reader, "metrics", subject, batchID, payload)
}

// Publish using the scoped collector credentials and inspect stored messages
// with the platform reader. A successful ACL check alone says nothing about
// persistence, expected-stream headers or deduplication on ambiguous retries.
func assertCollectorPublication(t *testing.T, publisher, reader nats.JetStreamContext, stream, subject, id string, body []byte) {
	t.Helper()
	options := []nats.PubOpt{nats.ExpectStream(stream), nats.MsgId(id)}
	ack, err := publisher.Publish(subject, body, options...)
	if err != nil {
		t.Fatalf("publish %s: %v", subject, err)
	}
	if ack.Stream != stream || ack.Sequence == 0 || ack.Duplicate {
		t.Fatalf("unexpected %s acknowledgement: %+v", subject, ack)
	}
	repeat, err := publisher.Publish(subject, body, options...)
	if err != nil {
		t.Fatalf("retry %s: %v", subject, err)
	}
	if repeat.Stream != stream || repeat.Sequence != ack.Sequence || !repeat.Duplicate {
		t.Fatalf("retry for %s did not deduplicate: %+v", subject, repeat)
	}
	stored, err := reader.GetMsg(stream, ack.Sequence)
	if err != nil {
		t.Fatalf("read back %s: %v", subject, err)
	}
	if stored.Subject != subject || stored.Sequence != ack.Sequence || !bytes.Equal(stored.Data, body) {
		t.Fatalf("stored message differs for %s", subject)
	}
	if stored.Header.Get(nats.MsgIdHdr) != id || stored.Header.Get(nats.ExpectedStreamHdr) != stream {
		t.Fatalf("missing or mismatched publisher headers for %s", subject)
	}
}
