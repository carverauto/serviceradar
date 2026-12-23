package turnrelay

import "sync/atomic"

// traffic counts one direction. The JSON form is in trafficStatus.
type traffic struct {
	packets, bytes atomic.Uint64
}

func (t *traffic) add(n int) {
	t.packets.Add(1)
	t.bytes.Add(uint64(n))
}

// socketCounters belong to one socket, so readers of different sockets do not
// contend for one cache line.
type socketCounters struct {
	in, out             traffic
	deniedIn, deniedOut atomic.Uint64
	sendErrors          atomic.Uint64
}

// socketTotals is a sum over sockets, and part of the status document.
type socketTotals struct {
	ReceiveDrops uint64 `json:"receive_drops"`
	PacketsIn    uint64 `json:"packets_in"`
	BytesIn      uint64 `json:"bytes_in"`
	PacketsOut   uint64 `json:"packets_out"`
	BytesOut     uint64 `json:"bytes_out"`
	SendErrors   uint64 `json:"send_errors"`
	DeniedIn     uint64 `json:"denied_in"`
	DeniedOut    uint64 `json:"denied_out"`
}

func (t *socketTotals) add(c *socketCounters, drops uint64) {
	t.ReceiveDrops += drops
	t.PacketsIn += c.in.packets.Load()
	t.BytesIn += c.in.bytes.Load()
	t.PacketsOut += c.out.packets.Load()
	t.BytesOut += c.out.bytes.Load()
	t.SendErrors += c.sendErrors.Load()
	t.DeniedIn += c.deniedIn.Load()
	t.DeniedOut += c.deniedOut.Load()
}

// bufferStatus compares what was asked for with what the kernel granted.
// Granted is 0 while it is unknown.
type bufferStatus struct {
	Requested int `json:"requested_bytes"`
	Granted   int `json:"granted_bytes"`
}
