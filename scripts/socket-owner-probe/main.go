// Throwaway probe for the Enhanced Mode port handoff: does the UID that creates
// a listener decide who may rebind its port while old connections linger?
//
// Driven by scripts/verify-socket-owner-handoff.py on a disposable hosted
// runner. It uses net.Listen, like mihomo's inbound listener with TFO off.
package main

import (
	"bufio"
	"errors"
	"flag"
	"fmt"
	"net"
	"os"
	"syscall"
	"time"
)

func fatal(format string, args ...any) {
	fmt.Fprintf(os.Stderr, format+"\n", args...)
	os.Exit(2)
}

// listenAs creates and binds the listener under uid/gid, then restores root.
// uid < 0 keeps the current identity.
func listenAs(addr string, uid, gid int) (net.Listener, error) {
	if uid < 0 {
		return net.Listen("tcp", addr)
	}
	if os.Geteuid() != 0 {
		fatal("switching identity requires root")
	}
	previousGID := os.Getegid()
	if err := syscall.Setegid(gid); err != nil {
		fatal("setegid(%d): %v", gid, err)
	}
	if err := syscall.Seteuid(uid); err != nil {
		fatal("seteuid(%d): %v", uid, err)
	}
	listener, listenErr := net.Listen("tcp", addr)
	if err := syscall.Seteuid(0); err != nil {
		fatal("restore seteuid: %v", err)
	}
	if err := syscall.Setegid(previousGID); err != nil {
		fatal("restore setegid: %v", err)
	}
	return listener, listenErr
}

func commands() func() string {
	scanner := bufio.NewScanner(os.Stdin)
	return func() string {
		if !scanner.Scan() {
			os.Exit(3)
		}
		return scanner.Text()
	}
}

func main() {
	if len(os.Args) < 2 {
		fatal("usage: probe serve|client|probe [flags]")
	}
	mode := os.Args[1]
	flags := flag.NewFlagSet(mode, flag.ExitOnError)
	addr := flags.String("addr", "", "listen or dial address")
	uid := flags.Int("listen-uid", -1, "create the listener under this UID")
	gid := flags.Int("listen-gid", -1, "create the listener under this GID")
	_ = flags.Parse(os.Args[2:])
	next := commands()

	switch mode {
	case "serve":
		listener, err := listenAs(*addr, *uid, *gid)
		if err != nil {
			fatal("listen: %v", err)
		}
		// For a root server, confirm root privilege really came back.
		restored := "n/a"
		if *uid >= 0 {
			file, openErr := os.Open("/etc/sudoers")
			if openErr != nil || os.Geteuid() != 0 {
				fatal("root privilege not restored: euid=%d err=%v", os.Geteuid(), openErr)
			}
			file.Close()
			restored = "yes"
		}
		fmt.Printf("LISTEN %d euid=%d restored=%s\n", listener.Addr().(*net.TCPAddr).Port, os.Geteuid(), restored)
		conn, err := listener.Accept()
		if err != nil {
			fatal("accept: %v", err)
		}
		fmt.Println("ACCEPTED")
		if next() == "close" {
			conn.Close()
			listener.Close()
			fmt.Println("CLOSED")
			next()
		}
		// Exit without closing anything else: the kernel does it, as when the
		// core process is stopped.
		os.Exit(0)
	case "client":
		conn, err := net.DialTimeout("tcp", *addr, 5*time.Second)
		if err != nil {
			fatal("dial: %v", err)
		}
		fmt.Println("CONNECTED")
		next()
		conn.Close()
		fmt.Println("CLOSED")
	case "probe":
		listener, err := listenAs(*addr, *uid, *gid)
		switch {
		case err == nil:
			listener.Close()
			fmt.Println("OK")
		case errors.Is(err, syscall.EADDRINUSE):
			fmt.Println("EADDRINUSE")
		default:
			fmt.Printf("ERROR %v\n", err)
		}
	default:
		fatal("unknown mode %q", mode)
	}
}
