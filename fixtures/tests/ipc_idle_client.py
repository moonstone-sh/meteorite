#!/usr/bin/env python3
"""Idle clients must not stall a Unix-socket server (run by
fixtures/tests/ipc-backends.sh and fixtures/tests/std-http-idle.sh).

Opens connections that send nothing and one that sends half a request, then
checks that a fresh client is answered promptly while they stay open, and that
a silent connection still works once it speaks.

Usage: ipc_idle_client.py <http|native|tcp> <socket-path | tcp-port>
"""
import socket
import struct
import sys
import time

PROMPT_SECONDS = 2.0
IDLE_CLIENTS = 4


def connect(kind, where):
    if kind == "tcp":
        s = socket.create_connection(("127.0.0.1", int(where)), timeout=10)
    else:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(10)
        s.connect(where)
    return s


def recv_exact(s, n):
    buf = b""
    while len(buf) < n:
        chunk = s.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("closed early")
        buf += chunk
    return buf


def http_request(path):
    return f"GET {path} HTTP/1.1\r\nHost: x\r\n\r\n".encode()


def http_exchange(s, path):
    s.sendall(http_request(path))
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
        name, _, value = line.partition(":")
        if name.strip().lower() == "content-length":
            length = int(value.strip())
    while len(body) < length:
        body += recv_exact(s, length - len(body))
    return int(lines[0].split()[1]), body[:length]


def native_frame(route, request_id):
    route_bytes = route.encode()
    return struct.pack("<IHHQHHI", 20 + len(route_bytes), 0, 0, request_id, len(route_bytes), 0, 0) + route_bytes


def native_exchange(s, route, request_id):
    s.sendall(native_frame(route, request_id))
    header = recv_exact(s, 26)
    _, _, _, response_id, result, content_type_len, metadata_len, body_len = struct.unpack("<IHHQHHHI", header)
    payload = recv_exact(s, content_type_len + metadata_len + body_len)
    if response_id != request_id:
        raise AssertionError(f"request id {response_id} != {request_id}")
    return result, payload[content_type_len + metadata_len:]


def exchange(kind, s, request_id):
    if kind == "native":
        result, body = native_exchange(s, "health.get", request_id)
        return result == 0, body
    status, body = http_exchange(s, "/health")
    return status == 200, body


def main():
    kind, where = sys.argv[1], sys.argv[2]
    failures = []

    def check(name, ok, detail=""):
        print(("ok   " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""))
        if not ok:
            failures.append(name)

    idle = [connect(kind, where) for _ in range(IDLE_CLIENTS)]
    partial = connect(kind, where)
    partial.sendall(native_frame("health.get", 1)[:6] if kind == "native" else b"GET /health HT")
    time.sleep(0.3)

    for attempt in range(3):
        started = time.monotonic()
        try:
            s = connect(kind, where)
            s.settimeout(PROMPT_SECONDS + 3)
            ok, body = exchange(kind, s, 100 + attempt)
            s.close()
            elapsed = time.monotonic() - started
            check(f"fresh client answered while {IDLE_CLIENTS + 1} connections idle ({elapsed:.3f}s)",
                  ok and elapsed < PROMPT_SECONDS, f"ok={ok} body={body!r}")
        except (OSError, ConnectionError) as err:
            check(f"fresh client answered while {IDLE_CLIENTS + 1} connections idle", False, repr(err))

    # The held connections were not dropped: a silent one is served once it speaks.
    if kind != "tcp":
        try:
            ok, body = exchange(kind, idle[0], 200)
            check("a connection that was idle is served when it speaks", ok, repr(body))
        except (OSError, ConnectionError) as err:
            check("a connection that was idle is served when it speaks", False, repr(err))

    for s in idle + [partial]:
        s.close()
    if failures:
        sys.exit(1)


if __name__ == "__main__":
    main()
