#!/usr/bin/env python3
"""WebSocket acceptance checks against fixtures/apps/websocket-service.

Standard library only: a minimal RFC 6455 client over a raw socket.
Usage: websocket_client.py <port>
"""
import base64
import hashlib
import os
import socket
import struct
import sys
import time
import urllib.request

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
failures = []


def check(cond, what):
    print(("  ok    " if cond else "  FAIL  ") + what)
    if not cond:
        failures.append(what)


class Client:
    def __init__(self, port, path, headers=None):
        self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
        key = base64.b64encode(os.urandom(16)).decode()
        fields = {"Host": f"127.0.0.1:{port}", "Upgrade": "websocket", "Connection": "Upgrade",
                  "Sec-WebSocket-Key": key, "Sec-WebSocket-Version": "13"}
        fields.update(headers or {})
        lines = [f"GET {path} HTTP/1.1"] + [f"{name}: {value}" for name, value in fields.items()]
        self.sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            chunk = self.sock.recv(1)
            if not chunk:
                break
            head += chunk
        self.head = head.decode(errors="replace")
        self.status = int(self.head.split(" ")[1]) if self.head.startswith("HTTP/1.1") else 0
        expected = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
        self.accept_ok = f"sec-websocket-accept: {expected}" in self.head.lower().replace(expected.lower(), expected)

    def send(self, payload, opcode=0x1, fin=True, mask=True):
        if isinstance(payload, str):
            payload = payload.encode()
        b0 = (0x80 if fin else 0) | opcode
        n = len(payload)
        if n < 126:
            head = struct.pack("!BB", b0, (0x80 if mask else 0) | n)
        elif n < 65536:
            head = struct.pack("!BBH", b0, (0x80 if mask else 0) | 126, n)
        else:
            head = struct.pack("!BBQ", b0, (0x80 if mask else 0) | 127, n)
        if mask:
            key = os.urandom(4)
            payload = bytes(b ^ key[i % 4] for i, b in enumerate(payload))
            head += key
        self.sock.sendall(head + payload)

    def recv_exact(self, n):
        data = b""
        while len(data) < n:
            chunk = self.sock.recv(n - len(data))
            if not chunk:
                raise ConnectionError("closed")
            data += chunk
        return data

    def recv(self):
        b0, b1 = self.recv_exact(2)
        n = b1 & 0x7F
        if n == 126:
            n = struct.unpack("!H", self.recv_exact(2))[0]
        elif n == 127:
            n = struct.unpack("!Q", self.recv_exact(8))[0]
        return b0 & 0x0F, self.recv_exact(n)

    def recv_data(self):
        """Next text/binary/close frame, answering pings on the way."""
        while True:
            op, data = self.recv()
            if op == 0x9:
                self.send(data, opcode=0xA)
                continue
            return op, data

    def closed(self, wait=2.0):
        """True when the server ends the connection within `wait` seconds.
        Frames (pings included) are read and ignored, never answered."""
        deadline = time.time() + wait
        while True:
            left = deadline - time.time()
            if left <= 0:
                return False
            self.sock.settimeout(left)
            try:
                if self.sock.recv(4096) == b"":
                    return True
            except (ConnectionResetError, BrokenPipeError):
                return True
            except socket.timeout:
                return False

    def close(self):
        self.sock.close()


def close_code(data):
    return struct.unpack("!H", data[:2])[0] if len(data) >= 2 else None


def main():
    port = int(sys.argv[1])

    c = Client(port, "/echo")
    check(c.status == 101 and c.accept_ok, "upgrade answers 101 with the right Sec-WebSocket-Accept")
    op, data = c.recv_data()
    check(op == 0x1 and data.startswith(b"welcome "), "open event runs the handler")
    c.send("hello")
    check(c.recv_data() == (0x1, b"hello"), "text echo")
    c.send(b"\x00\xffbin", opcode=0x2)
    check(c.recv_data() == (0x2, b"\x00\xffbin"), "binary echo keeps the kind")
    c.send("count")
    c.send("count")
    check(c.recv_data()[1] == b"count 1" and c.recv_data()[1] == b"count 2", "per-connection state between messages")
    c.send("reply")
    check(c.recv_data() == (0x1, b"replied"), "a handler's response body is sent as the reply")
    c.send("frag", fin=False)
    c.send("", opcode=0x9)
    op, _ = c.recv()
    check(op == 0xA, "ping answered with pong mid-fragmentation")
    c.send("mented", opcode=0x0)
    check(c.recv_data() == (0x1, b"fragmented"), "fragments assembled")
    big = "x" * 70000
    c.send(big)
    check(c.recv_data() == (0x1, big.encode()), "64-bit length frames")
    c.send("bye")
    op, data = c.recv_data()
    check(op == 0x8 and close_code(data) == 4000 and data[2:] == b"asked to leave", "handler-initiated close with code and reason")
    c.send(struct.pack("!H", 4000), opcode=0x8)
    check(c.closed(), "connection ends after the close handshake")
    c.close()

    c = Client(port, "/echo")
    c.recv_data()
    c.send("boom")
    op, data = c.recv_data()
    check(op == 0x8 and close_code(data) == 1011, "handler error closes with 1011")
    c.close()

    c = Client(port, "/echo")
    c.recv_data()
    c.send("unmasked", mask=False)
    op, data = c.recv_data()
    check(op == 0x8 and close_code(data) == 1002, "unmasked client frame closes with 1002")
    c.close()

    c = Client(port, "/echo")
    c.recv_data()
    c.send(b"\xc3\x28")
    op, data = c.recv_data()
    check(op == 0x8 and close_code(data) == 1007, "invalid UTF-8 text closes with 1007")
    c.close()

    # Rooms and publishing
    a, b, other = Client(port, "/rooms/lobby"), Client(port, "/rooms/lobby"), Client(port, "/rooms/elsewhere")
    time.sleep(0.2)
    a.send("hi all")
    check(b.recv_data() == (0x1, b"hi all"), "room members hear each other")
    a.sock.settimeout(0.5)
    try:
        a.recv()
        heard_self = True
    except socket.timeout:
        heard_self = False
    check(not heard_self, "the sender is skipped")
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rooms/lobby/announce", data=b"from http", method="POST")
    delivered = urllib.request.urlopen(req, timeout=5).read()
    check(delivered == b"2", "HTTP handlers publish to WebSocket subscribers (2 delivered)")
    a.sock.settimeout(5)
    check(a.recv_data() == (0x1, b"from http") and b.recv_data() == (0x1, b"from http"), "both members got it")
    other.sock.settimeout(0.5)
    try:
        other.recv()
        leaked = True
    except socket.timeout:
        leaked = False
    check(not leaked, "other rooms do not")
    a.close()
    time.sleep(0.3)
    delivered = urllib.request.urlopen(urllib.request.Request(f"http://127.0.0.1:{port}/rooms/lobby/announce", data=b"x", method="POST"), timeout=5).read()
    check(delivered == b"1", "a closed connection leaves its topics")
    b.close()
    other.close()

    # Limits
    s1 = Client(port, "/small")
    s2 = Client(port, "/small")
    check(s1.status == 101 and s2.status == 503, "max_connections refuses with 503")
    s2.close()
    s1.send("x" * 17)
    op, data = s1.recv_data()
    check(op == 0x8 and close_code(data) == 1009, "oversized message closes with 1009")
    s1.close()
    time.sleep(0.2)
    s3 = Client(port, "/small")
    check(s3.status == 101, "the slot is free again after close")
    s3.close()

    bad = Client(port, "/echo", headers={"Sec-WebSocket-Version": "8"})
    check(bad.status in (400, 426), "unsupported version refused")
    bad.close()
    plain = urllib.request.urlopen(f"http://127.0.0.1:{port}/health", timeout=5).read()
    check(plain == b"ok", "plain HTTP routes unaffected")

    # Heartbeats: answered pings keep the connection; silence closes it.
    h = Client(port, "/heartbeat")
    pings = 0
    h.sock.settimeout(2)
    deadline = time.time() + 1.5
    while time.time() < deadline:
        op, data = h.recv()
        if op == 0x9:
            pings += 1
            h.send(data, opcode=0xA)
    check(pings >= 3, f"server pings every interval ({pings} in 1.5 s)")
    h.send("still here")
    check(h.recv_data() == (0x1, b"still here"), "connection alive while pongs come back")
    h.close()
    quiet = Client(port, "/heartbeat")
    check(quiet.closed(wait=3.0), "a silent peer is dropped after the idle timeout")
    quiet.close()

    # Zig handler through the typed route context.
    z = Client(port, "/zig")
    check(z.recv_data() == (0x1, b"zig:open"), "zig handler: open event")
    z.send("a")
    z.send("b")
    check(z.recv_data() == (0x1, b"zig:a:1") and z.recv_data() == (0x1, b"zig:b:2"), "zig handler: echo with per-connection state")
    z.send(b"\x01\x02", opcode=0x2)
    check(z.recv_data() == (0x2, b"zig:\x01\x02:3"), "zig handler: binary kind kept")
    z.send("reply")
    check(z.recv_data() == (0x1, b"zig:replied"), "zig handler: staged response is the reply")
    z2 = Client(port, "/zig")
    z2.recv_data()
    time.sleep(0.1)
    z2.send("shout")
    check(z.recv_data() == (0x1, b"zig:shout"), "zig handler: publish reaches the other subscriber")
    z2.close()
    z.send("bye")
    op, data = z.recv_data()
    check(op == 0x8 and close_code(data) == 4001, "zig handler: close with code")
    z.close()

    # Pipelines: Zig pre-handler hook, Zig handle stage, post-handler hook.
    g = Client(port, "/guarded")
    check(g.status == 101, "pipeline route upgrades")
    g.send("one")
    check(g.recv_data() == (0x1, b"guarded:one:1"), "pipeline: hook runs before the handle stage")
    g.send("ping-after")
    check(g.recv_data() == (0x1, b"guarded:ping-after:2") and g.recv_data() == (0x1, b"after-hook"),
          "pipeline: post-handler hook runs after it")
    g.send("forbidden thing")
    op, data = g.recv_data()
    check(op == 0x8 and close_code(data) == 4003, "pipeline: a hook closing the connection stops the pipeline")
    g.sock.settimeout(0.5)
    try:
        extra = g.recv()
    except (socket.timeout, ConnectionError):
        extra = None
    check(extra is None, "pipeline: no handler reply after the hook closed")
    g.close()
    lp = Client(port, "/lua-pipeline")
    lp.send("x")
    check(lp.recv_data() == (0x1, b"lua:x:1"), "pipeline: Zig hook around a Lua handle stage")
    lp.close()

    # Abrupt disconnect: the server keeps serving.
    gone = Client(port, "/echo")
    gone.sock.close()
    time.sleep(0.2)
    again = Client(port, "/echo")
    check(again.status == 101, "server unaffected by an abrupt disconnect")
    again.close()

    print(f"\nwebsocket acceptance: {'all checks passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
