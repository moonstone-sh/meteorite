#!/usr/bin/env python3
"""Lifecycle acceptance checks against fixtures/apps/lifecycle-service:
start/stop hooks, timers, named tasks and outgoing WebSockets
(docs/lifecycle.md).

Standard library only. Usage: lifecycle_client.py <port> <peer-port> <log> <server-pid>
<peer-port> is where this script runs a scripted WebSocket server for the
cases the app's own routes cannot produce (abrupt disconnect, masked frames,
refused or stalled handshakes, shutdown).
"""
import base64
import hashlib
import os
import signal
import socket
import struct
import sys
import threading
import time
import urllib.request

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from websocket_client import Client, check, failures  # noqa: E402

GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
PORT = int(sys.argv[1])
PEER_PORT = int(sys.argv[2])
LOG = sys.argv[3]
SERVER_PID = int(sys.argv[4])


def post(path, body=b""):
    request = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data=body, method="POST")
    with urllib.request.urlopen(request, timeout=5) as response:
        return response.read().decode()


class Events:
    """Collects the "events" topic with arrival times."""

    def __init__(self):
        self.client = Client(PORT, "/events")
        self.items = []
        self.lock = threading.Lock()
        opcode, data = self.client.recv()
        assert data == b"subscribed", data
        self.client.sock.settimeout(None)
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        try:
            while True:
                opcode, data = self.client.recv()
                if opcode == 0x9:
                    self.client.send(data, opcode=0xA)
                    continue
                if opcode == 0x8:
                    return
                with self.lock:
                    self.items.append((time.monotonic(), data.decode(errors="replace")))
        except (ConnectionError, OSError):
            pass

    def since(self, t0, prefix=""):
        with self.lock:
            return [(t, text) for t, text in self.items if t >= t0 and text.startswith(prefix)]

    def wait_for(self, text, t0, timeout=3.0):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            for t, item in self.since(t0):
                if item == text:
                    return t
            time.sleep(0.01)
        return None


# --- scripted peer --------------------------------------------------------

peer_seen = {}


def peer_frame(opcode, payload, mask=False):
    head = struct.pack("!BB", 0x80 | opcode, (0x80 if mask else 0) | len(payload))
    if mask:
        key = os.urandom(4)
        return head + key + bytes(b ^ key[i % 4] for i, b in enumerate(payload))
    return head + payload


def peer_conn(conn):
    conn.settimeout(10)
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = conn.recv(1024)
        if not chunk:
            return
        head += chunk
    text = head.decode(errors="replace")
    path = text.split(" ")[1]
    lower = text.lower()
    peer_seen[path] = {"x-probe": "x-probe: 1" in lower, "close": None}
    if path == "/silent":
        time.sleep(3)
        return
    if path == "/refuse":
        conn.sendall(b"HTTP/1.1 403 Forbidden\r\ncontent-length: 0\r\n\r\n")
        return
    key = [line.split(":", 1)[1].strip() for line in text.split("\r\n") if line.lower().startswith("sec-websocket-key:")][0]
    accept = base64.b64encode(hashlib.sha1((key + GUID).encode()).digest()).decode()
    conn.sendall(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                  f"Sec-WebSocket-Accept: {accept}\r\n\r\n").encode())
    if path == "/drop":
        time.sleep(0.2)
        conn.close()
        return
    if path == "/masked":
        conn.sendall(peer_frame(0x1, b"masked", mask=True))
    # /hold (and /masked afterwards): read client frames until a close.
    buf = b""
    while True:
        try:
            chunk = conn.recv(4096)
        except OSError:
            return
        if not chunk:
            return
        buf += chunk
        while len(buf) >= 2:
            b0, b1 = buf[0], buf[1]
            n = b1 & 0x7F
            off = 2
            if n == 126:
                if len(buf) < 4:
                    break
                n = struct.unpack("!H", buf[2:4])[0]
                off = 4
            masked = b1 & 0x80
            if len(buf) < off + (4 if masked else 0) + n:
                break
            key = buf[off:off + 4] if masked else b"\0\0\0\0"
            off += 4 if masked else 0
            payload = bytes(b ^ key[i % 4] for i, b in enumerate(buf[off:off + n]))
            buf = buf[off + n:]
            peer_seen[path]["masked_frames"] = bool(masked)
            if b0 & 0x0F == 0x8:
                peer_seen[path]["close"] = struct.unpack("!H", payload[:2])[0] if len(payload) >= 2 else 1005
                conn.sendall(peer_frame(0x8, payload[:2]))
                conn.close()
                return
            if b0 & 0x0F == 0x9:
                conn.sendall(peer_frame(0xA, payload))


def peer_server(listener):
    while True:
        conn, _ = listener.accept()
        threading.Thread(target=peer_conn, args=(conn,), daemon=True).start()


def main():
    listener = socket.socket()
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("127.0.0.1", PEER_PORT))
    listener.listen(16)
    threading.Thread(target=peer_server, args=(listener,), daemon=True).start()

    events = Events()

    print("hooks")
    lines = open(LOG).read().split()
    starts = [line for line in lines if line.startswith("start")]
    check(starts == ["start:1:start", "start:3"], f"start hooks ran in order, a failing one skipped: {starts}")
    deadline = time.monotonic() + 2
    while "task:hook" not in open(LOG).read().split() and time.monotonic() < deadline:
        time.sleep(0.02)
    check("task:hook" in open(LOG).read().split(), "a start hook scheduled a task with ctx:after")

    print("declared timers")
    t0 = time.monotonic()
    time.sleep(1.6)
    ticks = [t for t, _ in events.since(t0 + 0.05, "tick") if t < t0 + 1.55]
    gaps = [b - a for a, b in zip(ticks, ticks[1:])]
    mean = sum(gaps) / len(gaps) if gaps else 0
    check(13 <= len(ticks) <= 17, f"every(100): {len(ticks)} ticks in 1.5 s")
    check(0.085 <= mean <= 0.115, f"every(100): mean gap {mean * 1000:.1f} ms")
    check(all(g < 0.2 for g in gaps), f"every(100): largest gap {max(gaps) * 1000 if gaps else 0:.1f} ms")
    faulty = events.since(t0, "faulty faulty")
    check(len(faulty) >= 9, f"a timer that raises keeps running ({len(faulty)} runs in 1.6 s)")
    time.sleep(0.4)
    once = events.since(0, "after once")
    check(len(once) == 1, f"after(1500) fired once ({len(once)})")

    print("ctx:after / ctx:every / ctx:cancel")
    t0 = time.monotonic()
    post("/after?ms=150&data=a")
    t = events.wait_for("later a", t0)
    check(t is not None and 0.13 <= t - t0 <= 0.4, f"ctx:after(150) fired after {((t or t0) - t0) * 1000:.0f} ms")
    timer_id = post("/after?ms=300&data=c")
    check(post(f"/cancel?id={timer_id}") == "true", "ctx:cancel of a pending timer returns true")
    check(post(f"/cancel?id={timer_id}") == "false", "ctx:cancel of a cancelled timer returns false")
    time.sleep(0.5)
    check(not events.since(t0, "later c"), "a cancelled timer does not fire")
    t0 = time.monotonic()
    beat_id = post("/every?ms=50&data=b")
    time.sleep(0.53)
    beats = events.since(t0, "beat b")
    check(8 <= len(beats) <= 12, f"ctx:every(50): {len(beats)} beats in 0.53 s")
    check(post(f"/cancel?id={beat_id}") == "true", "ctx:cancel of a repeating timer")
    time.sleep(0.1)
    t1 = time.monotonic()
    time.sleep(0.3)
    check(not events.since(t1, "beat b"), "no beats after cancel")
    unknown = post("/after-unknown")
    check(unknown.startswith("false") and "no task named 'nope'" in unknown, f"unknown task name raises: {unknown}")

    print("client against the server's own routes")
    url = f"ws://127.0.0.1:{PORT}/echo"
    t0 = time.monotonic()
    cid = post(f"/connect?url={url}&label=first&greet=1")
    check(cid.isdigit(), f"ws_connect returns an id ({cid})")
    pre = f"client {cid} "
    check(events.wait_for(pre + "open first", t0) is not None, "open event, state seeded from ws_connect")
    check(events.wait_for(pre + "text hello", t0) is not None, "text round trip")
    check(events.wait_for(pre + "binary 3", t0) is not None, "binary round trip")
    t0 = time.monotonic()
    check(post(f"/send?id={cid}&kind=text", b"from http") == "true true", "ctx:ws_send by id")
    check(events.wait_for(pre + "text from http", t0) is not None, "message sent by id echoed")
    post(f"/send?id={cid}&kind=binary", b"\x00" * 10)
    check(events.wait_for(pre + "binary 10", t0) is not None, "binary sent by id echoed")
    post(f"/send?id={cid}", b"reply-me")
    check(events.wait_for(pre + "text replied", t0) is not None, "a returned body replies, as for server routes")
    too_big = post(f"/send?id={cid}", b"x" * 2000)
    check(too_big.startswith("false") and "max_message_bytes" in too_big, f"sending over max_message_bytes raises: {too_big}")
    t0 = time.monotonic()
    check(post(f"/close?id={cid}&code=4001") == "true", "ctx:ws_close by id")
    check(events.wait_for(pre + "close 4001", t0) is not None, "close handshake started by the client")
    check(post(f"/send?id={cid}", b"late") == "true false", "ctx:ws_send to a closed id returns false")
    check(post(f"/close?id={cid}") == "false", "ctx:ws_close of a closed id returns false")

    t0 = time.monotonic()
    cid = post(f"/connect?url={url}")
    pre = f"client {cid} "
    events.wait_for(pre + "open none", t0)
    post(f"/send?id={cid}", b"bye")
    check(events.wait_for(pre + "close 4000", t0) is not None, "close handshake started by the server")

    t0 = time.monotonic()
    cid = post(f"/connect?url={url}")
    pre = f"client {cid} "
    events.wait_for(pre + "open none", t0)
    post(f"/send?id={cid}", b"big")
    check(events.wait_for(pre + "close 1009", t0) is not None, "a message over max_message_bytes closes with 1009")

    t0 = time.monotonic()
    cid = post(f"/connect?url=ws://127.0.0.1:{PORT}/heartbeat")
    pre = f"client {cid} "
    events.wait_for(pre + "open none", t0)
    time.sleep(1.5)
    post(f"/send?id={cid}", b"x")
    check(events.wait_for(pre + "text still here x", t0) is not None, "pings and pongs keep an idle connection open (1.5 s, idle timeout 600 ms)")
    check(not events.since(t0, pre + "close"), "no close while idle")
    post(f"/close?id={cid}")

    print("max_connections")
    first = post(f"/connect?client=single&url={url}")
    second = post(f"/connect?client=single&url={url}")
    check(first.isdigit() and second == "nil too many connections", f"max_connections = 1: {first}, {second}")
    t0 = time.monotonic()
    time.sleep(0.2)
    post(f"/close?id={first}")
    events.wait_for("single close 1000", t0)
    time.sleep(0.1)
    third = post(f"/connect?client=single&url={url}")
    check(third.isdigit(), f"a slot frees when its connection closes: {third}")
    post(f"/close?id={third}")

    print("bad urls")
    bad = post("/connect-bad?url=wss://example.com/")
    check(bad.startswith("false") and "wss:// is not supported" in bad, f"wss refused: {bad}")
    bad = post("/connect-bad?url=http://example.com/")
    check(bad.startswith("false") and "not a ws:// URL" in bad, f"http refused: {bad}")

    print("client against a scripted peer")
    peer = f"ws://127.0.0.1:{PEER_PORT}"
    t0 = time.monotonic()
    cid = post(f"/connect?url={peer}/drop")
    pre = f"client {cid} "
    check(events.wait_for(pre + "close 1006", t0) is not None, "abrupt disconnect: close 1006")
    check(peer_seen.get("/drop", {}).get("x-probe"), "extra handshake headers reach the peer")
    t0 = time.monotonic()
    cid = post(f"/connect?url={peer}/masked")
    pre = f"client {cid} "
    check(events.wait_for(pre + "close 1002", t0) is not None, "a masked server frame: close 1002")
    t0 = time.monotonic()
    cid = post(f"/connect?url={peer}/refuse")
    pre = f"client {cid} "
    check(events.wait_for(pre + "error handshake refused (4xx)", t0) is not None, "refused handshake: error event")
    check(events.wait_for(pre + "close 1006", t0) is not None, "refused handshake: then close 1006")
    t0 = time.monotonic()
    cid = post(f"/connect?url={peer}/silent")
    pre = f"client {cid} "
    t = events.wait_for(pre + "error connect timed out", t0)
    check(t is not None and t - t0 < 1.5, "stalled handshake: connect timeout (500 ms)")
    check(events.wait_for(pre + "close 1006", t0) is not None, "connect timeout: then close 1006")
    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    closed_port = closed.getsockname()[1]
    closed.close()
    t0 = time.monotonic()
    cid = post(f"/connect?url=ws://127.0.0.1:{closed_port}/")
    pre = f"client {cid} "
    check(events.wait_for(pre + "error connection refused", t0) is not None, "nothing listening: error event")
    check(events.wait_for(pre + "close 1006", t0) is not None, "nothing listening: then close 1006")

    print("graceful shutdown")
    t0 = time.monotonic()
    cid = post(f"/connect?url={peer}/hold")
    events.wait_for(f"client {cid} open none", t0)
    os.kill(SERVER_PID, signal.SIGTERM)
    # The server is the shell's child: wait for what shutdown does, not its exit.
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if "stop:2:stop" in open(LOG).read() and peer_seen.get("/hold", {}).get("close") is not None:
            break
        time.sleep(0.05)
    time.sleep(0.3)
    seen = peer_seen.get("/hold", {})
    check(seen.get("close") == 1001, f"shutdown closes clients with 1001 ({seen.get('close')})")
    check(seen.get("masked_frames") is True, "client frames are masked")
    lines = open(LOG).read().split()
    stops = [line for line in lines if line.startswith("stop")]
    check(stops == ["stop:1", "stop:2:stop"], f"stop hooks ran in order: {stops}")
    check("client-close:1001" in lines, "the client's close event ran during shutdown")

    if failures:
        print(f"FAIL: {len(failures)} check(s)")
        sys.exit(1)
    print("PASS")


if __name__ == "__main__":
    main()
