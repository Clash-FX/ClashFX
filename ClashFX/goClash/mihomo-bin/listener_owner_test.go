package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"

	"github.com/metacubex/mihomo/adapter/inbound"
	"golang.org/x/sys/unix"
)

const descriptorProbeFlag = "-clashfx-test-descriptors"

// The test binary stands in for the core when a provider starts its child.
func TestMain(m *testing.M) {
	if len(os.Args) > 1 && os.Args[1] == descriptorProbeFlag {
		os.Exit(probeInheritedDescriptors(os.Args[2:]))
	}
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
		{linkLocal(0, 1), "[fe80::1%lo0]:7890", true},
		{linkLocal(7, 1), "[fe80::1%en0]:7890", true},
		{linkLocal(0, 2), "[fe80::1%en0]:7890", false},
		{wildcard, "[fe80::1%en0]:7890", false},
		{loopback, "[fe80::1%en0]:7890", false},
		{&syscall.SockaddrInet4{Port: 7890, Addr: [4]byte{169, 254, 0, 1}}, "169.254.0.1:7890", true},
		{loopback, "169.254.0.1:7890", false},
	} {
		if err := matchListenerAddress(test.local, test.address); (err == nil) != test.want {
			t.Errorf("%#v against %s: %v", test.local, test.address, err)
		}
	}
}

func linkLocal(scope, last byte) syscall.Sockaddr {
	address := &syscall.SockaddrInet6{Port: 7890}
	address.Addr[0], address.Addr[1], address.Addr[3], address.Addr[15] = 0xfe, 0x80, scope, last
	return address
}

// probeInheritedDescriptors runs in a child. It discards what it inherited, then
// prints the count and any of the named descriptors still open across exec.
func probeInheritedDescriptors(names []string) int {
	discarded, err := discardInheritedDescriptors(listenerChildDescriptor)
	if err != nil {
		fmt.Println(err)
		return 1
	}
	remaining := []string{}
	for _, name := range names {
		descriptor, err := strconv.Atoi(name)
		if err != nil {
			return 2
		}
		flags, err := unix.FcntlInt(uintptr(descriptor), syscall.F_GETFD, 0)
		if err == nil && flags&syscall.FD_CLOEXEC == 0 {
			remaining = append(remaining, name)
		}
	}
	// Writing to the kept descriptor proves it survived.
	if _, err := syscall.Write(listenerChildDescriptor, []byte("kept")); err != nil {
		return 1
	}
	fmt.Printf("%d %v", discarded, remaining)
	return 0
}

func TestListenerOwnerDiscardsInheritedDescriptors(t *testing.T) {
	reader, writer, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	defer reader.Close()
	defer writer.Close()

	// Raw calls leave close-on-exec clear, like sing-tun's.
	var pipe [2]int
	if err := syscall.Pipe(pipe[:]); err != nil {
		t.Fatal(err)
	}
	socket, err := syscall.Socket(syscall.AF_UNIX, syscall.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	const high = 200
	if err := unix.Dup2(pipe[0], high); err != nil {
		t.Fatal(err)
	}
	leaked := []int{pipe[0], pipe[1], socket, high}
	arguments := []string{descriptorProbeFlag}
	for _, descriptor := range leaked {
		defer syscall.Close(descriptor)
		arguments = append(arguments, strconv.Itoa(descriptor))
	}

	executable, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	command := exec.Command(executable, arguments...)
	command.ExtraFiles = []*os.File{writer}
	output, err := command.Output()
	if err != nil {
		t.Fatalf("probe: %v %s", err, output)
	}
	var discarded int
	var remaining string
	if _, err := fmt.Sscan(string(output), &discarded, &remaining); err != nil {
		t.Fatalf("probe output %q: %v", output, err)
	}
	if discarded < len(leaked) || remaining != "[]" {
		t.Fatalf("discarded %d of %v, still open: %s", discarded, leaked, remaining)
	}
	kept := make([]byte, 4)
	if _, err := io.ReadFull(reader, kept); err != nil || string(kept) != "kept" {
		t.Fatalf("channel descriptor: %q %v", kept, err)
	}
}

func TestListenerOwnerRetriesOnlyOnTheNextApply(t *testing.T) {
	directory := t.TempDir()
	runs := filepath.Join(directory, "runs")
	failing := filepath.Join(directory, "failing")
	if err := os.WriteFile(failing, []byte("#!/bin/sh\necho run >> '"+runs+"'\nexit 1\n"), 0o700); err != nil {
		t.Fatal(err)
	}
	provider := newListenerSocketProvider(failing, nil)
	expectRuns := func(want int) {
		t.Helper()
		if _, err := provider("tcp", "127.0.0.1:0", false); err == nil {
			t.Fatal("a failing child returned a socket")
		}
		data, err := os.ReadFile(runs)
		if err != nil {
			t.Fatal(err)
		}
		if got := bytes.Count(data, []byte("run")); got != want {
			t.Fatalf("child ran %d times, want %d", got, want)
		}
	}
	expectRuns(1)
	expectRuns(1) // the same apply does not wait again
	inbound.BeginListenerApply()
	expectRuns(2)
	expectRuns(2)
}

// The tests below bind loopback ports; they run on CI.

func TestListenerOwnerRequiresListeningTCPSocket(t *testing.T) {
	socket, err := syscall.Socket(syscall.AF_INET, syscall.SOCK_STREAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	defer syscall.Close(socket)
	if err := syscall.Bind(socket, &syscall.SockaddrInet4{Addr: [4]byte{127, 0, 0, 1}}); err != nil {
		t.Fatal(err)
	}
	if err := checkListenerSocket(socket, "tcp", "127.0.0.1:0"); err == nil {
		t.Fatal("a bound socket that is not listening was accepted")
	}
	if err := syscall.Listen(socket, 1); err != nil {
		t.Fatal(err)
	}
	if err := checkListenerSocket(socket, "tcp", "127.0.0.1:0"); err != nil {
		t.Fatalf("a listening socket was refused: %v", err)
	}
}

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
