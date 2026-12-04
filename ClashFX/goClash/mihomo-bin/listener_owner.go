package main

// A root core's listening sockets, and every connection they accept, carry
// root's credential. After the core exits, their lingering endpoints stop the
// user's in-app core from rebinding the proxy ports for up to a minute.
//
// Darwin records the credential of the process that creates a socket. Changing
// this process's effective UID would also affect concurrent TUN and route work
// (setuid is process-wide), so a short-lived child running as the user creates
// and binds each socket and passes it back over a socketpair.

import (
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/exec"
	"strconv"
	"sync/atomic"
	"syscall"
	"time"

	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/tfo-go"
)

const (
	listenerChildFlag    = "-clashfx-bind-listener"
	listenerOwnerUIDKey  = "CLASHFX_LISTENER_UID"
	listenerOwnerGIDKey  = "CLASHFX_LISTENER_GID"
	listenerChildTimeout = 3 * time.Second
	// The socketpair end is the child's first inherited descriptor.
	listenerChildDescriptor = 3
	listenerReplySocket     = 'S'
	listenerReplyError      = 'E'
)

// listenerBindError means the child ran and the bind itself was refused.
type listenerBindError string

func (e listenerBindError) Error() string { return "bind as listener owner: " + string(e) }

// listenerOwner returns the credential the helper asked for. Only a root core
// can honour it, and root is never an owner.
func listenerOwner(getenv func(string) string, euid int) *syscall.Credential {
	if euid != 0 {
		return nil
	}
	uid, uidErr := strconv.ParseUint(getenv(listenerOwnerUIDKey), 10, 31)
	gid, gidErr := strconv.ParseUint(getenv(listenerOwnerGIDKey), 10, 31)
	if uidErr != nil || gidErr != nil || uid == 0 {
		return nil
	}
	return &syscall.Credential{Uid: uint32(uid), Gid: uint32(gid), Groups: []uint32{uint32(gid)}}
}

// newListenerSocketProvider asks executable, run under credential, for bound
// sockets. A child that cannot run is not retried: listeners are created while
// the config is being applied, and repeated timeouts would stall it.
func newListenerSocketProvider(executable string, credential *syscall.Credential) func(string, string, bool) (*os.File, error) {
	var unavailable atomic.Bool
	return func(network, address string, fastOpen bool) (*os.File, error) {
		if unavailable.Load() {
			return nil, errors.New("listener owner process is unavailable")
		}
		file, err := requestListenerSocket(executable, credential, network, address, fastOpen)
		var refused listenerBindError
		if err != nil && !errors.As(err, &refused) {
			unavailable.Store(true)
			log.Warnln("Listener owner process failed: %s", err)
		}
		return file, err
	}
}

func listenerSocketPair() (parent, child *os.File, err error) {
	syscall.ForkLock.RLock()
	defer syscall.ForkLock.RUnlock()
	pair, err := syscall.Socketpair(syscall.AF_UNIX, syscall.SOCK_STREAM, 0)
	if err != nil {
		return nil, nil, err
	}
	syscall.CloseOnExec(pair[0])
	syscall.CloseOnExec(pair[1])
	return os.NewFile(uintptr(pair[0]), "listener-parent"), os.NewFile(uintptr(pair[1]), "listener-child"), nil
}

func requestListenerSocket(executable string, credential *syscall.Credential, network, address string, fastOpen bool) (*os.File, error) {
	parentEnd, childEnd, err := listenerSocketPair()
	if err != nil {
		return nil, err
	}
	channel, err := net.FileConn(parentEnd)
	_ = parentEnd.Close()
	if err != nil {
		_ = childEnd.Close()
		return nil, err
	}

	ctx, cancel := context.WithTimeout(context.Background(), listenerChildTimeout)
	defer cancel()
	command := exec.CommandContext(ctx, executable, listenerChildFlag, network, address, strconv.FormatBool(fastOpen))
	command.Env = []string{}
	command.Dir = "/"
	command.ExtraFiles = []*os.File{childEnd}
	if credential != nil {
		command.SysProcAttr = &syscall.SysProcAttr{Credential: credential}
	}
	err = command.Start()
	_ = childEnd.Close()
	if err != nil {
		_ = channel.Close()
		return nil, fmt.Errorf("start listener owner process: %w", err)
	}
	defer func() {
		// Closing the channel releases the child, which waits until the
		// descriptor it sent has been received.
		_ = channel.Close()
		_ = command.Wait()
	}()

	file, err := receiveListenerSocket(channel.(*net.UnixConn))
	if err != nil {
		return nil, err
	}
	// The child runs as the user, so treat what it sends as untrusted.
	if err := checkListenerSocket(int(file.Fd()), network, address); err != nil {
		_ = file.Close()
		return nil, err
	}
	return file, nil
}

func receiveListenerSocket(channel *net.UnixConn) (*os.File, error) {
	if err := channel.SetDeadline(time.Now().Add(listenerChildTimeout)); err != nil {
		return nil, err
	}
	data := make([]byte, 512)
	control := make([]byte, syscall.CmsgSpace(4))
	raw, err := channel.SyscallConn()
	if err != nil {
		return nil, err
	}
	var count, controlCount int
	var receiveErr error
	// Forks are held off only for the non-blocking receive, until the
	// descriptor is close-on-exec. Darwin sockets and accepts share ForkLock, so
	// holding it while waiting for the child would stall new connections.
	err = raw.Read(func(socket uintptr) bool {
		syscall.ForkLock.RLock()
		defer syscall.ForkLock.RUnlock()
		for {
			count, controlCount, _, _, receiveErr = syscall.Recvmsg(int(socket), data, control, 0)
			if receiveErr != syscall.EINTR {
				break
			}
		}
		if receiveErr == syscall.EAGAIN {
			return false
		}
		if receiveErr == nil {
			markCloseOnExec(control[:controlCount])
		}
		return true
	})
	if err == nil {
		err = receiveErr
	}
	if err != nil {
		// The buffers hold nothing to interpret.
		count, controlCount = 0, 0
	}
	descriptors := receivedDescriptors(control[:controlCount])
	if err == nil && count > 0 && data[0] == listenerReplySocket && len(descriptors) == 1 {
		return os.NewFile(uintptr(descriptors[0]), "owned-listener"), nil
	}
	for _, descriptor := range descriptors {
		_ = syscall.Close(descriptor)
	}
	if err != nil {
		return nil, fmt.Errorf("read from listener owner process: %w", err)
	}
	if count > 0 && data[0] == listenerReplyError {
		return nil, listenerBindError(data[1:count])
	}
	return nil, errors.New("listener owner process sent no socket")
}

func receivedDescriptors(control []byte) (descriptors []int) {
	messages, err := syscall.ParseSocketControlMessage(control)
	if err != nil {
		return nil
	}
	for index := range messages {
		if rights, err := syscall.ParseUnixRights(&messages[index]); err == nil {
			descriptors = append(descriptors, rights...)
		}
	}
	return descriptors
}

func markCloseOnExec(control []byte) {
	for _, descriptor := range receivedDescriptors(control) {
		syscall.CloseOnExec(descriptor)
	}
}

// checkListenerSocket accepts only an unconnected inet socket of the requested
// type, bound to the requested endpoint.
func checkListenerSocket(descriptor int, network, address string) error {
	wantType := syscall.SOCK_STREAM
	if len(network) >= 3 && network[:3] == "udp" {
		wantType = syscall.SOCK_DGRAM
	}
	socketType, err := syscall.GetsockoptInt(descriptor, syscall.SOL_SOCKET, syscall.SO_TYPE)
	if err != nil || socketType != wantType {
		return errors.New("received descriptor is not the requested socket type")
	}
	local, err := syscall.Getsockname(descriptor)
	if err != nil {
		return fmt.Errorf("received socket has no address: %w", err)
	}
	if err := matchListenerAddress(local, address); err != nil {
		return err
	}
	if _, err := syscall.Getpeername(descriptor); err == nil {
		return errors.New("received socket is already connected")
	}
	return nil
}

func matchListenerAddress(local syscall.Sockaddr, address string) error {
	host, portText, err := net.SplitHostPort(address)
	if err != nil {
		return err
	}
	port, err := strconv.ParseUint(portText, 10, 16)
	if err != nil {
		return err
	}
	var boundIP net.IP
	var boundPort int
	switch value := local.(type) {
	case *syscall.SockaddrInet4:
		boundIP, boundPort = net.IP(value.Addr[:]), value.Port
	case *syscall.SockaddrInet6:
		boundIP, boundPort = net.IP(value.Addr[:]), value.Port
	default:
		return errors.New("received socket is not an inet socket")
	}
	if port != 0 && boundPort != int(port) {
		return fmt.Errorf("received socket is bound to port %d, not %d", boundPort, port)
	}
	if index := lastIndexByte(host, '%'); index >= 0 {
		host = host[:index]
	}
	wanted := net.ParseIP(host)
	if wanted == nil && host != "" {
		return fmt.Errorf("listener host %q is not an address", host)
	}
	if wanted == nil || wanted.IsUnspecified() {
		if !boundIP.IsUnspecified() {
			return errors.New("received socket is not bound to the wildcard address")
		}
		return nil
	}
	// A link-local IPv6 name may carry its scope inside the address on Darwin.
	if !wanted.Equal(boundIP) && !wanted.IsLinkLocalUnicast() {
		return fmt.Errorf("received socket is bound to %s, not %s", boundIP, wanted)
	}
	return nil
}

func lastIndexByte(text string, value byte) int {
	for index := len(text) - 1; index >= 0; index-- {
		if text[index] == value {
			return index
		}
	}
	return -1
}

// runListenerChild binds one socket with the same net defaults the core would
// use, sends it to the parent and exits.
func runListenerChild(args []string) int {
	if len(args) != 3 {
		return 2
	}
	fastOpen, err := strconv.ParseBool(args[2])
	if err != nil {
		return 2
	}
	file, err := bindListenerSocket(args[0], args[1], fastOpen)
	if err != nil {
		reply := append([]byte{listenerReplyError}, err.Error()...)
		if len(reply) > 512 {
			reply = reply[:512]
		}
		if err := syscall.Sendmsg(listenerChildDescriptor, reply, nil, nil, 0); err != nil {
			return 1
		}
	} else {
		rights := syscall.UnixRights(int(file.Fd()))
		if err := syscall.Sendmsg(listenerChildDescriptor, []byte{listenerReplySocket}, rights, nil, 0); err != nil {
			return 1
		}
	}
	channel := os.NewFile(listenerChildDescriptor, "listener-channel")
	_, _ = io.Copy(io.Discard, channel)
	return 0
}

func bindListenerSocket(network, address string, fastOpen bool) (*os.File, error) {
	config := tfo.ListenConfig{DisableTFO: !fastOpen}
	switch network {
	case "tcp", "tcp4", "tcp6":
		listener, err := config.Listen(context.Background(), network, address)
		if err != nil {
			return nil, err
		}
		filer, ok := listener.(interface{ File() (*os.File, error) })
		if !ok {
			return nil, fmt.Errorf("listener %T has no descriptor", listener)
		}
		return filer.File()
	case "udp", "udp4", "udp6":
		conn, err := config.ListenPacket(context.Background(), network, address)
		if err != nil {
			return nil, err
		}
		filer, ok := conn.(interface{ File() (*os.File, error) })
		if !ok {
			return nil, fmt.Errorf("packet listener %T has no descriptor", conn)
		}
		return filer.File()
	default:
		return nil, fmt.Errorf("unsupported listener network %q", network)
	}
}
