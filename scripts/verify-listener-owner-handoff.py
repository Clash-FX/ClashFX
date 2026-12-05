#!/usr/bin/env python3
"""GitHub-hosted check that closing a root core leaves its proxy ports free.

Runs as the unprivileged runner user. The core is started with sudo, as the
Helper starts it, busy proxy connections are left half-open across its exit, and
the same user then rebinds the ports and runs the app's own handoff wait.
"""

from __future__ import annotations

import argparse
import errno
import json
import os
import pathlib
import re
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request

GLOBAL_PORTS = ("port", "socks-port", "mixed-port", "redir-port")
OWNER_LINE = "mihomo-bin proxy listener owner uid="
FALLBACK_TEXT = "keeps the core's own ownership"
TUN_LINE = "[TUN] Tun adapter listening at"
DISCARDED_LINE = re.compile(r"Listener owner process discarded ([1-9]\d*) inherited descriptors")
MAXIMUM_OWNED_WAIT = 3.0


def check(condition, message, detail=None):
    if not condition:
        raise AssertionError(f"{message}: {detail}")
    print(f"PASS {message}", flush=True)


def family(host):
    return socket.AF_INET6 if ":" in host else socket.AF_INET


def free_port(used):
    while True:
        with socket.socket() as probe:
            probe.bind(("0.0.0.0", 0))
            port = probe.getsockname()[1]
        if port not in used:
            used.add(port)
            return port


def echo_servers():
    tcp = socket.socket()
    tcp.bind(("127.0.0.1", 0))
    tcp.listen(64)
    udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    udp.bind(("127.0.0.1", 0))

    def pump(connection):
        try:
            while data := connection.recv(4096):
                connection.sendall(data)
        except OSError:
            pass

    def accept():
        while True:
            connection, _ = tcp.accept()
            threading.Thread(target=pump, args=(connection,), daemon=True).start()

    def datagrams():
        while True:
            data, peer = udp.recvfrom(4096)
            udp.sendto(data, peer)

    threading.Thread(target=accept, daemon=True).start()
    threading.Thread(target=datagrams, daemon=True).start()
    return tcp.getsockname()[1], udp.getsockname()[1]


def read_until(connection, marker):
    data = b""
    while marker not in data:
        chunk = connection.recv(4096)
        if not chunk:
            raise RuntimeError(f"connection closed after {data!r}")
        data += chunk
    return data


def echo(connection):
    connection.sendall(b"ping")
    read_until(connection, b"ping")
    return connection


def http_client(host, port, target):
    connection = socket.create_connection((host, port), timeout=5)
    connection.sendall(f"CONNECT 127.0.0.1:{target} HTTP/1.1\r\nHost: 127.0.0.1:{target}\r\n\r\n".encode())
    head = read_until(connection, b"\r\n\r\n")
    if b" 200 " not in head:
        raise RuntimeError(f"CONNECT refused: {head!r}")
    return echo(connection)


def socks_client(host, port, target):
    connection = socket.create_connection((host, port), timeout=5)
    connection.sendall(b"\x05\x01\x00")
    read_until(connection, b"\x05\x00")
    connection.sendall(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", target))
    reply = connection.recv(10)
    if reply[:2] != b"\x05\x00":
        raise RuntimeError(f"SOCKS connect refused: {reply!r}")
    return echo(connection)


def socks_datagram(host, port, target):
    with socket.socket(family(host), socket.SOCK_DGRAM) as client:
        client.settimeout(5)
        header = b"\x00\x00\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", target)
        client.sendto(header + b"datagram", (host, port))
        reply, _ = client.recvfrom(4096)
        if not reply.endswith(b"datagram"):
            raise RuntimeError(f"unexpected UDP relay reply {reply!r}")


def exercise(config, host, tcp_target, udp_target):
    """Prove every listener serves, and return the connections left open."""
    held = []
    ports = dict(config)
    for listener in config.get("listeners", []):
        ports[listener["name"]] = listener["port"]
    for name, client in (("port", http_client), ("socks-port", socks_client), ("mixed-port", http_client),
                         ("mixed-port", socks_client), ("extra-http", http_client),
                         ("extra-socks", socks_client)):
        if ports.get(name):
            held.append(client(host, ports[name], tcp_target))
    for name in ("socks-port", "mixed-port", "extra-socks"):
        if ports.get(name):
            socks_datagram(host, ports[name], udp_target)
    if ports.get("redir-port"):
        # There is no pf redirection here, so the core closes first (TIME_WAIT).
        connection = socket.create_connection((host, ports["redir-port"]), timeout=5)
        try:
            connection.recv(1)
        except ConnectionResetError:
            pass
        held.append(connection)
    return held


def proxy_ports(config):
    result = [(config[name], name in ("socks-port", "mixed-port")) for name in GLOBAL_PORTS if config.get(name)]
    result += [(item["port"], item["type"] == "socks") for item in config.get("listeners", [])]
    return result


def rebind_errors(config, bind_host):
    """Bind as this user the way Go does: SO_REUSEADDR for TCP, none for UDP."""
    errors = {}
    for port, udp in proxy_ports(config):
        for kind in (socket.SOCK_STREAM, socket.SOCK_DGRAM) if udp else (socket.SOCK_STREAM,):
            with socket.socket(family(bind_host), kind) as probe:
                if family(bind_host) == socket.AF_INET6 and bind_host == "::":
                    probe.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
                try:
                    if kind == socket.SOCK_STREAM:
                        probe.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                    probe.bind((bind_host, port))
                    if kind == socket.SOCK_STREAM:
                        probe.listen(1)
                except OSError as error:
                    errors[f"{port}/{'tcp' if kind == socket.SOCK_STREAM else 'udp'}"] = errno.errorcode[error.errno]
    return errors


def make_config(used, host, controller, listeners=True):
    allow_lan = host == "::"
    config = {name: free_port(used) for name in GLOBAL_PORTS}
    config.update({
        "allow-lan": allow_lan,
        "bind-address": "*" if allow_lan else "127.0.0.1",
        "mode": "direct",
        "log-level": "info",
        "ipv6": True,
        "external-controller": f"127.0.0.1:{controller}",
        "secret": "listener-owner-ci",
        "profile": {"store-selected": False},
    })
    if listeners:
        listen = "0.0.0.0" if allow_lan else "127.0.0.1"
        config["listeners"] = [
            {"name": f"extra-{kind}", "type": kind, "port": free_port(used), "listen": listen}
            for kind in ("http", "socks")
        ]
    return config


class Core:
    def __init__(self, binary, directory, config, owned):
        self.directory = pathlib.Path(tempfile.mkdtemp(dir=directory))
        self.config_path = self.directory / "config.json"
        self.config_path.write_text(json.dumps(config))
        self.log_path = self.directory / "core.log"
        environment = []
        if owned:
            environment = [f"CLASHFX_LISTENER_UID={os.getuid()}", f"CLASHFX_LISTENER_GID={os.getgid()}"]
        with self.log_path.open("w") as log:
            self.process = subprocess.Popen(
                ["sudo", "env", *environment, binary, "-d", str(self.directory), "-f", str(self.config_path)],
                stdout=log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 30
        while "mihomo-bin started" not in self.log():
            if self.process.poll() is not None or time.monotonic() > deadline:
                output = self.log()
                self.stop()
                raise RuntimeError(f"core did not start:\n{output}")
            time.sleep(0.1)

    def log(self):
        return self.log_path.read_text(errors="replace")

    def stop(self):
        if self.process.poll() is None:
            # The core prints its own PID; before that, only sudo's is known.
            words = self.log().split("mihomo-bin euid=0 uid=0 pid=")
            pid = words[1].split()[0] if len(words) > 1 else str(self.process.pid)
            subprocess.run(["sudo", "kill", "-TERM", pid], check=True)
            self.process.wait(timeout=20)


def api(controller, method, path, body):
    request = urllib.request.Request(
        f"http://127.0.0.1:{controller}{path}", method=method, data=json.dumps(body).encode(),
        headers={"Authorization": "Bearer listener-owner-ci", "Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=30) as response:
        check(response.status == 204, f"{method} {path} accepted", response.status)


def handoff_wait(probe, config_path, timeout):
    result = subprocess.run([probe, str(config_path), str(timeout)], capture_output=True, text=True,
                            timeout=timeout + 15)
    if result.returncode not in (0, 1):
        raise RuntimeError(f"handoff probe failed: {result.returncode} {result.stderr}")
    return result.returncode == 0, json.loads(result.stdout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--core", required=True)
    parser.add_argument("--waiter-probe", required=True)
    args = parser.parse_args()
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        print("refused: only for a disposable GitHub-hosted runner")
        return 2
    check(os.getuid() != 0, "the check itself runs as an unprivileged user", os.getuid())

    core_binary = os.path.abspath(args.core)
    tcp_target, udp_target = echo_servers()
    used = {tcp_target, udp_target}
    waits = {}
    cores, held = [], []

    with tempfile.TemporaryDirectory() as directory:
        os.chmod(directory, 0o755)

        def start(config, owned):
            core = Core(core_binary, directory, config, owned)
            cores.append(core)
            return core

        try:
            # Control: without an owner the problem must reproduce, or the
            # scenarios below prove nothing.
            control = make_config(used, "127.0.0.1", free_port(used))
            core = start(control, owned=False)
            leftovers = exercise(control, "127.0.0.1", tcp_target, udp_target)
            held += leftovers
            core.stop()
            check(OWNER_LINE not in core.log(), "a core without an owner is unchanged")
            blocked = rebind_errors(control, "127.0.0.1")
            check(blocked.get(f"{control['mixed-port']}/tcp") == "EADDRINUSE",
                  "control: root-owned leftovers block the user", blocked)
            ready, report = handoff_wait(args.waiter_probe, core.config_path, 5)
            check(not ready, "control: the app's handoff wait keeps waiting", report)

            # Upgrade path: leftovers of an older core must not stop the new one.
            core = start(control, owned=True)
            held += exercise(control, "127.0.0.1", tcp_target, udp_target)
            check(FALLBACK_TEXT in core.log(), "blocked user bind falls back to the core's own identity")
            core.stop()

            for label, bind_host, client_host in (("loopback", "127.0.0.1", "127.0.0.1"),
                                                  ("allow-lan", "::", "127.0.0.1"),
                                                  ("allow-lan over IPv6", "::", "::1")):
                config = make_config(used, bind_host, free_port(used))
                core = start(config, owned=True)
                held += exercise(config, client_host, tcp_target, udp_target)
                log = core.log()
                check(OWNER_LINE + str(os.getuid()) in log and FALLBACK_TEXT not in log
                      and "Listener owner process failed" not in log,
                      f"{label}: every proxy listener was created as the user", log)
                children = subprocess.run(["pgrep", "-f", "clashfx-bind-listener"], capture_output=True, text=True)
                check(children.returncode == 1, f"{label}: no listener child remains", children.stdout)
                core.stop()
                errors = rebind_errors(config, bind_host)
                check(not errors, f"{label}: the user rebinds every port immediately", errors)
                ready, report = handoff_wait(args.waiter_probe, core.config_path, 75)
                waits[label] = report
                check(ready and report["elapsedSeconds"] < MAXIMUM_OWNED_WAIT,
                      f"{label}: closing does not wait", report)

            # Listeners replaced by a reload keep the same ownership.
            controller = free_port(used)
            before = make_config(used, "127.0.0.1", controller)
            after = make_config(used, "127.0.0.1", controller)
            core = start(before, owned=True)
            held += exercise(before, "127.0.0.1", tcp_target, udp_target)
            api(controller, "PUT", "/configs?force=true", {"payload": json.dumps(after)})
            held += exercise(after, "127.0.0.1", tcp_target, udp_target)
            check(FALLBACK_TEXT not in core.log(), "reload: listeners were created as the user", core.log())
            core.stop()
            for label, config in (("replaced", before), ("reloaded", after)):
                errors = rebind_errors(config, "127.0.0.1")
                check(not errors, f"{label} ports are free for the user", errors)

            # With TUN open, the root core holds descriptors that a listener
            # child inherits and must drop. No routes are changed.
            controller = free_port(used)
            before = make_config(used, "127.0.0.1", controller)
            after = make_config(used, "127.0.0.1", controller)
            for config in (before, after):
                config["log-level"] = "debug"
                config["tun"] = {"enable": True, "stack": "gvisor", "auto-route": False,
                                 "auto-detect-interface": True}
            core = start(before, owned=True)
            check(TUN_LINE in core.log(), "TUN is open", core.log())
            held += exercise(before, "127.0.0.1", tcp_target, udp_target)
            patched = dict(after, **{"mixed-port": free_port(used)})
            for label, method, path, body, config in (
                    ("reload", "PUT", "/configs?force=true", {"payload": json.dumps(after)}, after),
                    ("PATCH", "PATCH", "/configs", {"mixed-port": patched["mixed-port"]}, patched)):
                seen = len(core.log())
                api(controller, method, path, body)
                held += exercise(config, "127.0.0.1", tcp_target, udp_target)
                added = core.log()[seen:]
                check(DISCARDED_LINE.search(added) and FALLBACK_TEXT not in added
                      and "Listener owner process failed" not in added,
                      f"TUN {label}: recreated listeners dropped the inherited descriptors", added)
            core.stop()
            for label, config in (("original", before), ("reloaded", after), ("patched", patched)):
                errors = rebind_errors(config, "127.0.0.1")
                check(not errors, f"TUN {label} ports are free for the user", errors)

            # A low port on a specific address needs root.
            privileged = make_config(used, "127.0.0.1", free_port(used), listeners=False)
            privileged.update({"port": 0, "socks-port": 0, "redir-port": 0, "mixed-port": 1019})
            core = start(privileged, owned=True)
            held += exercise(privileged, "127.0.0.1", tcp_target, udp_target)
            check(FALLBACK_TEXT in core.log(), "a privileged port still listens through the fallback", core.log())
            core.stop()
        finally:
            for core in cores:
                core.stop()
            for connection in held:
                connection.close()
            for core in cores:
                print(f"--- {core.config_path}\n{core.log()}", flush=True)

    print("HANDOFF_WAITS " + json.dumps(waits, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
