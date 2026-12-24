package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"net/netip"
	"sync"
	"syscall"
	"time"

	"github.com/carverauto/serviceradar/go/internal/turnclient"
)

const (
	loaderBuffer   = 8 << 20
	requestTimeout = 5 * time.Second
	retransmit     = 500 * time.Millisecond
	credentialLife = time.Hour
	channelNumber  = 0x4001
	allocationLife = 10 * time.Minute
	// refreshEvery is below the shortest lifetime the relay grants a
	// permission, five minutes.
	refreshEvery = 2 * time.Minute

	// The media server's pacer sends 8 packets at once and then a tenth of the
	// frame every 5 ms.
	paceBurst    = 8
	paceShare    = 10
	paceInterval = 5 * time.Millisecond
)

var (
	errStopped     = errors.New("stopped")
	errNoMediaPort = errors.New("no free media port")
)

// viewer is one browser and the media socket that feeds it.
type viewer struct {
	bench   *bench
	browser *turnclient.Client
	media   *net.UDPConn
	source  netip.AddrPort
	relayed netip.AddrPort
	stop    chan struct{}
	stopped chan struct{}
	renewal sync.WaitGroup
}

func restCredential(secret string, number int) (username, password string) {
	username = fmt.Sprintf("%d:bench-%d", time.Now().Add(credentialLife).Unix(), number)
	mac := hmac.New(sha1.New, []byte(secret))
	mac.Write([]byte(username))

	return username, base64.StdEncoding.EncodeToString(mac.Sum(nil))
}

func (b *bench) newViewer(ctx context.Context, number int) (*viewer, error) {
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()

	media, source, err := b.openMedia(ctx, number)
	if err != nil {
		return nil, err
	}

	server, err := net.ResolveUDPAddr("udp", b.opts.server)
	if err != nil {
		return nil, errors.Join(err, media.Close())
	}

	conn, err := new(net.ListenConfig).ListenPacket(ctx, "udp", net.JoinHostPort(b.opts.media.String(), "0"))
	if err != nil {
		return nil, errors.Join(err, media.Close())
	}

	if udp, ok := conn.(*net.UDPConn); ok {
		_ = udp.SetReadBuffer(loaderBuffer)
	}

	username, password := restCredential(b.opts.secret, number)
	browser := turnclient.New(conn, server, turnclient.Config{
		Username: username, Password: password, Retransmit: retransmit, OnData: b.received,
	})

	relayed, err := browser.Allocate(ctx)
	if err == nil {
		err = browser.Bind(ctx, channelNumber, source)
	}

	if err != nil {
		return nil, errors.Join(err, browser.Close(), media.Close())
	}

	return &viewer{
		bench: b, browser: browser, media: media, source: source, relayed: relayed,
		stop: make(chan struct{}), stopped: make(chan struct{}),
	}, nil
}

// openMedia binds a port of the media range, as a media pod does per viewer.
func (b *bench) openMedia(ctx context.Context, number int) (*net.UDPConn, netip.AddrPort, error) {
	size := int(b.opts.portMax) - int(b.opts.portMin) + 1

	for offset := range size {
		source := netip.AddrPortFrom(b.opts.media, b.opts.portMin+uint16((number+offset)%size))

		conn, err := new(net.ListenConfig).ListenPacket(ctx, "udp", source.String())
		if errors.Is(err, syscall.EADDRINUSE) {
			continue
		}

		if err != nil {
			return nil, netip.AddrPort{}, err
		}

		if udp, ok := conn.(*net.UDPConn); ok {
			return udp, source, nil
		}
	}

	return nil, netip.AddrPort{}, errNoMediaPort
}

// play sends frames until the viewer closes. Viewers with the same phase send
// their keyframes in the same instant.
func (v *viewer) play(phase time.Duration) {
	defer close(v.stopped)

	opts := v.bench.opts
	packet := make([]byte, opts.size)
	next := time.Now().Truncate(time.Second).Add(time.Second + phase)
	refreshed := time.Now()

	for frame := 0; ; frame++ {
		select {
		case <-v.stop:
			return
		case <-time.After(time.Until(next)):
		}

		packets := opts.frame
		if frame%opts.fps == 0 {
			packets = opts.keyframe
		}

		v.sendFrame(packet, packets)

		next = next.Add(time.Second / time.Duration(opts.fps))

		if time.Since(refreshed) > refreshEvery {
			refreshed = time.Now()

			v.renewal.Go(v.refresh)
		}
	}
}

func (v *viewer) sendFrame(packet []byte, packets int) {
	id := v.bench.current.Load()
	step := v.bench.stepCounters(id)
	share := max(paceBurst, (packets+paceShare-1)/paceShare)

	for i := range packets {
		if v.bench.opts.pace && i >= paceBurst && (i-paceBurst)%share == 0 {
			time.Sleep(paceInterval)
		}

		binary.BigEndian.PutUint32(packet, id)
		binary.BigEndian.PutUint64(packet[4:], uint64(time.Since(v.bench.started)))

		if _, err := v.media.WriteToUDPAddrPort(packet, v.relayed); err != nil {
			step.sendErrors.Add(1)
		}
	}

	step.sent.Add(uint64(packets))
}

// refresh keeps the allocation alive. A failure shows up as loss.
func (v *viewer) refresh() {
	ctx, cancel := context.WithTimeout(context.Background(), requestTimeout)
	defer cancel()

	_ = v.browser.Refresh(ctx, allocationLife)
	_ = v.browser.Bind(ctx, channelNumber, v.source)
}

func (v *viewer) close() {
	close(v.stop)
	<-v.stopped
	v.renewal.Wait()

	ctx, cancel := context.WithTimeout(context.Background(), requestTimeout)
	defer cancel()

	_ = v.browser.Refresh(ctx, 0)
	_ = v.browser.Close()
	_ = v.media.Close()
}
