#!/usr/bin/env python3
"""Opens idle keep-alive and WebSocket connections to the capacity fixture and
holds them until killed (bench/strategies.sh). Prints how many were accepted;
a strategy that cannot hold them shows up as refused or unanswered ones.

Usage: strategy_hold.py <port> <http-conns> <ws-conns> <ready-file>
"""
import base64
import os
import selectors
import socket
import sys
import time


def main():
    port, n_http, n_ws, ready_file = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
    sel = selectors.DefaultSelector()
    want = {}
    held = []
    for i in range(n_http + n_ws):
        try:
            s = socket.create_connection(("127.0.0.1", port), timeout=5)
        except OSError:
            continue
        if i < n_http:
            s.sendall(b"GET /health HTTP/1.1\r\nHost: x\r\n\r\n")
            want[s] = b"HTTP/1.1 200"
        else:
            key = base64.b64encode(os.urandom(16)).decode()
            s.sendall(("GET /idle HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                       f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
            want[s] = b"HTTP/1.1 101"
        s.setblocking(False)
        sel.register(s, selectors.EVENT_READ)
        held.append(s)
    answered = {"http": 0, "ws": 0}
    deadline = time.time() + 15
    while want and time.time() < deadline:
        for key, _ in sel.select(timeout=0.5):
            s = key.fileobj
            try:
                data = s.recv(4096)
            except OSError:
                data = b""
            prefix = want.pop(s, None)
            sel.unregister(s)
            if prefix and data.startswith(prefix):
                answered["http" if prefix.endswith(b"200") else "ws"] += 1
    with open(ready_file, "w") as f:
        f.write(f"{answered['http']} {answered['ws']}\n")
    while True:
        time.sleep(60)


if __name__ == "__main__":
    main()
