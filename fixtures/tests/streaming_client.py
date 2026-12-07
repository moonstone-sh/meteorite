#!/usr/bin/env python3
"""Streaming and SSE acceptance checks against fixtures/apps/stream-service.

Standard library only. Usage: streaming_client.py <port> <server-pid> <fixture-dir>
The fixture dir holds big.bin and small.txt, written by fixtures/tests/streaming.sh.
"""
import hashlib
import http.client
import os
import queue
import socket
import sys
import threading
import time

failures = []


def check(cond, what):
    print(("  ok    " if cond else "  FAIL  ") + what)
    if not cond:
        failures.append(what)


def peak_rss_kib(pid):
    with open(f"/proc/{pid}/status") as status:
        for line in status:
            if line.startswith("VmHWM:"):
                return int(line.split()[1])
    return 0


def conn(port, timeout=10):
    return http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)


class SSE:
    """Minimal EventSource: events as dicts, comments counted."""

    def __init__(self, port, path, headers=None):
        self.c = conn(port, timeout=10)
        self.c.request("GET", path, headers=headers or {})
        self.resp = self.c.getresponse()
        self.comments = 0
        self.retry = None

    def next_event(self):
        event = {"data": []}
        while True:
            raw = self.resp.readline()
            if not raw:
                return None
            line = raw.decode().rstrip("\r\n")
            if line == "":
                if event["data"] or "event" in event:
                    event["data"] = "\n".join(event["data"])
                    return event
                continue
            if line.startswith(":"):
                self.comments += 1
                continue
            field, _, value = line.partition(":")
            value = value[1:] if value.startswith(" ") else value
            if field == "data":
                event["data"].append(value)
            elif field == "retry":
                self.retry = int(value)
            else:
                event[field] = value

    def close(self):
        # Abrupt: drop the socket without reading the rest.
        self.resp.fp = None
        self.c.sock.shutdown(socket.SHUT_RDWR)
        self.c.sock.close()


def main():
    port, pid, fixture = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    big = open(os.path.join(fixture, "big.bin"), "rb").read()
    small = open(os.path.join(fixture, "small.txt"), "rb").read()

    # Producer stops are published to "producer"; listen from the start.
    stops = queue.Queue()
    log = SSE(port, "/producer-log")
    # The handler comments "ready" once it is subscribed; wait for it.
    while not log.resp.readline().startswith(b": ready"):
        pass

    def listen():
        while True:
            try:
                e = log.next_event()
            except Exception:
                return
            if e is None:
                return
            stops.put(e["data"])
    threading.Thread(target=listen, daemon=True).start()

    def stopped(prefix, wait=5):
        deadline = time.time() + wait
        while time.time() < deadline:
            try:
                msg = stops.get(timeout=max(0.05, deadline - time.time()))
            except queue.Empty:
                return None
            if msg.startswith(prefix):
                return msg
        return None

    # Files: bounded memory whatever the size.
    c = conn(port)
    c.request("GET", "/health")
    c.getresponse().read()
    baseline = peak_rss_kib(pid)
    c.request("GET", "/files/big")
    r = c.getresponse()
    check(r.status == 200 and int(r.getheader("content-length")) == len(big), f"send_file: content-length {len(big)} (no chunking)")
    h = hashlib.sha256()
    got = 0
    while True:
        part = r.read(1 << 20)
        if not part:
            break
        h.update(part)
        got += len(part)
        if got == 1 << 20:
            time.sleep(1.0)  # a slow reader: the server must wait, not buffer
    check(h.hexdigest() == hashlib.sha256(big).hexdigest(), f"send_file: {len(big) >> 20} MiB body intact through a slow reader")
    grown = peak_rss_kib(pid) - baseline
    check(grown < 16 * 1024, f"send_file: server peak memory grew {grown} KiB for a {len(big) >> 20} MiB file (< 16 MiB)")
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "keep-alive connection reusable after a file")
    c.close()

    c = conn(port)
    c.request("HEAD", "/files/big")
    r = c.getresponse()
    check(r.status == 200 and int(r.getheader("content-length")) == len(big) and r.read() == b"", "HEAD: length, no body")
    c.close()

    c = conn(port)
    c.request("GET", "/files/download")
    r = c.getresponse()
    body = r.read()
    disposition = r.getheader("content-disposition") or ""
    check(body == small and "filename*=UTF-8''pack%20%C3%B1.mrpack" in disposition and r.getheader("x-fixture") == "yes",
          "download name (RFC 5987) and extra headers")
    c.request("GET", "/files/missing")
    r = c.getresponse()
    check(r.status == 404 and r.read() == b"not found", "missing file reported to the handler (404)")
    c.close()

    # Streams
    c = conn(port)
    c.request("GET", "/chunked/64")
    r = c.getresponse()
    body = r.read()
    check(r.getheader("transfer-encoding") == "chunked" and r.getheader("x-stream") == "chunked" and len(body) == 64 * 65536,
          "chunked stream with headers (4 MiB)")
    c.request("GET", "/fixed")
    r = c.getresponse()
    check(r.getheader("content-length") == "10" and r.read() == b"helloworld", "fixed-length stream written in pieces")
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "keep-alive connection reusable after streams")
    c.close()

    # Disconnects stop producers.
    c = conn(port)
    c.request("GET", "/chunked/100000")
    r = c.getresponse()
    r.read(1 << 20)
    c.sock.shutdown(socket.SHUT_RDWR)
    c.sock.close()
    msg = stopped("chunked stopped")
    check(msg is not None, f"chunked producer stops when the client leaves ({msg})")

    c = conn(port)
    c.request("GET", "/files/big")
    r = c.getresponse()
    r.read(1 << 20)
    c.sock.shutdown(socket.SHUT_RDWR)
    c.sock.close()
    check(stopped("file stopped") is not None, "file stream stops when the client leaves")

    # SSE
    s = SSE(port, "/events", headers={"Last-Event-ID": "7"})
    check(s.resp.getheader("content-type", "").startswith("text/event-stream")
          and s.resp.getheader("cache-control") == "no-cache", "SSE headers")
    first = s.next_event()
    check(first == {"data": "hello", "event": "greeting", "id": "7"} and s.retry == 1500, "first event, Last-Event-ID, retry")
    c = conn(port)
    c.request("POST", "/news", body=b"line one\nline two")
    delivered = c.getresponse().read()
    check(delivered == b"1", "HTTP publish reaches the stream (1 delivered)")
    e = s.next_event()
    check(e == {"data": "line one\nline two", "event": "news", "id": "1"}, "published message arrives as an event (multi-line data)")
    before = s.comments
    s.c.sock.settimeout(3)
    t0 = time.time()
    while s.comments == before and time.time() - t0 < 2:
        if s.resp.readline().startswith(b":"):
            s.comments += 1
    check(s.comments > before, f"keep-alive comments while idle ({time.time() - t0:.2f}s)")
    s.close()
    msg = stopped("events stopped")
    check(msg == "events stopped: closed", f"idle SSE producer notices the disconnect ({msg})")
    c.request("POST", "/news", body=b"x")
    check(c.getresponse().read() == b"0", "a closed stream leaves its topics")
    c.close()

    t = SSE(port, "/ticker")
    ticks = [t.next_event()["data"] for _ in range(3)]
    check(ticks == ["tick 1", "tick 2", "tick 3"], "ticker producer streams")
    t.close()
    check(stopped("ticker stopped") is not None, "a sending producer stops when the client leaves")

    # Zig handlers
    c = conn(port)
    c.request("GET", "/zig/file")
    r = c.getresponse()
    check(r.read() == small and 'filename="zig.txt"' in (r.getheader("content-disposition") or ""), "zig: sendFile")
    c.request("GET", "/zig/chunked")
    r = c.getresponse()
    check(r.read() == b"part0;part1;part2;" and r.getheader("transfer-encoding") == "chunked", "zig: chunked stream")
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "zig: keep-alive reusable after a stream")
    z = SSE(port, "/zig/events")
    check(z.next_event() == {"data": "zig hello", "event": "greeting"}, "zig: SSE greeting")
    c.request("POST", "/zig/news", body=b"from http")
    check(c.getresponse().read() == b"1", "zig: SSE subscriber counted")
    check(z.next_event() == {"data": "from http", "event": "zig-news"}, "zig: published message forwarded")
    z.close()
    time.sleep(1.5)
    c.request("POST", "/zig/news", body=b"x")
    check(c.getresponse().read() == b"0", "zig: SSE producer ended after the disconnect")
    c.close()

    c = conn(port)
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "server healthy after the disconnects")
    c.close()

    print(f"\nstreaming acceptance: {'all checks passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
