#!/usr/bin/env python3
"""Checks a fast_http server listening on TCP and a Unix socket at once
(fixtures/apps/unix-service, run by fixtures/tests/unix-socket.sh).

Usage: unix_socket_client.py <tcp-port> <socket-path>
"""
import base64
import os
import socket
import stat
import struct
import sys
import threading

failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def connect(kind, port, path):
    if kind == "unix":
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(10)
        s.connect(path)
        return s
    return socket.create_connection(("127.0.0.1", port), timeout=10)


def read_response(s, buf=b""):
    """Reads one response (Content-Length or chunked). Returns (status, headers, body, rest)."""
    while b"\r\n\r\n" not in buf:
        data = s.recv(65536)
        if not data:
            raise ConnectionError("closed before headers")
        buf += data
    head, buf = buf.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split()[1])
    headers = {}
    for line in lines[1:]:
        k, _, v = line.partition(":")
        headers[k.strip().lower()] = v.strip()
    if "content-length" in headers:
        n = int(headers["content-length"])
        while len(buf) < n:
            data = s.recv(65536)
            if not data:
                raise ConnectionError("closed in body")
            buf += data
        return status, headers, buf[:n], buf[n:]
    if headers.get("transfer-encoding", "").lower() == "chunked":
        body = b""
        while True:
            while b"\r\n" not in buf:
                buf += s.recv(65536)
            size_line, buf = buf.split(b"\r\n", 1)
            size = int(size_line.split(b";")[0], 16)
            while len(buf) < size + 2:
                data = s.recv(65536)
                if not data:
                    raise ConnectionError("closed in chunk")
                buf += data
            body += buf[:size]
            buf = buf[size + 2:]
            if size == 0:
                return status, headers, body, buf
    # Read to close.
    while True:
        data = s.recv(65536)
        if not data:
            return status, headers, buf, b""
        buf += data


def request(kind, port, path, method="GET", target="/", body=b"", sock=None):
    s = sock or connect(kind, port, path)
    req = f"{method} {target} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n\r\n".encode() + body
    s.sendall(req)
    status, headers, data, _ = read_response(s)
    if sock is None:
        s.close()
    return status, headers, data


def ws_echo(port, path):
    s = connect("unix", port, path)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET /echo HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    buf = b""
    while b"\r\n\r\n" not in buf:
        buf += s.recv(4096)
    head, buf = buf.split(b"\r\n\r\n", 1)
    if not head.startswith(b"HTTP/1.1 101"):
        return head.split(b"\r\n")[0].decode()
    payload = b"over the socket"
    mask = os.urandom(4)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(payload))
    s.sendall(bytes([0x81, 0x80 | len(payload)]) + mask + masked)
    while len(buf) < 2:
        buf += s.recv(4096)
    n = buf[1] & 0x7F
    while len(buf) < 2 + n:
        buf += s.recv(4096)
    s.close()
    return buf[2:2 + n].decode()


def main():
    port, path = int(sys.argv[1]), sys.argv[2]

    mode = stat.S_IMODE(os.stat(path).st_mode)
    check("socket mode is 0600", mode == 0o600, oct(mode))

    for kind in ("tcp", "unix"):
        for target, want in (("/health", b"ok"), ("/zig", b"ok")):
            status, _, body = request(kind, port, path, target=target)
            check(f"{kind} GET {target}", status == 200 and body == want, f"{status} {body!r}")

    s = connect("unix", port, path)
    answers = [request("unix", port, path, target="/health", sock=s)[2] for _ in range(20)]
    s.close()
    check("unix keep-alive: 20 requests on one connection", answers == [b"ok"] * 20, repr(answers[:3]))

    _, _, body = request("unix", port, path, target="/peer")
    check("unix ctx:peer() is this process's user", body.startswith(f"uid={os.getuid()} ".encode()), body.decode())
    check("unix ctx:peer() reports the pid", body.endswith(f"pid={os.getpid()}".encode()), body.decode())
    _, _, body = request("tcp", port, path, target="/peer")
    check("tcp ctx:peer() is nil", body == b"tcp", body.decode())

    status, _, body = request("tcp", port, path, method="POST", target="/local", body=b"hi")
    check("local-only route refuses TCP", status == 403, f"{status} {body!r}")
    status, _, body = request("unix", port, path, method="POST", target="/local", body=b"hi")
    check("local-only route serves the socket", status == 200 and body == b"local hi", f"{status} {body!r}")

    check("unix WebSocket echo", ws_echo(port, path) == "over the socket")

    status, headers, body = request("unix", port, path, target="/events")
    ticks = [line for line in body.decode().splitlines() if line.startswith("data:")]
    check("unix SSE", status == 200 and headers.get("content-type", "").startswith("text/event-stream")
          and ticks == ["data: tick 1", "data: tick 2", "data: tick 3"], f"{status} {ticks}")

    status, _, body = request("unix", port, path, target="/chunks")
    check("unix 4 MiB chunked stream", status == 200 and len(body) == 64 * 65536, f"{status} {len(body)}")

    results = []

    def client():
        try:
            results.append(request("unix", port, path, target="/zig")[2])
        except OSError as e:
            results.append(repr(e).encode())

    threads = [threading.Thread(target=client) for _ in range(16)]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    check("16 concurrent unix clients", results == [b"ok"] * 16, repr(results[:3]))

    if failures:
        print(f"{len(failures)} failed: {', '.join(failures)}")
        sys.exit(1)


if __name__ == "__main__":
    main()
