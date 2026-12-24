package main

import (
	"net/netip"
	"testing"
	"time"

	"github.com/stretchr/testify/require"
)

func TestDelayQuantiles(t *testing.T) {
	var h histogram

	require.Zero(t, h.quantile(0.5))

	for range 99 {
		h.add(time.Millisecond)
	}

	h.add(100 * time.Millisecond)

	require.InEpsilon(t, 1.0, h.quantile(0.5), 0.02)
	require.InEpsilon(t, 1.0, h.quantile(0.99), 0.02)
	require.InEpsilon(t, 100.0, h.quantile(1), 0.02)
}

// A packet counts for the step it was sent in, however late it arrives.
func TestLatePacketsCountForTheirStep(t *testing.T) {
	b := newBench(options{})
	step := b.nextStep()
	step.sent.Add(2)

	packet := []byte{0, 0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0}

	b.received(packet)
	require.InDelta(t, 50.0, step.lossPercent(), 0)

	later := b.nextStep()
	b.received(packet)
	b.received(packet[:4])

	require.Zero(t, step.lossPercent())
	require.Zero(t, later.received.Load())
}

func TestProcFiles(t *testing.T) {
	require.EqualValues(t, 12, sumDrops(`   sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode ref pointer drops
    1: 0100007F:C350 00000000:0000 07 00000000:00000000 00:00000000 00000000 10001        0 1 2 0000000000000000 5
    2: 0100007F:C351 00000000:0000 07 00000000:00000000 00:00000000 00000000 10001        0 2 2 0000000000000000 7
`))

	busy, steal, total := nodeCPU("cpu  100 0 50 800 40 0 5 5 9 9\ncpu0 1 1 1 1 1 1 1 1 1 1\n")
	require.InDelta(t, 160.0, busy, 0)
	require.InDelta(t, 5.0, steal, 0)
	require.InDelta(t, 1000.0, total, 0)
}

func TestParse(t *testing.T) {
	t.Setenv("TURN_SECRET", "invented")

	opts, err := parse([]string{"-server", "192.0.2.7:3478", "-media", "192.0.2.8", "-media-ports", "50000-50010", "-steps", "1,5"})
	require.NoError(t, err)
	require.Equal(t, "192.0.2.7:3478", opts.server)
	require.Equal(t, netip.MustParseAddr("192.0.2.8"), opts.media)
	require.Equal(t, []int{1, 5}, opts.steps)
	require.EqualValues(t, 50010, opts.portMax)
	require.Equal(t, "invented", opts.secret)

	_, err = parse([]string{"-media", "192.0.2.8", "-steps", "5,5"})
	require.ErrorIs(t, err, errSteps)
	_, err = parse([]string{"-media", "192.0.2.8", "-media-ports", "50010-50000"})
	require.ErrorIs(t, err, errMediaPorts)
	_, err = parse([]string{"-media", "192.0.2.8", "-size", "4"})
	require.ErrorIs(t, err, errLoadShape)
}
