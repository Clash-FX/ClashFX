#!/usr/bin/env python3
"""Let the external core supply proxy listening sockets from outside Mihomo.

Mihomo only gains a hook: HTTP, SOCKS, mixed and redir listeners ask a socket
provider first and bind in process when there is none or it fails. The in-app
core never installs a provider, so its behaviour is unchanged.
"""

from __future__ import annotations

import hashlib
import os
import pathlib
import stat
import subprocess

SOURCE_SHA256 = {
    "listener/http/server.go": "11abf03c6fb5fb65693eabe86f720693b0ff8b40671582fd23632b6e6a800f65",
    "listener/socks/tcp.go": "7b6bd10275d37b3bc51fc8d76a7a8b848421731ef99570d8f3f95392974f55be",
    "listener/socks/udp.go": "e4c54ef3e240f169c732db9d9c2cd908d9d2a7f7c62cb00c18e9bc0d30082e60",
    "listener/mixed/mixed.go": "e3c9d7b9cdeed8c36b04ca72de870ed8c3d07c780665294df4843732c83669a2",
    "listener/redir/tcp.go": "b5d5864387a6075efdc212ba4cf79eb07b9b7f4b9c1d8fda38f8bbeb0f8eb321",
}

REPLACEMENTS = {
    "listener/http/server.go": [
        ('l, err := inbound.Listen("tcp", config.Listen)',
         'l, err := inbound.ListenProxy("tcp", config.Listen)'),
    ],
    "listener/socks/tcp.go": [
        ('l, err := inbound.Listen("tcp", config.Listen)',
         'l, err := inbound.ListenProxy("tcp", config.Listen)'),
    ],
    "listener/socks/udp.go": [
        ('l, err := inbound.ListenPacket("udp", addr)',
         'l, err := inbound.ListenPacketProxy("udp", addr)'),
    ],
    "listener/mixed/mixed.go": [
        ('l, err := inbound.Listen("tcp", config.Listen)',
         'l, err := inbound.ListenProxy("tcp", config.Listen)'),
    ],
    "listener/redir/tcp.go": [
        ('l, err := net.Listen("tcp", addr)',
         'l, err := inbound.ListenProxyPlain("tcp", addr)'),
    ],
}

# Both entry points that recreate listeners: config apply and PATCH /configs.
# Earlier overlays already changed these files, so only their shape is checked.
APPLY_MARKS = {
    "hub/executor/executor.go": (
        "func updateListeners(general *config.General, listeners map[string]C.InboundListener, force bool) {\n",
        "func updateListeners(general *config.General, listeners map[string]C.InboundListener, force bool) {\n"
        "\tinbound.BeginListenerApply()\n",
    ),
    "hub/route/configs.go": (
        "listener.ReleaseChangedGlobalListeners(expectedPorts, listener.AllowLan(), listener.BindAddress())\n",
        "listener.ReleaseChangedGlobalListeners(expectedPorts, listener.AllowLan(), listener.BindAddress())\n"
        "inbound.BeginListenerApply()\n",
    ),
}

PROVIDER_SOURCE = '''package inbound

import (
	"net"
	"os"
	"sync/atomic"

	"github.com/metacubex/mihomo/component/keepalive"
	"github.com/metacubex/mihomo/log"
)

// SocketProvider returns an already bound (and, for TCP, listening) socket.
// The caller owns the returned file.
type SocketProvider func(network, address string, tfo bool) (*os.File, error)

var socketProvider atomic.Value

var listenerApply atomic.Uint64

// BeginListenerApply marks the start of one pass that may recreate listeners.
func BeginListenerApply() { listenerApply.Add(1) }

// ListenerApply identifies the current pass.
func ListenerApply() uint64 { return listenerApply.Load() }

// SetSocketProvider installs the provider for proxy listening sockets.
func SetSocketProvider(provider SocketProvider) {
	socketProvider.Store(provider)
}

func currentSocketProvider() SocketProvider {
	provider, _ := socketProvider.Load().(SocketProvider)
	return provider
}

// providedListener restores the accept-time keepalive policy that the
// in-process net.ListenConfig would have applied.
type providedListener struct{ net.Listener }

func (l providedListener) Accept() (net.Conn, error) {
	conn, err := l.Listener.Accept()
	if err != nil {
		return nil, err
	}
	if tcp, ok := conn.(*net.TCPConn); ok {
		if keepalive.DisableKeepAlive() {
			_ = tcp.SetKeepAlive(false)
		} else if keepalive.KeepAliveIdle() > 0 || keepalive.KeepAliveInterval() > 0 {
			keepalive.TCPKeepAlive(tcp)
		}
	}
	return conn, nil
}

func provide(network, address string, tfo bool, adopt func(*os.File) error) bool {
	provider := currentSocketProvider()
	if provider == nil {
		return false
	}
	resolved, err := preResolve(network, address)
	if err != nil {
		return false // the in-process path reports the same error
	}
	file, err := provider(network, resolved, tfo)
	if err == nil {
		err = adopt(file)
		_ = file.Close()
	}
	if err != nil {
		log.Warnln("Listener %s/%s keeps the core's own ownership: %s", address, network, err)
		return false
	}
	return true
}

func providedStream(network, address string, tfo bool) (listener net.Listener, ok bool) {
	ok = provide(network, address, tfo, func(file *os.File) error {
		adopted, err := net.FileListener(file)
		if err == nil {
			listener = providedListener{adopted}
		}
		return err
	})
	return
}

// ListenProxy is Listen for a proxy listener.
func ListenProxy(network, address string) (net.Listener, error) {
	if listener, ok := providedStream(network, address, Tfo()); ok {
		return listener, nil
	}
	return Listen(network, address)
}

// ListenProxyPlain is net.Listen for a proxy listener.
func ListenProxyPlain(network, address string) (net.Listener, error) {
	if listener, ok := providedStream(network, address, false); ok {
		return listener, nil
	}
	return net.Listen(network, address)
}

// ListenPacketProxy is ListenPacket for a proxy listener.
func ListenPacketProxy(network, address string) (net.PacketConn, error) {
	var conn net.PacketConn
	if provide(network, address, Tfo(), func(file *os.File) (err error) {
		conn, err = net.FilePacketConn(file)
		return
	}) {
		return conn, nil
	}
	return ListenPacket(network, address)
}
'''


def patch_listener_owner(root: pathlib.Path) -> None:
    root = pathlib.Path(root)
    patched: dict[pathlib.Path, str] = {}
    for relative, expected in SOURCE_SHA256.items():
        path = root / relative
        data = path.read_bytes()
        if hashlib.sha256(data).hexdigest() != expected:
            raise RuntimeError(f"Pinned proxy listener source changed: {relative}")
        source = data.decode()
        for old, new in REPLACEMENTS[relative]:
            if source.count(old) != 1:
                raise RuntimeError(f"Pinned proxy listener shape changed: {relative}")
            source = source.replace(old, new, 1)
        if relative == "listener/redir/tcp.go" and '"net"\n' not in source:
            raise RuntimeError("Pinned redir imports changed")
        patched[path] = source

    for relative, (old, new) in APPLY_MARKS.items():
        path = root / relative
        source = path.read_text()
        if source.count(old) != 1:
            raise RuntimeError(f"Pinned listener apply shape changed: {relative}")
        patched[path] = source.replace(old, new, 1)

    provider = root / "adapter/inbound/clashfx_socket_provider.go"
    if provider.exists():
        raise RuntimeError(f"Refusing to overwrite unexpected overlay file {provider}")
    patched[provider] = PROVIDER_SOURCE

    formatted = {
        path: subprocess.check_output(["gofmt"], input=source, text=True)
        for path, source in patched.items()
    }
    os.chmod(provider.parent, provider.parent.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
    for path, source in formatted.items():
        if path.exists():
            os.chmod(path, path.stat().st_mode | stat.S_IWUSR)
        path.write_text(source)
