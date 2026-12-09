package companion

import (
	"context"
	"errors"
	"net"
	"sync/atomic"
	"testing"
	"time"
)

func startProbeResponder(t *testing.T, peer Peer) int {
	t.Helper()
	c, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	r := &responder{
		peer:  func() Peer { return peer },
		conns: []net.PacketConn{c},
	}
	r.wg.Add(1)
	go r.serveProbe(c)
	t.Cleanup(r.close)
	return c.LocalAddr().(*net.UDPAddr).Port
}

func TestProbeHostUnicast(t *testing.T) {
	want := Peer{ID: "desk-1", Name: "书房 PC", Version: Version, Port: 54321}
	probePort := startProbeResponder(t, want)

	got, err := probeHostPort(context.Background(), "127.0.0.1", probePort, time.Second)
	if err != nil {
		t.Fatalf("probeHostPort: %v", err)
	}
	if got.ID != want.ID || got.Name != want.Name || got.Port != want.Port || got.Host != "127.0.0.1" {
		t.Fatalf("got %+v, want %+v on 127.0.0.1", got, want)
	}

	// Unreachable port times out with ErrProbeTimeout.
	unused, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	deadPort := unused.LocalAddr().(*net.UDPAddr).Port
	unused.Close()

	_, err = probeHostPort(context.Background(), "127.0.0.1", deadPort, 150*time.Millisecond)
	if !errors.Is(err, ErrProbeTimeout) {
		t.Fatalf("unreachable probe err = %v, want ErrProbeTimeout", err)
	}
}

func TestDiscoverFallsBackToUnicastWhenBroadcastBlocked(t *testing.T) {
	want := Peer{ID: "desk-5g", Name: "客厅 5G 电脑", Version: Version, Port: 51234}
	probePort := startProbeResponder(t, want)

	var unicastCalls atomic.Int32
	peers, err := discoverWith(
		context.Background(),
		450*time.Millisecond,
		probePort,
		nil, // broadcast dropped by 5G Wi-Fi router
		func() []net.IP {
			unicastCalls.Add(1)
			return []net.IP{net.IPv4(127, 0, 0, 1)}
		},
		false, // mDNS dropped as well
	)
	if err != nil {
		t.Fatalf("discoverWith: %v", err)
	}
	if unicastCalls.Load() == 0 {
		t.Fatal("expected unicast fallback to run when broadcast gets no reply")
	}
	if len(peers) != 1 || peers[0].ID != want.ID || peers[0].Port != want.Port {
		t.Fatalf("peers = %+v, want %+v", peers, want)
	}

	// When broadcast succeeds immediately, unicast fallback must stay idle.
	var fallbackAfterBroadcast atomic.Int32
	peers, err = discoverWith(
		context.Background(),
		350*time.Millisecond,
		probePort,
		[]net.IP{net.IPv4(127, 0, 0, 1)},
		func() []net.IP {
			fallbackAfterBroadcast.Add(1)
			return []net.IP{net.IPv4(127, 0, 0, 1)}
		},
		false,
	)
	if err != nil {
		t.Fatalf("discoverWith broadcast: %v", err)
	}
	if len(peers) != 1 || peers[0].ID != want.ID {
		t.Fatalf("broadcast peers = %+v, want %+v", peers, want)
	}
	if fallbackAfterBroadcast.Load() != 0 {
		t.Fatalf("unicast fallback ran %d times even though broadcast succeeded", fallbackAfterBroadcast.Load())
	}
}

func TestSubnetUnicastTargetsAndRankLANIPs(t *testing.T) {
	mustCIDR := func(s string) *net.IPNet {
		ip, ipNet, err := net.ParseCIDR(s)
		if err != nil {
			t.Fatal(err)
		}
		ipNet.IP = ip
		return ipNet
	}

	nets := []*net.IPNet{
		mustCIDR("127.0.0.1/8"),      // loopback: ignored
		mustCIDR("169.254.10.2/16"),  // link-local: ignored
		mustCIDR("8.8.8.8/24"),       // public: ignored
		mustCIDR("10.0.0.5/16"),      // broader than /24: ignored
		mustCIDR("172.18.0.1/24"),    // 3rd priority
		mustCIDR("10.20.30.4/24"),    // 2nd priority
		mustCIDR("192.168.31.88/24"), // 1st priority
		mustCIDR("192.168.31.99/24"), // duplicate subnet: deduplicated
	}
	targets := subnetUnicastTargets(nets, maxUnicastSubnets)
	// 2 subnets (/24 each) -> (254 - 1 self) * 2 = 506 targets.
	if len(targets) != 506 {
		t.Fatalf("len(targets) = %d, want 506", len(targets))
	}
	has := map[string]bool{}
	for _, ip := range targets {
		has[ip.String()] = true
	}
	if !has["192.168.31.1"] || !has["192.168.31.254"] || has["192.168.31.88"] || has["192.168.31.0"] || has["192.168.31.255"] {
		t.Fatalf("unexpected 192.168.31.0/24 targets")
	}
	if !has["10.20.30.1"] || has["10.20.30.4"] {
		t.Fatalf("expected 10.20.30.0/24 as second subnet")
	}
	if has["172.18.0.2"] {
		t.Fatalf("3rd subnet should be capped by maxUnicastSubnets=%d", maxUnicastSubnets)
	}

	ranked := rankLANIPs([]net.IP{
		net.ParseIP("169.254.1.2"),
		net.ParseIP("127.0.0.1"),
		net.ParseIP("172.24.0.1"),
		net.ParseIP("10.0.0.9"),
		net.ParseIP("192.168.31.88"),
		net.ParseIP("192.168.31.88"),
		net.ParseIP("1.1.1.1"),
	})
	wantRanked := []string{"192.168.31.88", "10.0.0.9", "172.24.0.1"}
	if len(ranked) != len(wantRanked) {
		t.Fatalf("ranked = %v, want %v", ranked, wantRanked)
	}
	for i := range wantRanked {
		if ranked[i] != wantRanked[i] {
			t.Fatalf("ranked = %v, want %v", ranked, wantRanked)
		}
	}
}
