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

package accounts

import (
	"bytes"
	"context"
	"fmt"
	"net/url"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/nats-io/jwt/v2"
	"github.com/nats-io/nats-server/v2/server"
	"github.com/nats-io/nats.go"
	"github.com/nats-io/nats.go/jetstream"
	"github.com/nats-io/nkeys"
)

// Exercise the actual signed upstream credential, not a broker user granted
// equivalent permissions by hand. Both brokers and all keys are ephemeral.
func TestIssuedLeafCredentialRelaysRulesAndTrapQueue(t *testing.T) {
	hub, owner, credentials := signedLeafHub(t)
	info, err := hub.Varz(nil)
	checkLink(t, err)
	remote, err := url.Parse(fmt.Sprintf("nats-leaf://127.0.0.1:%d", info.LeafNode.Port))
	checkLink(t, err)
	leaf := startLinkServer(t, &server.Options{
		JetStreamDomain: leafDomain,
		LeafNode: server.LeafNodeOpts{Remotes: []*server.RemoteLeafOpts{{
			URLs: []*url.URL{remote}, Credentials: credentials,
		}}},
	})
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	for hub.NumLeafNodes() == 0 {
		select {
		case <-ctx.Done():
			t.Fatal("issued leaf credential did not establish a link")
		case <-time.After(10 * time.Millisecond):
		}
	}
	local, err := nats.Connect(leaf.ClientURL())
	checkLink(t, err)
	t.Cleanup(local.Close)
	testLeafRuleRead(t, ctx, owner, local)
	testLeafTrapQueue(t, ctx, owner, local)
}

func testLeafRuleRead(t *testing.T, ctx context.Context, owner, local *nats.Conn) {
	t.Helper()
	const bucket = "serviceradar-zen-rules"
	const key = "zen/rulesets/events/logs.syslog.json"
	js, err := jetstream.New(owner)
	checkLink(t, err)
	rules, err := js.CreateKeyValue(ctx, jetstream.KeyValueConfig{Bucket: bucket, MaxBytes: 1 << 20})
	checkLink(t, err)
	_, err = rules.Put(ctx, key, []byte("first"))
	checkLink(t, err)
	reader, err := jetstream.NewWithDomain(local, "hub")
	checkLink(t, err)
	view, err := reader.KeyValue(ctx, bucket)
	checkLink(t, err)
	entry, err := view.Get(ctx, key)
	checkLink(t, err)
	if string(entry.Value()) != "first" {
		t.Fatal("wrong rule revision on the leaf")
	}
	watch, err := view.Watch(ctx, key, jetstream.UpdatesOnly())
	checkLink(t, err)
	defer func() { checkLink(t, watch.Stop()) }()
	_, err = rules.Put(ctx, key, []byte("second"))
	checkLink(t, err)
	select {
	case updated := <-watch.Updates():
		if updated == nil || string(updated.Value()) != "second" {
			t.Fatal("missing updated rule revision")
		}
	case <-ctx.Done():
		t.Fatal("rule watch did not deliver the hub update")
	}
}

func testLeafTrapQueue(t *testing.T, ctx context.Context, owner, local *nats.Conn) {
	t.Helper()
	remote, err := jetstream.NewWithDomain(owner, leafDomain)
	checkLink(t, err)
	_, err = remote.CreateStream(ctx, jetstream.StreamConfig{
		Name: "SNMP_TRAPS", Subjects: []string{"traps.snmp.v1.>"}, MaxBytes: 1 << 20,
		Retention: jetstream.WorkQueuePolicy, Discard: jetstream.DiscardNew,
	})
	checkLink(t, err)
	js, err := jetstream.NewWithDomain(local, leafDomain)
	checkLink(t, err)
	const subject = "traps.snmp.v1.example.1"
	frame := []byte{0x08, 0x01}
	_, err = js.Publish(ctx, subject, frame)
	checkLink(t, err)
	stream, err := remote.Stream(ctx, "SNMP_TRAPS")
	checkLink(t, err)
	if stream.CachedInfo().State.Msgs != 1 {
		t.Fatal("hub could not observe the local queue")
	}

	// Establish the source after publication. The stored message must cross the
	// leaf link even though ordinary forwarding of traps.snmp.> is denied.
	hub, err := jetstream.New(owner)
	checkLink(t, err)
	target, err := hub.CreateStream(ctx, jetstream.StreamConfig{
		Name: "SNMP_TRAPS", Subjects: []string{"traps.snmp.v1.>"}, MaxBytes: 1 << 20,
		Retention: jetstream.WorkQueuePolicy, Discard: jetstream.DiscardNew,
		Sources: []*jetstream.StreamSource{{
			Name: "SNMP_TRAPS", External: &jetstream.ExternalStream{APIPrefix: "$JS." + leafDomain + ".API"},
		}},
	})
	checkLink(t, err)
	for {
		state, err := target.Info(ctx)
		checkLink(t, err)
		if state.State.Msgs > 0 {
			got, err := target.GetMsg(ctx, state.State.FirstSeq)
			checkLink(t, err)
			if got.Subject != subject || !bytes.Equal(got.Data, frame) {
				t.Fatal("sourced frame changed in transit")
			}
			return
		}
		select {
		case <-ctx.Done():
			t.Fatal("queued trap was not sourced by the hub")
		case <-time.After(20 * time.Millisecond):
		}
	}
}

func signedLeafHub(t *testing.T) (*server.Server, *nats.Conn, string) {
	t.Helper()
	operator, err := nkeys.CreateOperator()
	checkLink(t, err)
	opID, err := operator.PublicKey()
	checkLink(t, err)
	resolver := &server.MemAccResolver{}
	addAccount := func(streams bool) (nkeys.KeyPair, string) {
		account, err := nkeys.CreateAccount()
		checkLink(t, err)
		id, err := account.PublicKey()
		checkLink(t, err)
		claims := jwt.NewAccountClaims(id)
		if streams {
			ensureJetStreamEnabled(claims)
		}
		token, err := claims.Encode(operator)
		checkLink(t, err)
		checkLink(t, resolver.Store(id, token))
		return account, id
	}
	_, sysID := addAccount(false)
	account, _ := addAccount(true)
	op := jwt.NewOperatorClaims(opID)
	op.SystemAccount = sysID
	_, err = op.Encode(operator)
	checkLink(t, err)
	hub := startLinkServer(t, &server.Options{
		TrustedOperators: []*jwt.OperatorClaims{op}, AccountResolver: resolver, SystemAccount: sysID,
		JetStreamDomain: "hub", LeafNode: server.LeafNodeOpts{Host: "127.0.0.1", Port: -1},
	})
	seed, err := account.Seed()
	checkLink(t, err)
	issued, err := GenerateUserCredentials("platform", string(seed), "leaf-example", CredentialTypeService, leafLinkPermissions(), 0)
	checkLink(t, err)
	path := filepath.Join(t.TempDir(), "leaf.creds")
	checkLink(t, os.WriteFile(path, []byte(issued.CredsFileContent), 0o600))
	user, err := nkeys.CreateUser()
	checkLink(t, err)
	id, err := user.PublicKey()
	checkLink(t, err)
	token, err := jwt.NewUserClaims(id).Encode(account)
	checkLink(t, err)
	userSeed, err := user.Seed()
	checkLink(t, err)
	owner, err := nats.Connect(hub.ClientURL(), nats.UserJWTAndSeed(token, string(userSeed)))
	checkLink(t, err)
	t.Cleanup(owner.Close)
	return hub, owner, path
}

func startLinkServer(t *testing.T, opts *server.Options) *server.Server {
	t.Helper()
	opts.Host = "127.0.0.1"
	opts.Port = -1
	opts.NoSigs = true
	opts.NoLog = true
	opts.JetStream = true
	opts.StoreDir = t.TempDir()
	s, err := server.NewServer(opts)
	checkLink(t, err)
	s.Start()
	t.Cleanup(func() { s.Shutdown(); s.WaitForShutdown() })
	if !s.ReadyForConnections(5 * time.Second) {
		t.Fatal("test broker did not start")
	}
	return s
}

func checkLink(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
