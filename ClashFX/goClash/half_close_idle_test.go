package main

import (
	"io"
	"net"
	"sync/atomic"
	"testing"
	"time"

	N "github.com/metacubex/mihomo/common/net"
)

const testIdleTimeout = 400 * time.Millisecond

func tcpPair(t *testing.T) (*net.TCPConn, *net.TCPConn) {
	t.Helper()
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	accepted := make(chan net.Conn, 1)
	go func() {
		conn, _ := listener.Accept()
		accepted <- conn
	}()
	dialed, err := net.Dial("tcp", listener.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	conn := <-accepted
	if conn == nil {
		t.Fatal("accept failed")
	}
	t.Cleanup(func() { _ = dialed.Close(); _ = conn.Close() })
	return dialed.(*net.TCPConn), conn.(*net.TCPConn)
}

type countingConn struct {
	net.Conn
	total *atomic.Int64
}

func (c countingConn) Read(b []byte) (int, error) {
	n, err := c.Conn.Read(b)
	c.total.Add(int64(n))
	return n, err
}

func (c countingConn) CloseWrite() error { return c.Conn.(*net.TCPConn).CloseWrite() }

// startRelay returns the program's end, the server's end and the relay's end.
func startRelay(t *testing.T) (*net.TCPConn, *net.TCPConn, <-chan struct{}) {
	program, inbound := tcpPair(t)
	outbound, server := tcpPair(t)
	var total atomic.Int64
	finished := make(chan struct{})
	go func() {
		N.RelayHalfCloseIdle(inbound, countingConn{outbound, &total}, total.Load, testIdleTimeout)
		close(finished)
	}()
	return program, server, finished
}

func TestHalfClosedRelayIsClosedWhenIdle(t *testing.T) {
	program, server, finished := startRelay(t)
	_ = program.CloseWrite()
	select {
	case <-finished:
	case <-time.After(5 * testIdleTimeout):
		t.Fatal("the server never closed and the relay kept waiting for it")
	}
	_ = server.SetReadDeadline(time.Now().Add(time.Second))
	if _, err := server.Read(make([]byte, 1)); err != io.EOF {
		t.Fatalf("server side: %v", err)
	}
}

func TestHalfClosedRelayKeepsAnActiveDownload(t *testing.T) {
	program, server, finished := startRelay(t)
	_ = program.CloseWrite()
	const chunks = 12
	go func() {
		for i := 0; i < chunks; i++ {
			time.Sleep(testIdleTimeout / 4)
			if _, err := server.Write([]byte("x")); err != nil {
				return
			}
		}
		_ = server.Close()
	}()
	_ = program.SetReadDeadline(time.Now().Add(20 * testIdleTimeout))
	data, err := io.ReadAll(program)
	if err != nil || len(data) != chunks {
		t.Fatalf("received %d of %d bytes: %v", len(data), chunks, err)
	}
	<-finished
}

func TestIdleRelayWithBothSidesOpenIsKept(t *testing.T) {
	program, server, finished := startRelay(t)
	select {
	case <-finished:
		t.Fatal("an idle connection that neither side closed was cut off")
	case <-time.After(3 * testIdleTimeout):
	}
	_ = program.Close()
	_ = server.Close()
	<-finished
}
