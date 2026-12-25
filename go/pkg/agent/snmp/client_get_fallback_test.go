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

package snmp

import (
	"errors"
	"fmt"
	"net"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gosnmp/gosnmp"
	"github.com/stretchr/testify/require"
)

type recordedGetRequest struct {
	oids    []string
	srcAddr string
}

type fakeUDPResponder struct {
	conn     net.PacketConn
	port     uint16
	mu       sync.Mutex
	requests []recordedGetRequest
	handler  func(pkt *gosnmp.SnmpPacket) (reply *gosnmp.SnmpPacket, drop bool)
	done     chan struct{}
	wg       sync.WaitGroup
}

func startFakeUDPResponder(
	t *testing.T,
	handler func(pkt *gosnmp.SnmpPacket) (reply *gosnmp.SnmpPacket, drop bool),
) *fakeUDPResponder {
	t.Helper()

	conn, err := new(net.ListenConfig).ListenPacket(t.Context(), "udp", "127.0.0.1:0")
	require.NoError(t, err)

	udpAddr, ok := conn.LocalAddr().(*net.UDPAddr)
	require.True(t, ok)

	r := &fakeUDPResponder{
		conn:    conn,
		port:    uint16(udpAddr.Port),
		handler: handler,
		done:    make(chan struct{}),
	}

	r.wg.Add(1)
	go r.serve()

	t.Cleanup(func() {
		close(r.done)
		_ = conn.Close()
		r.wg.Wait()
	})

	return r
}

func (r *fakeUDPResponder) serve() {
	defer r.wg.Done()

	decoder := &gosnmp.GoSNMP{
		MaxOids: gosnmp.MaxOids,
	}
	buf := make([]byte, 64*1024)

	for {
		_ = r.conn.SetReadDeadline(time.Now().Add(50 * time.Millisecond))
		n, addr, err := r.conn.ReadFrom(buf)
		if err != nil {
			select {
			case <-r.done:
				return
			default:
				var netErr net.Error
				if errors.As(err, &netErr) && netErr.Timeout() {
					continue
				}
				return
			}
		}

		pktCopy := make([]byte, n)
		copy(pktCopy, buf[:n])

		pkt, err := decoder.SnmpDecodePacket(pktCopy)
		if err != nil {
			continue
		}

		oids := make([]string, len(pkt.Variables))
		for i, v := range pkt.Variables {
			oids[i] = v.Name
		}

		r.mu.Lock()
		r.requests = append(r.requests, recordedGetRequest{
			oids:    oids,
			srcAddr: addr.String(),
		})
		r.mu.Unlock()

		reply, drop := r.handler(pkt)
		if drop || reply == nil {
			continue
		}

		raw, err := reply.MarshalMsg()
		if err != nil {
			continue
		}

		_, _ = r.conn.WriteTo(raw, addr)
	}
}

func (r *fakeUDPResponder) getRequests() []recordedGetRequest {
	r.mu.Lock()
	defer r.mu.Unlock()

	out := make([]recordedGetRequest, len(r.requests))
	copy(out, r.requests)
	return out
}

func buildTestResponsePacket(req *gosnmp.SnmpPacket, errStatus gosnmp.SNMPError, errIndex uint8, vars []gosnmp.SnmpPDU) *gosnmp.SnmpPacket {
	return &gosnmp.SnmpPacket{
		Version:    req.Version,
		Community:  req.Community,
		PDUType:    gosnmp.GetResponse,
		RequestID:  req.RequestID,
		Error:      errStatus,
		ErrorIndex: errIndex,
		Variables:  vars,
	}
}

func TestSNMPClientImplGet_MultiChunkPreservesEarlierAndSurvivingOIDs(t *testing.T) {
	const totalOIDs = gosnmp.MaxOids + 5
	badOID := fmt.Sprintf(".1.3.6.1.2.1.2.2.1.10.%d", gosnmp.MaxOids+3)

	oids := make([]string, totalOIDs)
	for i := 0; i < totalOIDs; i++ {
		oids[i] = fmt.Sprintf(".1.3.6.1.2.1.2.2.1.10.%d", i+1)
	}

	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		for idx, v := range pkt.Variables {
			if v.Name == badOID {
				return buildTestResponsePacket(pkt, gosnmp.GenErr, uint8(idx+1), pkt.Variables), false
			}
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			vars[i] = gosnmp.SnmpPDU{
				Name:  v.Name,
				Type:  gosnmp.Counter32,
				Value: uint(100 + i),
			}
		}
		return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
	})

	client, err := newSNMPClient(&Target{
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(200 * time.Millisecond),
		Retries:   1,
	})
	require.NoError(t, err)
	defer func() { _ = client.Close() }()

	results, getErr := client.Get(oids)
	require.Error(t, getErr)
	require.Len(t, results, totalOIDs-1)
	require.NotContains(t, results, badOID)
	for _, oid := range oids {
		if oid == badOID {
			continue
		}
		require.Contains(t, results, oid)
	}

	impl := client.(*SNMPClientImpl)
	impl.mu.RLock()
	reconnects := impl.reconnects
	session := impl.session
	impl.mu.RUnlock()
	require.Equal(t, 0, reconnects, "PDU error must not tear down UDP session")
	require.NotNil(t, session)
	require.Equal(t, 1, session.Retries, "Retries must be restored after fallback")
}

func TestSNMPClientImplGet_V1NoSuchNameBinarySplitKeepsSessionAndSurvivingOIDs(t *testing.T) {
	oids := []string{
		".1.3.6.1.2.1.2.2.1.10.1",
		".1.3.6.1.2.1.2.2.1.10.2",
		".1.3.6.1.2.1.2.2.1.10.3",
		".1.3.6.1.2.1.2.2.1.10.4",
	}
	missingOID := ".1.3.6.1.2.1.2.2.1.10.3"

	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		for idx, v := range pkt.Variables {
			if v.Name == missingOID {
				return buildTestResponsePacket(pkt, gosnmp.NoSuchName, uint8(idx+1), pkt.Variables), false
			}
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			vars[i] = gosnmp.SnmpPDU{
				Name:  v.Name,
				Type:  gosnmp.Counter32,
				Value: uint(500 + i),
			}
		}
		return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
	})

	client, err := newSNMPClient(&Target{
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version1,
		Timeout:   Duration(200 * time.Millisecond),
		Retries:   2,
	})
	require.NoError(t, err)
	defer func() { _ = client.Close() }()

	results, getErr := client.Get(oids)
	require.Error(t, getErr)
	require.Len(t, results, 3)
	require.NotContains(t, results, missingOID)
	require.Contains(t, results, oids[0])
	require.Contains(t, results, oids[1])
	require.Contains(t, results, oids[3])

	// Verify session stayed open on the same source socket (no reconnect on PDU error).
	reqs := responder.getRequests()
	require.NotEmpty(t, reqs)
	firstSrc := reqs[0].srcAddr
	for _, req := range reqs {
		require.Equal(t, firstSrc, req.srcAddr)
	}

	impl := client.(*SNMPClientImpl)
	impl.mu.RLock()
	reconnects := impl.reconnects
	session := impl.session
	impl.mu.RUnlock()
	require.Equal(t, 0, reconnects)
	require.NotNil(t, session)
	require.Equal(t, 2, session.Retries)
}

func TestSNMPClientImplGet_SingleTimeoutOIDIsolatedWithZeroFallbackRetries(t *testing.T) {
	oids := []string{
		".1.3.6.1.2.1.31.1.1.1.6.1",
		".1.3.6.1.2.1.31.1.1.1.6.2",
		".1.3.6.1.2.1.31.1.1.1.6.3",
		".1.3.6.1.2.1.31.1.1.1.6.4",
	}
	hungOID := ".1.3.6.1.2.1.31.1.1.1.6.2"

	var hungLeafAttempts atomic.Int32
	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		for _, v := range pkt.Variables {
			if v.Name == hungOID {
				if len(pkt.Variables) == 1 {
					hungLeafAttempts.Add(1)
				}
				return nil, true // drop packet -> timeout
			}
		}

		vars := make([]gosnmp.SnmpPDU, len(pkt.Variables))
		for i, v := range pkt.Variables {
			vars[i] = gosnmp.SnmpPDU{
				Name:  v.Name,
				Type:  gosnmp.Counter64,
				Value: uint64(1000 + i),
			}
		}
		return buildTestResponsePacket(pkt, gosnmp.NoError, 0, vars), false
	})

	client, err := newSNMPClient(&Target{
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(60 * time.Millisecond),
		Retries:   2,
	})
	require.NoError(t, err)
	defer func() { _ = client.Close() }()

	results, getErr := client.Get(oids)
	require.Error(t, getErr)
	require.Len(t, results, 3)
	require.NotContains(t, results, hungOID)
	require.Contains(t, results, oids[0])
	require.Contains(t, results, oids[2])
	require.Contains(t, results, oids[3])

	// Fallback leaf probe must have Retries = 0 (exactly 1 UDP attempt for the hung leaf).
	require.Equal(t, int32(1), hungLeafAttempts.Load())

	impl := client.(*SNMPClientImpl)
	impl.mu.RLock()
	session := impl.session
	impl.mu.RUnlock()
	require.NotNil(t, session)
	require.Equal(t, 2, session.Retries, "Retries must be restored after fallback")
}

func TestSNMPClientImplGet_DeadHostAbortsAcrossMultipleChunksAfterTwoLeafTimeouts(t *testing.T) {
	const totalOIDs = gosnmp.MaxOids + 5
	oids := make([]string, totalOIDs)
	for i := 0; i < totalOIDs; i++ {
		oids[i] = fmt.Sprintf(".1.3.6.1.2.1.31.1.1.1.6.%d", i+1)
	}

	responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		return nil, true // completely unresponsive host
	})

	client, err := newSNMPClient(&Target{
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(40 * time.Millisecond),
		Retries:   1,
	})
	require.NoError(t, err)
	defer func() { _ = client.Close() }()

	results, getErr := client.Get(oids)
	require.Error(t, getErr)
	require.Nil(t, results)

	reqs := responder.getRequests()
	// Chunk 1 (60 OIDs) sends 1+1=2 packets (Retries=1), then binary split descends:
	// [0:30] (1), [0:15] (1), [0:7] (1), [0:3] (1), [0:1] (1, leaf 1), [1:2] (1, leaf 2 -> abort!).
	// Chunk 2 (5 OIDs) and remaining sub-chunks must NEVER be probed.
	for _, req := range reqs {
		for _, oid := range req.oids {
			require.NotEqual(t, oids[gosnmp.MaxOids], oid, "second MaxOids chunk must not be probed after dead-host abort")
		}
	}

	singleOIDRequests := 0
	for _, req := range reqs {
		if len(req.oids) == 1 {
			singleOIDRequests++
		}
	}
	require.Equal(t, 2, singleOIDRequests, "exactly 2 consecutive leaf timeouts before abort")
}

func TestSNMPClientImplGet_CloseDuringGetDoesNotReopenOrSplit(t *testing.T) {
	oids := []string{".1.3.6.1.2.1.31.1.1.1.6.1", ".1.3.6.1.2.1.31.1.1.1.6.2"}

	var impl atomic.Pointer[SNMPClientImpl]
	responder := startFakeUDPResponder(t, func(_ *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
		if c := impl.Load(); c != nil {
			_ = c.Close()
		}
		return nil, true
	})

	client, err := newSNMPClient(&Target{
		Host:      "127.0.0.1",
		Port:      responder.port,
		Community: "public",
		Version:   Version2c,
		Timeout:   Duration(40 * time.Millisecond),
		Retries:   1,
	})
	require.NoError(t, err)
	clientImpl, ok := client.(*SNMPClientImpl)
	require.True(t, ok)
	impl.Store(clientImpl)

	results, getErr := client.Get(oids)
	require.ErrorIs(t, getErr, ErrSNMPClientClosed)
	require.Nil(t, results)

	for _, req := range responder.getRequests() {
		require.Len(t, req.oids, len(oids), "a closed client must not split onto a reopened session")
	}

	clientImpl.mu.RLock()
	session := clientImpl.session
	reconnects := clientImpl.reconnects
	clientImpl.mu.RUnlock()
	require.Nil(t, session, "Get must not leave a reopened socket behind after Close")
	require.Equal(t, 0, reconnects)
}

func TestSNMPClientImplGet_ConcurrentCloseDuringSplitLeavesNoReopenedSession(t *testing.T) {
	oids := []string{
		".1.3.6.1.2.1.31.1.1.1.6.1",
		".1.3.6.1.2.1.31.1.1.1.6.2",
		".1.3.6.1.2.1.31.1.1.1.6.3",
		".1.3.6.1.2.1.31.1.1.1.6.4",
	}

	for iter := 0; iter < 15; iter++ {
		firstPacketSeen := make(chan struct{})
		var seenOnce sync.Once

		responder := startFakeUDPResponder(t, func(pkt *gosnmp.SnmpPacket) (*gosnmp.SnmpPacket, bool) {
			seenOnce.Do(func() { close(firstPacketSeen) })
			// Return GenErr to push Get immediately into splitAndFetchChunk -> reopenSessionUnlessClosed.
			return buildTestResponsePacket(pkt, gosnmp.GenErr, 1, pkt.Variables), false
		})

		client, err := newSNMPClient(&Target{
			Host:      "127.0.0.1",
			Port:      responder.port,
			Community: "public",
			Version:   Version2c,
			Timeout:   Duration(100 * time.Millisecond),
			Retries:   1,
		})
		require.NoError(t, err)
		clientImpl, ok := client.(*SNMPClientImpl)
		require.True(t, ok)

		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			_, _ = client.Get(oids)
		}()
		go func() {
			defer wg.Done()
			<-firstPacketSeen
			_ = client.Close()
		}()

		wg.Wait()

		clientImpl.mu.RLock()
		session := clientImpl.session
		clientImpl.mu.RUnlock()
		require.Nil(t, session, "iteration %d: concurrent Close during split must not leave a reopened session", iter)
	}
}

func TestSNMPClientImplGet_RememberLatestEngineUsesReplacedSession(t *testing.T) {
	// Verify rememberLatestEngine reads the latest open s.session rather than
	// an initial session that was replaced during Get error recovery.
	impl := &SNMPClientImpl{
		client: &gosnmp.GoSNMP{},
		target: &Target{Host: "192.0.2.10", Retries: 2},
	}

	initial := &gosnmp.GoSNMP{ContextEngineID: "old-engine"}
	impl.session = initial
	func() {
		defer impl.rememberLatestEngine()
		// Simulate handleError closing initial session and openSession creating a new one.
		impl.session = &gosnmp.GoSNMP{ContextEngineID: "latest-engine"}
	}()

	require.Equal(t, "latest-engine", impl.client.ContextEngineID)
}
