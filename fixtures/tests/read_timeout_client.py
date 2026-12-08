#!/usr/bin/env python3
"""Checks the read and idle timeouts of the concurrent backends (run by
fixtures/tests/read-timeout.sh).

- a half-sent request head (or IPC frame) is closed after the read timeout,
  counted from its first byte, while other clients are served;
- a connection with no request under way (new, or keep-alive after a
  request) is closed after the idle timeout, not before;
- a slow client that keeps within the limits is served;
- a body that stops arriving is closed without an answer;
- (HTTP) an SSE stream and a WebSocket session silent for longer than both
  limits survive.

Usage: read_timeout_client.py <http|native> <tcp-port | socket-path> <read-ms> <idle-ms> [--no-streams]
"""
import base64
import os
import socket
import struct
import sys
import time

KIND = sys.argv[1]
WHERE = sys.argv[2]
READ = int(sys.argv[3]) / 1000.0
IDLE = int(sys.argv[4]) / 1000.0
STREAMS = "--no-streams" not in sys.argv[5:]
SLACK = 1.0
failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + f"[{KIND} {WHERE}] " + name + (f": {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def connect():
    if WHERE.isdigit():
        s = socket.create_connection(("127.0.0.1", int(WHERE)), timeout=30)
    else:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(30)
        s.connect(WHERE)
    return s


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("closed early")
        buf += chunk
    return buf


def read_http(s):
    buf = b""
    while b"\r\n\r\n" not in buf:
        chunk = s.recv(65536)
        if not chunk:
            raise ConnectionError("closed before headers")
        buf += chunk
    head, body = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    length = 0
    for line in lines[1:]:
        key, _, value = line.partition(":")
        if key.strip().lower() == "content-length":
            length = int(value.strip())
    while len(body) < length:
        body += recv_exact(s, length - len(body))
    return int(lines[0].split()[1]), body[:length]


def frame(route, body=b"", request_id=1):
    route = route.encode()
    return struct.pack("<IHHQHHI", 20 + len(route) + len(body), 0, 0, request_id, len(route), 0, len(body)) + route + body


def read_frame(s):
    header = recv_exact(s, 26)
    _, _, _, _, result, ct_len, md_len, body_len = struct.unpack("<IHHQHHHI", header)
    payload = recv_exact(s, ct_len + md_len + body_len)
    return result, payload[ct_len + md_len:]


def exchange(s):
    """One request on `s`; True when answered ok."""
    if KIND == "http":
        s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
        status, body = read_http(s)
        return status == 200 and body == b"ok"
    s.sendall(frame("health.get"))
    result, _ = read_frame(s)
    return result == 0


def fresh_seconds():
    started = time.monotonic()
    with connect() as s:
        if not exchange(s):
            raise AssertionError("fresh request not answered ok")
    return time.monotonic() - started


def seconds_until_closed(s, started, limit):
    """Seconds from `started` until the server closed `s`, or None if it stays
    open `limit` seconds. Data before the close is a failure (None too)."""
    s.settimeout(limit)
    try:
        data = s.recv(65536)
    except socket.timeout:
        return None
    except ConnectionError:
        data = b""
    if data:
        print(f"     unexpected data before close: {data[:80]!r}")
        return None
    return time.monotonic() - started


def partial_request():
    return b"GET /health HT" if KIND == "http" else frame("health.get")[:10]


# 1. Half a head: closed READ after its first byte, others served meanwhile.
s = connect()
time.sleep(IDLE / 2)  # idle, but within the idle limit
started = time.monotonic()
s.sendall(partial_request())
time.sleep(0.1)
fresh = fresh_seconds()
check(f"others are served while a head is half sent ({fresh:.2f}s)", fresh < 0.5)
closed = seconds_until_closed(s, started, READ + IDLE + SLACK)
check(f"half-sent head closed after the read timeout ({closed}s, limit {READ}s)",
      closed is not None and READ - 0.2 <= closed <= READ + SLACK)
s.close()

# 2. A silent new connection: closed after the idle timeout, not before.
s = connect()
started = time.monotonic()
closed = seconds_until_closed(s, started, IDLE + READ + SLACK)
check(f"silent connection closed after the idle timeout ({closed}s, limit {IDLE}s)",
      closed is not None and IDLE - 0.2 <= closed <= IDLE + SLACK)
s.close()

# 3. Idle keep-alive after a request: the same.
s = connect()
ok = exchange(s)
started = time.monotonic()
closed = seconds_until_closed(s, started, IDLE + READ + SLACK)
check(f"idle keep-alive closed after the idle timeout ({closed}s, limit {IDLE}s)",
      ok and closed is not None and IDLE - 0.2 <= closed <= IDLE + SLACK)
s.close()

# 4. Slow but within the limits: served, and the connection stays usable.
with connect() as s:
    time.sleep(IDLE * 0.6)
    pause = READ / 4
    if KIND == "http":
        s.sendall(b"POST /echo HTTP/1.1\r\n")
        time.sleep(pause)
        s.sendall(b"Host: x\r\nContent-Length: 10\r\n")
        time.sleep(pause)
        s.sendall(b"\r\nhello")
        time.sleep(READ * 0.7)  # body reads wait up to READ each
        s.sendall(b"world")
        status, body = read_http(s)
        served = status == 200 and body == b"helloworld"
        detail = f"{status} {body!r}"
    else:
        data = frame("health.get")
        s.sendall(data[:3])
        time.sleep(pause)
        s.sendall(data[3:12])
        time.sleep(pause)
        s.sendall(data[12:])
        result, body = read_frame(s)
        served = result == 0
        detail = f"result {result}"
    time.sleep(IDLE * 0.6)
    again = exchange(s)
check("a slow client within the limits is served and kept", served and again, detail)

# 5. A body that stops arriving: closed without an answer.
if KIND == "http":
    s = connect()
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nhello")
    started = time.monotonic()
    closed = seconds_until_closed(s, started, READ + IDLE + SLACK)
    check(f"stalled body closed after the read timeout ({closed}s, limit {READ}s)",
          closed is not None and READ - 0.2 <= closed <= READ + SLACK)
    s.close()

if KIND == "http" and STREAMS:
    quiet_for = 3.0  # the fixture's /quiet waits this long between events
    assert quiet_for > max(READ, IDLE)

    # 6. An SSE stream silent for longer than both limits.
    with connect() as s:
        s.sendall(b"GET /quiet HTTP/1.1\r\nHost: x\r\n\r\n")
        buf = b""
        started = time.monotonic()
        while b"data: second" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        elapsed = time.monotonic() - started
    check(f"an SSE stream quiet for {quiet_for}s survives ({elapsed:.2f}s)",
          b"data: first" in buf and b"data: second" in buf and elapsed >= quiet_for - 0.3, repr(buf[-200:]))

    # 7. A WebSocket session silent for longer than both limits.
    def ws_send(sock, payload):
        mask = os.urandom(4)
        masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
        sock.sendall(struct.pack("!BB", 0x81, 0x80 | len(payload)) + mask + masked)

    def ws_recv(sock):
        b0, b1 = recv_exact(sock, 2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", recv_exact(sock, 2))[0]
        return b0 & 0x0F, recv_exact(sock, n)

    with connect() as s:
        key = base64.b64encode(os.urandom(16)).decode()
        s.sendall((f"GET /echo-ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                   f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            head += s.recv(1)
        upgraded = head.startswith(b"HTTP/1.1 101")
        ws_send(s, b"one")
        first = ws_recv(s)
        time.sleep(quiet_for)
        ws_send(s, b"two")
        second = ws_recv(s)
        while second[0] != 0x1:  # skip pings
            second = ws_recv(s)
    check(f"a WebSocket session quiet for {quiet_for}s survives",
          upgraded and first == (0x1, b"one") and second == (0x1, b"two"), f"{head[:40]!r} {first} {second}")

sys.exit(1 if failures else 0)
