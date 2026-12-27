"""Close a half-closed TCP relay once neither direction has moved for a while.

The pinned relay half-closes the other side on EOF and then waits with no limit,
so a server that never closes keeps the connection to the proxy node open long
after the program is done with it. Only the tunnel's relay changes; a relay with
both directions open is never touched.
"""
from __future__ import annotations

import hashlib
import os
import pathlib
import stat


RELAY_SOURCE_SHA256 = "2c9131023775ef83ca810fcab76f7a743f7e84d0b13ddd00b90ae07e677b438b"
TUNNEL_SOURCE_SHA256 = "1e48fbdff3551c8d0dcbe5265088c3b56db0b66eb9c7512af5aaa31e8e65af1b"

RELAY_WITH_IDLE_LIMIT = '''// Relay copies between left and right bidirectionally.
// like [bufio.CopyConn] but remove unneeded [context.Context] handle and the cost of [task.Group]
func Relay(leftConn, rightConn net.Conn) {
	relay(leftConn, rightConn, func() {})
}

// RelayHalfCloseIdle is Relay with a limit on the half-closed state: once one
// direction has ended, both sides are closed when activity stays unchanged for
// idleTimeout.
func RelayHalfCloseIdle(leftConn, rightConn net.Conn, activity func() int64, idleTimeout time.Duration) {
	done := make(chan struct{})
	defer close(done)
	var once sync.Once
	relay(leftConn, rightConn, func() {
		once.Do(func() {
			go closeWhenIdle(leftConn, rightConn, activity, idleTimeout, done)
		})
	})
}

func closeWhenIdle(leftConn, rightConn net.Conn, activity func() int64, idleTimeout time.Duration, done <-chan struct{}) {
	ticker := time.NewTicker(idleTimeout / 4)
	defer ticker.Stop()
	last, since := activity(), time.Now()
	for {
		select {
		case <-done:
			return
		case now := <-ticker.C:
			if current := activity(); current != last {
				last, since = current, now
			} else if now.Sub(since) >= idleTimeout {
				_ = leftConn.Close()
				_ = rightConn.Close()
				return
			}
		}
	}
}

func relay(leftConn, rightConn net.Conn, directionEnded func()) {
	defer func() {
		_ = leftConn.Close()
		_ = rightConn.Close()
	}()

	ch := make(chan struct{})
	go func() {
		_, err := bufio.Copy(leftConn, rightConn)
		directionEnded()
		if err == nil {
			_ = closeWrite(leftConn)
		} else {
			_ = leftConn.Close()
		}
		close(ch)
	}()

	_, err := bufio.Copy(rightConn, leftConn)
	directionEnded()
	if err == nil {
		_ = closeWrite(rightConn)
	} else {
		_ = rightConn.Close()
	}
	<-ch
}
'''

HANDLE_SOCKET = '''// halfCloseIdleTimeout is generous on purpose: a server may pause for a while
// before answering a program that has finished sending.
const halfCloseIdleTimeout = 60 * time.Second

func handleSocket(inbound, outbound net.Conn) {
	tracker, ok := outbound.(statistic.Tracker)
	if !ok {
		N.Relay(inbound, outbound)
		return
	}
	info := tracker.Info()
	N.RelayHalfCloseIdle(inbound, outbound, func() int64 {
		return info.UploadTotal.Load() + info.DownloadTotal.Load()
	}, halfCloseIdleTimeout)
}
'''


def _read_pinned(path: pathlib.Path, expected: str) -> str:
    data = path.read_bytes()
    if hashlib.sha256(data).hexdigest() != expected:
        raise RuntimeError(f"Pinned relay source changed: {path.name}; review the ClashFX overlay")
    return data.decode("utf-8")


def _replace_once(source: str, old: str, new: str) -> str:
    if source.count(old) != 1:
        raise RuntimeError("Pinned relay shape changed: " + old[:80])
    return source.replace(old, new, 1)


def _write(path: pathlib.Path, source: str) -> None:
    os.chmod(path, path.stat().st_mode | stat.S_IWUSR)
    path.write_text(source, encoding="utf-8")


def patch_half_close_idle(root: pathlib.Path) -> None:
    relay_path = pathlib.Path(root) / "common/net/sing.go"
    relay_source = _read_pinned(relay_path, RELAY_SOURCE_SHA256)
    start = relay_source.index("// Relay copies between left and right")
    relay_source = relay_source[:start] + RELAY_WITH_IDLE_LIMIT
    relay_source = _replace_once(relay_source, '\t"net"\n', '\t"net"\n\t"sync"\n\t"time"\n')
    _write(relay_path, relay_source)

    tunnel_path = pathlib.Path(root) / "tunnel/connection.go"
    tunnel_source = _read_pinned(tunnel_path, TUNNEL_SOURCE_SHA256)
    tunnel_source = _replace_once(
        tunnel_source,
        "func handleSocket(inbound, outbound net.Conn) {\n\tN.Relay(inbound, outbound)\n}\n",
        HANDLE_SOCKET,
    )
    tunnel_source = _replace_once(
        tunnel_source,
        '\t"github.com/metacubex/mihomo/log"\n',
        '\t"github.com/metacubex/mihomo/log"\n\t"github.com/metacubex/mihomo/tunnel/statistic"\n',
    )
    _write(tunnel_path, tunnel_source)
