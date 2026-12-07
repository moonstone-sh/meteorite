#!/usr/bin/env python3
"""Held connections: thousands of idle keep-alive and WebSocket connections
against fixtures/apps/capacity-service, with the server's thread count fixed.

Standard library only. Usage: capacity_client.py <port> <server-pid> <http-conns> <ws-conns> [--expect-fixed-threads]
"""
import base64
import os
import random
import selectors
import socket
import struct
import sys
import time

failures = []


def check(cond, what):
    print(("  ok    " if cond else "  FAIL  ") + what)
    if not cond:
        failures.append(what)


def threads(pid):
    return len(os.listdir(f"/proc/{pid}/task"))


def rss_kib(pid):
    with open(f"/proc/{pid}/status") as status:
        for line in status:
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    return 0


def recv_until(s, marker, limit=1 << 16):
    data = b""
    while marker not in data:
        chunk = s.recv(4096)
        if not chunk:
            break
        data += chunk
        if len(data) > limit:
            break
    return data


def http_request(s, path="/health", method="GET", body=b""):
    s.sendall(f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body)
    head = recv_until(s, b"\r\n\r\n")
    head_part, _, rest = head.partition(b"\r\n\r\n")
    length = 0
    for line in head_part.split(b"\r\n")[1:]:
        name, _, value = line.partition(b":")
        if name.strip().lower() == b"content-length":
            length = int(value)
    while len(rest) < length:
        rest += s.recv(4096)
    return head_part.split(b"\r\n")[0], rest


def open_http(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    status, body = http_request(s)
    assert b"200" in status and body == b"ok", (status, body)
    return s


def open_ws(port):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall(("GET /idle HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    head = recv_until(s, b"\r\n\r\n")
    assert head.startswith(b"HTTP/1.1 101"), head
    return s


def ws_frame(text):
    payload = text.encode()
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    return struct.pack("!BB", 0x81, 0x80 | len(payload)) + mask + masked


def ws_read_text(s):
    head = b""
    while len(head) < 2:
        head += s.recv(2 - len(head))
    length = head[1] & 0x7F
    data = b""
    while len(data) < length:
        data += s.recv(length - len(data))
    return data.decode()


def main():
    port, pid, n_http, n_ws = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4])
    expect_fixed = "--expect-fixed-threads" in sys.argv

    # Warm up (loop and worker threads start with the first connection).
    warm = [open_http(port), open_ws(port)]
    warm[1].sendall(ws_frame("warm"))  # a round trip: the session is fully set up
    assert ws_read_text(warm[1]) == "warm"
    base_threads, base_rss = threads(pid), rss_kib(pid)
    print(f"  info  baseline: {base_threads} threads, {base_rss // 1024} MiB")

    t0 = time.time()
    http_conns = [open_http(port) for _ in range(n_http)]
    ws_conns = [open_ws(port) for _ in range(n_ws)]
    opened = time.time() - t0
    held_threads, held_rss = threads(pid), rss_kib(pid)
    total = n_http + n_ws
    print(f"  info  holding {n_http} keep-alive + {n_ws} WebSocket connections (opened in {opened:.1f}s): "
          f"{held_threads} threads, {held_rss // 1024} MiB ({(held_rss - base_rss) / total:.1f} KiB per connection)")
    if expect_fixed:
        check(held_threads == base_threads, f"thread count fixed while holding {total} connections ({base_threads} -> {held_threads})")

    # The server still answers new clients quickly.
    t1 = time.time()
    fresh = open_http(port)
    latency = time.time() - t1
    check(latency < 1.0, f"a new request is answered while they are held ({latency * 1000:.1f} ms)")
    fresh.close()

    # Parked keep-alive connections are served again.
    sample = random.sample(http_conns, min(200, n_http))
    ok = sum(1 for s in sample if http_request(s)[1] == b"ok")
    check(ok == len(sample), f"parked keep-alive connections serve again ({ok}/{len(sample)})")

    # One publish reaches every parked WebSocket.
    publisher = socket.create_connection(("127.0.0.1", port), timeout=30)
    status, body = http_request(publisher, "/publish", "POST", b"hello all")
    delivered = int(body or b"0")
    check(delivered == n_ws + 1, f"publish delivered to every WebSocket ({delivered}/{n_ws + 1})")
    sel = selectors.DefaultSelector()
    pending = {}
    for s in ws_conns:
        s.setblocking(False)
        sel.register(s, selectors.EVENT_READ)
        pending[s] = b""
    received = 0
    deadline = time.time() + 20
    while pending and time.time() < deadline:
        for key, _ in sel.select(timeout=1):
            s = key.fileobj
            try:
                pending[s] += s.recv(64)
            except BlockingIOError:
                continue
            if len(pending[s]) >= 2 + 9:
                if pending[s][2:11] == b"hello all":
                    received += 1
                sel.unregister(s)
                del pending[s]
    check(received == n_ws, f"every parked WebSocket received the message ({received}/{n_ws})")
    for s in ws_conns:
        s.setblocking(True)
        s.settimeout(10)

    # Parked WebSockets still echo.
    sample = random.sample(ws_conns, min(200, n_ws))
    ok = 0
    for i, s in enumerate(sample):
        s.sendall(ws_frame(f"echo {i}"))
        if ws_read_text(s) == f"echo {i}":
            ok += 1
    check(ok == len(sample), f"parked WebSockets echo ({ok}/{len(sample)})")

    for s in http_conns + ws_conns + warm:
        s.close()
    time.sleep(1)
    after = open_http(port)
    check(after is not None, "server healthy after they all left")
    after.close()
    if expect_fixed:
        check(threads(pid) == base_threads, f"thread count unchanged after they left ({threads(pid)})")
    print(f"\ncapacity: {'all checks passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
