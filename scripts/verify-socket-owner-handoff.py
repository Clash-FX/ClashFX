#!/usr/bin/env python3
"""Does the listener's creating UID decide who can rebind a lingering port?

Throwaway experiment for the Enhanced Mode port handoff. It runs `sudo` and
binds sockets, so it refuses to run outside a disposable GitHub-hosted runner.
Only loopback is dialled; no proxy, DNS, route or system setting is touched.
"""

import argparse
import json
import os
import platform
import subprocess
import sys
import time
from pathlib import Path

if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
    sys.exit("Refusing to run: only a disposable GitHub-hosted runner is allowed.")

# name: (listen address, host the client dials)
BINDS = {
    "ipv4-loopback": ("127.0.0.1", "127.0.0.1"),
    "ipv6-loopback": ("[::1]", "[::1]"),
    "wildcard-via-ipv4": ("", "127.0.0.1"),
    "wildcard-via-ipv6": ("", "[::1]"),
}
STATES = {"fin_wait_2": "FIN_WAIT_2", "time_wait": "TIME_WAIT"}
# Who created the listener that left the lingering socket.
OWNERS = ("root", "root-as-user", "user")
# Result expected from each later bind attempt, if the XNU reading is right.
EXPECTED = {
    "root": {"user": "EADDRINUSE", "root-as-user": "EADDRINUSE", "root": "OK"},
    "root-as-user": {"user": "OK", "root-as-user": "OK", "root": "OK"},
    "user": {"user": "OK", "root-as-user": "OK", "root": "OK"},
}


def command(binary, mode, address, identity):
    """identity: 'user', 'root', or 'root-as-user' (root, bind under our UID)."""
    argv = [binary, mode, f"-addr={address}"]
    if identity == "root-as-user":
        argv += [f"-listen-uid={os.getuid()}", f"-listen-gid={os.getgid()}"]
    return argv if identity == "user" else ["sudo", "-n", *argv]


def start(argv):
    return subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)


def expect(process, prefix):
    line = process.stdout.readline().strip()
    if not line.startswith(prefix):
        raise RuntimeError(f"expected {prefix!r}, got {line!r} (exit {process.poll()})")
    return line


def send(process, text):
    process.stdin.write(text + "\n")
    process.stdin.flush()


def server_side_states(port):
    output = subprocess.run(["netstat", "-an", "-p", "tcp"], capture_output=True, text=True, check=True).stdout
    rows = [line.split() for line in output.splitlines()]
    return sorted({row[-1] for row in rows if len(row) >= 6 and row[3].endswith(f".{port}")})


def run_case(binary, bind, state, owner):
    listen_host, dial_host = BINDS[bind]
    server = start(command(binary, "serve", f"{listen_host}:0", owner))
    client = None
    try:
        listening = expect(server, "LISTEN ")
        port = int(listening.split()[1])
        client = start([binary, "client", f"-addr={dial_host}:{port}"])
        expect(client, "CONNECTED")
        expect(server, "ACCEPTED")
        if state == "time_wait":
            # Server closes first, then the client: the server side keeps TIME_WAIT.
            send(server, "close")
            expect(server, "CLOSED")
            send(client, "close")
            expect(client, "CLOSED")
        send(server, "exit")
        server.wait(timeout=10)

        deadline = time.monotonic() + 5
        observed = server_side_states(port)
        while STATES[state] not in observed and time.monotonic() < deadline:
            time.sleep(0.1)
            observed = server_side_states(port)

        results = {}
        for prober in EXPECTED[owner]:
            argv = command(binary, "probe", f"{listen_host}:{port}", prober)
            results[prober] = subprocess.run(argv, capture_output=True, text=True, check=True, timeout=20).stdout.strip()
        after = server_side_states(port)
        # A result only counts if the lingering socket existed before and after probing.
        lingering = STATES[state] in observed and STATES[state] in after
        return {
            "bind": bind, "state": state, "owner": owner, "port": port,
            "server": listening, "observedStates": observed, "statesAfterProbes": after,
            "lingering": lingering, "results": results, "expected": EXPECTED[owner],
            "matched": lingering and results == EXPECTED[owner],
        }
    finally:
        for process in (client, server):
            if process is None:
                continue
            if process.stdin and not process.stdin.closed:
                try:
                    process.stdin.close()
                except BrokenPipeError:
                    pass
            try:
                process.wait(timeout=10)
            except subprocess.TimeoutExpired:
                process.kill()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--binary", required=True)
    parser.add_argument("--report", required=True)
    args = parser.parse_args()
    if os.getuid() == 0:
        sys.exit("Run as the unprivileged runner user; the script calls sudo itself.")

    cases = []
    for bind in BINDS:
        for state in STATES:
            for owner in OWNERS:
                try:
                    case = run_case(str(Path(args.binary).resolve()), bind, state, owner)
                except Exception as error:  # keep the rest of the matrix
                    case = {"bind": bind, "state": state, "owner": owner, "error": str(error), "matched": False}
                cases.append(case)
                print(json.dumps(case), flush=True)

    report = {"macOS": platform.mac_ver()[0], "machine": platform.machine(), "cases": cases}
    Path(args.report).write_text(json.dumps(report, indent=2) + "\n")

    lines = [
        f"### macOS {report['macOS']} ({report['machine']})", "",
        "| bind | state | listener created by | user bind | root-as-user bind | root bind | as predicted |",
        "| --- | --- | --- | --- | --- | --- | --- |",
    ]
    for case in cases:
        results = case.get("results", {})
        verdict = "yes" if case["matched"] else case.get("error", "NO (lingering=%s)" % case.get("lingering"))
        lines.append("| {bind} | {state} | {owner} | ".format(**case)
                     + " | ".join(results.get(name, "-") for name in ("user", "root-as-user", "root"))
                     + f" | {verdict} |")
    summary = "\n".join(lines) + "\n"
    print(summary)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as handle:
            handle.write(summary)
    sys.exit(0 if all(case["matched"] for case in cases) else 1)


if __name__ == "__main__":
    main()
