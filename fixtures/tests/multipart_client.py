#!/usr/bin/env python3
"""Multipart upload acceptance checks against fixtures/apps/upload-service.

Standard library only. Usage: multipart_client.py <port> <server-pid> <fixture-dir>
The fixture dir holds tmp/ (the routes' temp_dir) and saved/.
"""
import hashlib
import http.client
import os
import socket
import sys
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


BOUNDARY = "----WebKitFormBoundary7MA4YWxkTrZu0gW"


def form_body(parts, boundary=BOUNDARY):
    """parts: (name, value) for fields, (name, filename, content_type, bytes) for files."""
    out = []
    for part in parts:
        out.append(f"--{boundary}\r\n".encode())
        if len(part) == 2:
            out.append(f'Content-Disposition: form-data; name="{part[0]}"\r\n\r\n'.encode())
            out.append(part[1].encode() if isinstance(part[1], str) else part[1])
        else:
            name, filename, ctype, data = part
            out.append(f'Content-Disposition: form-data; name="{name}"; filename="{filename}"\r\n'.encode())
            out.append(f"Content-Type: {ctype}\r\n\r\n".encode())
            out.append(data)
        out.append(b"\r\n")
    out.append(f"--{boundary}--\r\n".encode())
    return b"".join(out)


def post(port, path, body, headers=None, conn=None):
    c = conn or http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    h = {"Content-Type": f"multipart/form-data; boundary={BOUNDARY}"}
    h.update(headers or {})
    c.request("POST", path, body=body, headers=h)
    r = c.getresponse()
    data = r.read()
    if conn is None:
        c.close()
    return r, data


def raw_request(port, head, body=b""):
    s = socket.create_connection(("127.0.0.1", port), timeout=10)
    s.sendall(head.encode() + body)
    return s


def main():
    port, pid, fixture = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3]
    tmp = os.path.join(fixture, "tmp")
    saved = os.path.join(fixture, "saved")

    def no_temp_files(what, wait=3):
        deadline = time.time() + wait
        while os.listdir(tmp) and time.time() < deadline:
            time.sleep(0.05)
        left = os.listdir(tmp)
        check(not left, f"{what}: no temp files left ({len(left)})")

    def healthy(what):
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        c.request("GET", "/health")
        check(c.getresponse().read() == b"ok", what)
        c.close()

    multipart_head = "POST {path} HTTP/1.1\r\nHost: x\r\n{extra}Content-Type: multipart/form-data; boundary=" + BOUNDARY + "\r\n{length}\r\n"

    # Browser-style: a Chrome boundary, a Windows path in the filename, an
    # empty file input, a field holding a boundary-like line, then keep-alive.
    pack = os.urandom(3 * 1024 * 1024 + 17)
    note = f"line one\r\n--{BOUNDARY[:-3]} not a boundary"
    body = form_body([
        ("title", "My pack ñ"),
        ("note", note),
        ("keep", "yes"),
        ("pack", "C:\\Users\\me\\my pack.mrpack", "application/zip", pack),
        ("extra", "", "application/octet-stream", b""),
    ])
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=30)
    r, data = post(port, "/upload", body, conn=c)
    text = data.decode()
    check(r.status == 200 and text.startswith(f"field title=My pack ñ\nfield note={note}\nfield keep=yes\n"),
          "browser upload: fields in order, multi-line value kept")
    check(text.endswith(f"\nfile pack my pack.mrpack application/zip {len(pack)}"),
          "browser upload: file metadata, sanitized name, empty file input dropped")
    stored = open(os.path.join(saved, "my pack.mrpack"), "rb").read()
    check(hashlib.sha256(stored).digest() == hashlib.sha256(pack).digest(), "browser upload: saved file intact")
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "keep-alive connection reusable after an upload")
    c.close()
    no_temp_files("after a saved upload")

    # Unsaved files are deleted after the request.
    r, data = post(port, "/upload", form_body([("pack", "a.bin", "application/octet-stream", b"x" * 1000)]))
    check(r.status == 200 and data == b"file pack a.bin application/octet-stream 1000", "unsaved upload answered")
    no_temp_files("after an unsaved upload")

    # Zig handler
    r, data = post(port, "/zig/upload", form_body([("title", "zig"), ("keep", "yes"), ("pack", "z.mrpack", "application/zip", b"zigdata")]))
    check(r.status == 200 and data == b"zig fields=2 files=1 title=zig file=z.mrpack:7", f"zig: form ({data!r})")
    check(open(os.path.join(saved, "zig-z.mrpack"), "rb").read() == b"zigdata", "zig: Form.save")
    no_temp_files("zig handler")

    # Limits: 413, nothing left on disk.
    r, data = post(port, "/upload", form_body([("pack", "big.bin", "application/octet-stream", b"\0" * (8 * 1024 * 1024 + 1))]))
    check(r.status == 413 and data == b"multipart file too large", f"file over max_file_bytes: 413 ({r.status} {data!r})")
    no_temp_files("file over the limit")
    r, data = post(port, "/upload", form_body([(f"f{i}", "v") for i in range(9)]))
    check(r.status == 413 and data == b"too many multipart parts", "more than max_parts: 413")
    r, data = post(port, "/upload", form_body([("title", "x" * 1025)]))
    check(r.status == 413 and data == b"multipart field too large", "field over max_field_bytes: 413")
    s = raw_request(port, multipart_head.format(path="/upload", extra="", length=f"Content-Length: {10 * 1024 * 1024}\r\n"))
    check(s.recv(4096).startswith(b"HTTP/1.1 413"), "body over max_body_bytes: 413 from content-length, before the body")
    s.close()
    no_temp_files("after the 413s")

    # Malformed: 400 / 415 / 411.
    b = BOUNDARY.encode()
    r, data = post(port, "/upload", b"--" + b + b"\r\nContent-Disposition: form-data\r\n\r\nx\r\n--" + b + b"--\r\n")
    check(r.status == 400 and data == b"malformed multipart body", "part without a name: 400")
    r, data = post(port, "/upload", form_body([("pack", "a.bin", "application/octet-stream", b"data")])[:-10])
    check(r.status == 400 and data == b"multipart body ended early", "no closing boundary: 400")
    r, data = post(port, "/upload", b"{}", headers={"Content-Type": "application/json"})
    check(r.status == 415, "not multipart: 415")
    r, data = post(port, "/upload", b"x", headers={"Content-Type": "multipart/form-data"})
    check(r.status == 400 and data == b"invalid multipart boundary", "missing boundary: 400")
    s = raw_request(port, multipart_head.format(path="/upload", extra="Transfer-Encoding: chunked\r\n", length=""), b"0\r\n\r\n")
    check(s.recv(4096).startswith(b"HTTP/1.1 411"), "chunked upload: 411")
    s.close()
    no_temp_files("after malformed bodies")

    # Aborted uploads: the client leaves mid-file.
    for pause in (0, 0.5):
        body = form_body([("title", "t"), ("pack", "abort.bin", "application/octet-stream", os.urandom(4 * 1024 * 1024))])
        s = raw_request(port, multipart_head.format(path="/upload", extra="", length=f"Content-Length: {len(body)}\r\n"), body[: len(body) // 2])
        time.sleep(pause)
        if pause == 0:
            # SO_LINGER 0: the close sends a reset.
            s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, b"\x01\x00\x00\x00\x00\x00\x00\x00")
        s.close()
        no_temp_files(f"aborted upload ({'reset' if pause == 0 else 'close after a pause'})")
    healthy("server healthy after aborted uploads")

    # Expect: 100-continue, as curl sends for large bodies.
    body = form_body([("pack", "e.bin", "application/octet-stream", b"e" * 5000)])
    s = raw_request(port, multipart_head.format(path="/upload", extra="Expect: 100-continue\r\n", length=f"Content-Length: {len(body)}\r\n"))
    check(s.recv(4096).startswith(b"HTTP/1.1 100 Continue\r\n\r\n"), "Expect: 100-continue answered before the body")
    s.sendall(body)
    rest = b""
    while not rest.endswith(b"5000"):
        chunk = s.recv(4096)
        if not chunk:
            break
        rest += chunk
    check(b"HTTP/1.1 200" in rest and rest.endswith(b"file pack e.bin application/octet-stream 5000"), "then the upload completes")
    s.close()

    # A guard that answers first: the body is drained, no file is written.
    c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    r, data = post(port, "/upload/guarded", form_body([("pack", "g.bin", "application/octet-stream", b"g" * 100000)]), conn=c)
    check(r.status == 401, "guard answers before the form is read")
    c.request("GET", "/health")
    check(c.getresponse().read() == b"ok", "keep-alive reusable after an unread upload")
    c.close()
    # Same with Expect: 100-continue: no 100, the 401 comes at once, the body is never sent.
    s = raw_request(port, multipart_head.format(path="/upload/guarded", extra="Expect: 100-continue\r\n", length="Content-Length: 100000\r\n"))
    t0 = time.time()
    reply = b""
    while True:
        chunk = s.recv(4096)
        if not chunk:
            break
        reply += chunk
    check(reply.startswith(b"HTTP/1.1 401") and time.time() - t0 < 2, f"guard with Expect: 401 without 100, connection closed ({time.time() - t0:.2f}s)")
    s.close()
    r, data = post(port, "/upload/guarded", form_body([("pack", "g.bin", "application/octet-stream", b"g")]), headers={"Authorization": "Bearer fixture"})
    check(r.status == 200 and data == b"files 1", "authorized upload reads the form")
    no_temp_files("guarded route")

    # Bounded memory: a 64 MiB upload, streamed to disk.
    big = os.urandom(64 * 1024 * 1024)
    big_body = form_body([("pack", "big.bin", "application/octet-stream", big)])
    healthy("baseline request")
    baseline = peak_rss_kib(pid)
    r, data = post(port, "/upload/big", big_body)
    check(r.status == 200 and data == str(len(big)).encode(), "64 MiB upload accepted")
    grown = peak_rss_kib(pid) - baseline
    check(grown < 16 * 1024, f"server peak memory grew {grown} KiB for a 64 MiB upload (< 16 MiB)")
    no_temp_files("big upload")

    healthy("server healthy at the end")
    print(f"\nmultipart acceptance: {'all checks passed' if not failures else str(len(failures)) + ' failed'}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
