# Connection close investigation (2026-12-27)

A proxy account was suspended after the provider counted about 1,765 concurrent
sessions, while the local script responsible ran at most 20 threads.

## Method

`scripts/experiment-connection-close.py` with stock mihomo v1.19.34, the version
ClashFX embeds (the ClashFX source overlays do not touch the relay). A core and a
"node" process ran on 127.0.0.1. For each protocol, 400 connections were opened
through the core by 20 threads and closed by the client. No real node or website
was used.

## Results

| Client closes with | Target after receiving FIN | Core → node connections |
|---|---|---|
| FIN | closes | released within 1 s |
| FIN | stays open (40 s here) | all 400 kept until the target closed |
| RST | stays open | released at once; the target stayed open for its 40 s |

The same for ss, vmess, vmess over WebSocket and trojan. Core to node sockets in
the second row were `FIN_WAIT_2` (ss, vmess, vmess-ws: the core passed the FIN
on) or `ESTABLISHED` (trojan).

With `smux` enabled, a burst of 400 streams used up to 391 underlying TCP
connections in the holding case, and they remained for some seconds (20 to 50 s
or more) after the streams were gone. In the polite case 22 remained for over 20 s.

## Why the core keeps them

`common/net/sing.go`, `Relay`: when one direction reaches EOF the other side is
only half-closed (`CloseWrite`), and the relay then waits for the opposite
direction with no deadline. This is valid TCP, but it means the far end alone
decides how long a connection the program has already closed stays open.
`DELETE /connections/{id}` ends it immediately.

## The 1,765 sessions

**Cause not determined.** 20 threads cannot hold 1,765 connections themselves, so
most of what was counted outlived the client's use of it, or was counted over a
time window. Which of these applies is unknown:

- the core waiting for servers that did not close (shown possible above, but most
  HTTP servers do close on FIN);
- the node keeping sessions after the core released them (its software and
  timeouts are unknown);
- the provider counting over a window, or counting closed sessions for a while;
- the script leaving connections open (the script was not examined).

The application log from the time of the incident had already rotated away.
Hysteria2, TUIC and REALITY were not tested.

## Fix (applied after the investigation)

`ClashFX/goClash/core_half_close_overlay.py`: once one direction of a tunnelled
TCP relay has ended, both sides are closed after 60 s without a byte in either
direction (Xray does something similar with `uplinkOnly` / `downlinkOnly`).
Activity is read from the tracker's traffic totals, so the data path is not
wrapped. A relay with both directions open is never touched. The accepted risk:
a server that stays silent for more than 60 s after the program has finished
sending is now cut off. UDP and the other users of `Relay` are unchanged.

The results table above is for the stock core.

## Cost of the connection alert

CPU time measured on Apple Silicon against the same stock core; this is not an
energy measurement. One sample every 5 s.

| Open connections | Core (`/connections`) | App (fetch and decode) |
|---:|---:|---:|
| alert off | 0 | 0 |
| 0 | 0.07 ms | 0.4 ms |
| 100 | 0.3 ms | 1.2 ms |
| 600 | 1.7 ms | 3.1 ms |
| 2,000 | 5.4 ms | 8.3 ms |

Above half the limit, a sample with new connections also reads the socket table
(11–22 ms after this change, 92–167 ms before it) and resolves it in the app
(about 7 ms for 1,500 sockets). With the default limit that is roughly 0.03% of
one core when quiet and under 1% during a burst of 2,000.
