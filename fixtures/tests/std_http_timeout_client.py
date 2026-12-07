#!/usr/bin/env python3
"""Checks the std_http read timeout (run by fixtures/tests/std-http-timeout.sh
against a server built with -Dstd-http-timeout-ms=<timeout-ms>).

std_http serves one connection at a time: a silent or slow client holds the
others up, but no longer than the timeout, and is then disconnected.

Usage: std_http_timeout_client.py <port> <timeout-ms>
"""
import socket
import sys
import time

PORT = int(sys.argv[1])
TIMEOUT = int(sys.argv[2]) / 1000.0
SLACK = 1.5
failures = []


def check(name, ok, detail=""):
    print(("ok   " if ok else "FAIL ") + name + (f": {detail}" if detail and not ok else ""))
    if not ok:
        failures.append(name)


def connect():
    return socket.create_connection(("127.0.0.1", PORT), timeout=TIMEOUT + 10)


def read_response(s):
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
        chunk = s.recv(65536)
        if not chunk:
            raise ConnectionError("closed in body")
        body += chunk
    return int(lines[0].split()[1]), body[:length]


def fresh_request():
    """Seconds until a new client got its answer."""
    started = time.monotonic()
    with connect() as s:
        s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
        status, body = read_response(s)
    if status != 200 or body != b"ok":
        raise AssertionError(f"unexpected answer {status} {body!r}")
    return time.monotonic() - started


def closed_by_server(s, within):
    s.settimeout(within)
    try:
        return s.recv(1) == b""
    except socket.timeout:
        return False
    except ConnectionError:
        return True


def held_by(name, opener):
    s = opener()
    time.sleep(0.1)
    elapsed = fresh_request()
    check(f"{name}: the next client is answered within the timeout ({elapsed:.2f}s)", elapsed < TIMEOUT + SLACK)
    check(f"{name}: the server closed the held connection", closed_by_server(s, SLACK))
    s.close()


def silent():
    return connect()


def partial_head():
    s = connect()
    s.sendall(b"GET /health HT")
    return s


def idle_keep_alive():
    s = connect()
    s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
    status, _ = read_response(s)
    if status != 200:
        raise AssertionError(f"keep-alive request: {status}")
    return s


held_by("silent client", silent)
held_by("half a request head", partial_head)
held_by("idle keep-alive connection", idle_keep_alive)

# Pauses shorter than the timeout are fine, in the head and in the body.
pause = TIMEOUT / 3
with connect() as s:
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\n")
    time.sleep(pause)
    s.sendall(b"Content-Length: 10\r\nConnection: close\r\n\r\nhello")
    time.sleep(pause)
    s.sendall(b"world")
    status, body = read_response(s)
check("a slow client within the timeout is served", status == 200 and body == b"helloworld", f"{status} {body!r}")

# A body that stops arriving ends the request, and the server moves on.
with connect() as s:
    s.sendall(b"POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 10\r\n\r\nhello")
    time.sleep(0.1)
    elapsed = fresh_request()
    check(f"a stalled body holds the next client at most the timeout ({elapsed:.2f}s)", elapsed < TIMEOUT + SLACK)

sys.exit(1 if failures else 0)
