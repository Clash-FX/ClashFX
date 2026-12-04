package main

import (
	"errors"
	"net"
	"os"
	"strconv"
	"syscall"
	"testing"

	"github.com/metacubex/mihomo/adapter/inbound"
)

// The test binary stands in for the core when a provider starts its child.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == listenerChildFlag {
		os.Exit(runListenerChild(os.Args[2:]))
	}
	os.Exit(m.Run())
}

func TestListenerOwnerRequiresRootCoreAndUnprivilegedUser(t *testing.T) {
	cases := []struct {
		uid, gid string
		euid     int
		want     bool
	}{
		{"501", "20", 0, true},
		{"501", "20", 501, false},
		{"0", "0", 0, false},
		{"", "20", 0, false},
		{"501", "", 0, false},
		{"-2", "20", 0, false},
		{"501x", "20", 0, false},
		{"4294967295", "20", 0, false},
	}
	for _, test := range cases {
		env := map[string]string{listenerOwnerUIDKey: test.uid, listenerOwnerGIDKey: test.gid}
		owner := listenerOwner(func(key string) string { return env[key] }, test.euid)
		if (owner != nil) != test.want {
			t.Errorf("uid=%q gid=%q euid=%d: owner=%v", test.uid, test.gid, test.euid, owner)
		}
		if owner != nil && (owner.Uid != 501 || owner.Gid != 20 || len(owner.Groups) != 1 || owner.Groups[0] != 20) {
			t.Errorf("unexpected credential %+v", owner)
		}
	}
}

func TestMatchListenerAddress(t *testing.T) {
	loopback := &syscall.SockaddrInet4{Port: 7890, Addr: [4]byte{127, 0, 0, 1}}
	wildcard := &syscall.SockaddrInet6{Port: 7890}
	for _, test := range []struct {
		local   syscall.Sockaddr
		address string
		want    bool
	}{
		{loopback, "127.0.0.1:7890", true},
		{loopback, "127.0.0.1:0", true},
		{loopback, "127.0.0.1:7891", false},
		{loopback, "127.0.0.2:7890", false},
		{loopback, ":7890", false},
		{wildcard, ":7890", true},
		{wildcard, "0.0.0.0:7890", true},
		{wildcard, "[::]:7890", true},
		{wildcard, "127.0.0.1:7890", false},
		{&syscall.SockaddrUnix{Name: "x"}, ":7890", false},
	} {
		if err := matchListenerAddress(test.local, test.address); (err == nil) != test.want {
			t.Errorf("%#v against %s: %v", test.local, test.address, err)
		}
	}
}

// The tests below bind loopback ports; they run on CI.

func testProvider(t *testing.T) func(string, string, bool) (*os.File, error) {
	t.Helper()
	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	return newListenerSocketProvider(executable, nil)
}

func TestProvidedListenersServeTCPAndUDP(t *testing.T) {
	inbound.SetSocketProvider(testProvider(t))
	defer inbound.SetSocketProvider(nil)

	for _, listen := range []func(string, string) (net.Listener, error){inbound.ListenProxy, inbound.ListenProxyPlain} {
		listener, err := listen("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		if _, direct := listener.(*net.TCPListener); direct {
			t.Fatal("listener was bound in process instead of by the provider")
		}
		accepted := make(chan error, 1)
		go func() {
			conn, err := listener.Accept()
			if err == nil {
				_, err = conn.Write([]byte("ok"))
				_ = conn.Close()
			}
			accepted <- err
		}()
		client, err := net.Dial("tcp", listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		reply := make([]byte, 2)
		if _, err := client.Read(reply); err != nil || string(reply) != "ok" {
			t.Fatalf("reply %q: %v", reply, err)
		}
		_ = client.Close()
		if err := <-accepted; err != nil {
			t.Fatal(err)
		}
		address := listener.Addr().String()
		if err := listener.Close(); err != nil {
			t.Fatal(err)
		}
		// No other process may keep the listener open after Close.
		if conn, err := net.Dial("tcp", address); err == nil {
			_ = conn.Close()
			t.Fatal("listener still accepts after Close")
		}
	}

	server, err := inbound.ListenPacketProxy("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	client, err := net.Dial("udp", server.LocalAddr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	if _, err := client.Write([]byte("ping")); err != nil {
		t.Fatal(err)
	}
	data := make([]byte, 16)
	count, _, err := server.ReadFrom(data)
	if err != nil || string(data[:count]) != "ping" {
		t.Fatalf("datagram %q: %v", data[:count], err)
	}
}

func TestRefusedBindKeepsProviderAvailable(t *testing.T) {
	held, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer held.Close()
	provider := testProvider(t)

	_, err = provider("tcp", held.Addr().String(), false)
	var refused listenerBindError
	if !errors.As(err, &refused) {
		t.Fatalf("want a bind refusal, got %v", err)
	}
	file, err := provider("tcp", "127.0.0.1:0", false)
	if err != nil {
		t.Fatalf("provider was disabled by a refused bind: %v", err)
	}
	_ = file.Close()
}

func TestFailedOwnerProcessFallsBackInProcess(t *testing.T) {
	provider := newListenerSocketProvider("/usr/bin/false", nil)
	inbound.SetSocketProvider(provider)
	defer inbound.SetSocketProvider(nil)

	for attempt := 0; attempt < 2; attempt++ {
		listener, err := inbound.ListenProxy("tcp", "127.0.0.1:0")
		if err != nil {
			t.Fatal(err)
		}
		port := listener.Addr().(*net.TCPAddr).Port
		if _, direct := listener.(*net.TCPListener); !direct {
			t.Fatalf("attempt %d did not fall back (port %s)", attempt, strconv.Itoa(port))
		}
		_ = listener.Close()
	}
}
