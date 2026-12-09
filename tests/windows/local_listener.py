"""fast_http's Windows local listener: a named pipe beside TCP (docs/unix-socket.md, "Windows").

Builds fixtures/apps/pipe-service under every fast_http strategy and checks,
over the pipe and over TCP: the same routes, keep-alive, ctx:peer() (the
client's SID, pid and same_user; nil over TCP), a same-user-only route,
WebSocket echo, SSE, a 4 MiB stream and concurrent clients. Then: the pipe's
DACL (this user only), a second server on the same pipe refused, the relay
port refusing connections without the secret, the peer policy
(-Drequire-peer-credentials), tcp = false, release-static, mode = "0666" with
another local user, and removal on shutdown.

Usage (from the Windows workflow, after its native Lua environment step):
  python tests/windows/local_listener.py <moon.exe> <prepared project> <clingy> <ballad>
"""
import base64
import ctypes
import os
from ctypes import wintypes
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import threading
import time
import urllib.request

assert sys.platform == 'win32'
root = Path(__file__).resolve().parents[2]
moon = Path(sys.argv[1]).resolve()
fixture = Path(sys.argv[2]).resolve()
clingy = Path(sys.argv[3]).resolve()
ballad = Path(sys.argv[4]).resolve()
env = dict(os.environ, METEORITE_TEST_ROOT=root.as_posix(), CLINGY_TEST_ROOT=clingy.as_posix(), BALLAD_TEST_ROOT=ballad.as_posix())
wrapper = root / 'tests/windows/cli.lua'
failures = []


def check(name, ok, detail=''):
    print(('ok   ' if ok else 'FAIL ') + name + (f': {detail}' if detail and not ok else ''), flush=True)
    if not ok:
        failures.append(name)


def run(*args, timeout=600):
    subprocess.run([str(moon), '-C', str(fixture), 'exec', '--', *map(str, args)], env=env, check=True, timeout=timeout)


def free_port():
    with socket.socket() as listener:
        listener.bind(('127.0.0.1', 0))
        return listener.getsockname()[1]


# --- Native Lua (the lifecycle step builds the same one) and the fixture ----
lua_root = fixture / 'target-lua'
if not (lua_root / 'lib').exists():
    archive = fixture / 'lua-5.4.7.tar.gz'
    if not archive.exists():
        with urllib.request.urlopen('https://www.lua.org/ftp/lua-5.4.7.tar.gz', timeout=60) as response:
            archive.write_bytes(response.read())
    run('lua', wrapper, 'build-lua', archive, lua_root, 'x86_64-windows-gnu', 'ReleaseSafe')
sources = fixture / 'pipe-src'
shutil.copytree(root / 'fixtures/apps/pipe-service/src', sources, dirs_exist_ok=True)
(fixture / 'zig').mkdir(exist_ok=True)
(fixture / 'zig/handlers.zig').write_text('pub fn health(ctx: anytype) !void { try ctx.text(200,"native windows"); }\n')
dist = fixture / 'dist-pipe'
dist.mkdir(exist_ok=True)


def build(entry, label, mode='hybrid', strategy='pool', extra=(), backend='fast_http'):
    binary = dist / (label + '.exe')
    run('zig', 'build', '--build-file', root / 'build.zig', 'install-server',
        '-Dproject-root=' + fixture.as_posix(), '-Dmeteorite-cli=' + wrapper.as_posix(),
        '-Dgraph-input=pipe-src/' + entry, '-Dgraph-output=.meteorite/graph/pipe-' + label,
        '-Dmode=' + mode, '-Dbackend=' + backend, '-Dlua-root=' + lua_root.as_posix(),
        '-Dfast-http-strategy=' + strategy, '-Dfast-http-workers=4', *extra, '--', binary)
    return binary


# --- A named pipe as a socket-like object -----------------------------------
class Pipe:
    def __init__(self, path, seconds=10):
        deadline = time.monotonic() + seconds
        while True:
            try:
                self.file = open(path, 'r+b', buffering=0)
                return
            except OSError as error:
                # 2: not created yet; 231: every instance busy.
                if pipe_open_error(path) in (2, 231) and time.monotonic() < deadline:
                    time.sleep(.05)
                    continue
                raise

    def sendall(self, data):
        view = memoryview(data)
        while view:
            written = self.file.write(view)
            view = view[written:]

    def recv(self, size):
        try:
            return self.file.read(size) or b''
        except BrokenPipeError:
            return b''

    def close(self):
        self.file.close()


def connect(kind, port, path):
    if kind == 'pipe':
        return Pipe(path)
    return socket.create_connection(('127.0.0.1', port), timeout=10)


def read_response(s, buf=b''):
    """One response (Content-Length, chunked or to close): (status, headers, body)."""
    while b'\r\n\r\n' not in buf:
        data = s.recv(65536)
        if not data:
            raise ConnectionError('closed before headers')
        buf += data
    head, buf = buf.split(b'\r\n\r\n', 1)
    lines = head.decode('latin-1').split('\r\n')
    status = int(lines[0].split()[1])
    headers = {}
    for line in lines[1:]:
        k, _, v = line.partition(':')
        headers[k.strip().lower()] = v.strip()
    if 'content-length' in headers:
        n = int(headers['content-length'])
        while len(buf) < n:
            data = s.recv(65536)
            if not data:
                raise ConnectionError('closed in body')
            buf += data
        return status, headers, buf[:n]
    if headers.get('transfer-encoding', '').lower() == 'chunked':
        body = b''
        while True:
            while b'\r\n' not in buf:
                data = s.recv(65536)
                if not data:
                    raise ConnectionError('closed in chunk size')
                buf += data
            size_line, buf = buf.split(b'\r\n', 1)
            size = int(size_line.split(b';')[0], 16)
            while len(buf) < size + 2:
                data = s.recv(65536)
                if not data:
                    raise ConnectionError('closed in chunk')
                buf += data
            body += buf[:size]
            buf = buf[size + 2:]
            if size == 0:
                return status, headers, body
    while True:
        data = s.recv(65536)
        if not data:
            return status, headers, buf
        buf += data


def request(kind, port, path, method='GET', target='/', body=b'', sock=None):
    s = sock or connect(kind, port, path)
    s.sendall(f'{method} {target} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(body)}\r\n\r\n'.encode() + body)
    status, headers, data = read_response(s)
    if sock is None:
        s.close()
    return status, headers, data


def ws_echo(port, path):
    s = Pipe(path)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f'GET /echo HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n'
               f'Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n').encode())
    buf = b''
    while b'\r\n\r\n' not in buf:
        buf += s.recv(4096)
    head, buf = buf.split(b'\r\n\r\n', 1)
    if not head.startswith(b'HTTP/1.1 101'):
        s.close()
        return head.split(b'\r\n')[0].decode()
    payload = b'over the pipe'
    mask = os.urandom(4)
    s.sendall(bytes([0x81, 0x80 | len(payload)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(payload)))
    while len(buf) < 2:
        buf += s.recv(4096)
    n = buf[1] & 0x7F
    while len(buf) < 2 + n:
        buf += s.recv(4096)
    s.close()
    return buf[2:2 + n].decode()


def current_sid():
    line = subprocess.check_output(['whoami', '/user', '/fo', 'csv', '/nh'], text=True).strip()
    return line.split(',')[-1].strip('"')


# --- Servers ----------------------------------------------------------------
class Server:
    def __init__(self, binary, path, port, label):
        self.log_path = dist / (label + '.log')
        self.log = open(self.log_path, 'wb')
        self.process = subprocess.Popen([str(binary)], cwd=fixture, stdout=self.log, stderr=subprocess.STDOUT,
                                        creationflags=subprocess.CREATE_NEW_PROCESS_GROUP,
                                        env=dict(env, PIPE_FIXTURE_PORT=str(port), PIPE_FIXTURE_PATH=path))
        self.label = label

    def output(self):
        self.log.flush()
        return self.log_path.read_text(errors='replace')

    def stop(self):
        try:
            self.process.send_signal(signal.CTRL_BREAK_EVENT)
            self.process.wait(timeout=10)
            check(f'{self.label}: exits 0 on CTRL_BREAK', self.process.returncode == 0, str(self.process.returncode))
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait(timeout=10)
            self.log.close()


def pipe_path(label):
    return r'\\.\pipe\meteorite-ci-' + label + '-' + os.urandom(4).hex()


def wait_ready(server, path, target='/health'):
    deadline = time.monotonic() + 30
    last = None
    while time.monotonic() < deadline:
        if server.process.poll() is not None:
            raise AssertionError(('server exited', server.process.returncode, server.output()))
        try:
            return request('pipe', 0, path, target=target)
        except OSError as error:
            last = error
            time.sleep(.1)
    raise AssertionError(('pipe never answered', last, server.output()))


def pipe_gone(path, seconds=5):
    """(gone, detail): the pipe name no longer opens (ERROR_FILE_NOT_FOUND).

    Waits a little, since the last instance can outlive the process exit by a
    moment, and reports what it last saw so a failure says why."""
    deadline = time.monotonic() + seconds
    while True:
        code = pipe_open_error(path)
        if code == 2:
            return True, 'gone'
        detail = 'pipe still opens' if code == 0 else f'CreateFileW error {code}'
        if time.monotonic() >= deadline:
            return False, detail
        time.sleep(.1)


# --- The pipe's DACL ----------------------------------------------------------
kernel32 = ctypes.WinDLL('kernel32', use_last_error=True)
advapi32 = ctypes.WinDLL('advapi32', use_last_error=True)
kernel32.CreateFileW.restype = wintypes.HANDLE
kernel32.CreateFileW.argtypes = [wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD, wintypes.HANDLE]
kernel32.CloseHandle.argtypes = [wintypes.HANDLE]
kernel32.LocalFree.argtypes = [ctypes.c_void_p]
advapi32.GetSecurityInfo.argtypes = [wintypes.HANDLE, ctypes.c_int, wintypes.DWORD, ctypes.c_void_p, ctypes.c_void_p,
                                     ctypes.POINTER(ctypes.c_void_p), ctypes.c_void_p, ctypes.POINTER(ctypes.c_void_p)]
advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW.argtypes = [ctypes.c_void_p, wintypes.DWORD, wintypes.DWORD,
                                                                          ctypes.POINTER(wintypes.LPWSTR), ctypes.c_void_p]
INVALID_HANDLE = wintypes.HANDLE(-1).value


def pipe_open_error(path):
    """0 if the pipe opens for read/write, else the Win32 error CreateFileW sets.

    Python's open() goes through the C runtime, which maps Win32 errors to errno
    and leaves OSError.winerror unset, so it cannot tell 'denied' from 'gone'."""
    handle = kernel32.CreateFileW(path, 0xC0000000, 0, None, 3, 0, None)  # GENERIC_READ|WRITE, OPEN_EXISTING
    if handle == INVALID_HANDLE:
        return ctypes.get_last_error()
    kernel32.CloseHandle(handle)
    return 0


def pipe_dacl(path):
    handle = kernel32.CreateFileW(path, 0x00020000, 0, None, 3, 0, None)  # READ_CONTROL, OPEN_EXISTING
    if handle == INVALID_HANDLE:
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        dacl, descriptor = ctypes.c_void_p(), ctypes.c_void_p()
        status = advapi32.GetSecurityInfo(handle, 1, 4, None, None, ctypes.byref(dacl), None, ctypes.byref(descriptor))
        if status != 0:
            raise ctypes.WinError(status)
        text = wintypes.LPWSTR()
        if not advapi32.ConvertSecurityDescriptorToStringSecurityDescriptorW(descriptor, 1, 4, ctypes.byref(text), None):
            raise ctypes.WinError(ctypes.get_last_error())
        value = text.value
        kernel32.LocalFree(ctypes.cast(text, ctypes.c_void_p))
        kernel32.LocalFree(descriptor)
        return value
    finally:
        kernel32.CloseHandle(handle)


def dacl_trustees(sddl):
    return [ace.split(';')[-1] for ace in re.findall(r'\(([^)]*)\)', sddl)]


# --- Another local user -------------------------------------------------------
class OtherUser:
    """A temporary local account, impersonated on the calling thread."""
    name = 'mtpipe' + os.urandom(3).hex()
    # 14 characters at most: for a longer password `net user /add` asks
    # 'Do you want to continue (Y/N)?' and, with no console input, fails.
    password = 'Mt-' + os.urandom(4).hex() + '!a1'

    def __init__(self):
        result = subprocess.run(['net', 'user', self.name, self.password, '/add'], capture_output=True, text=True)
        if result.returncode != 0:
            raise RuntimeError(f'net user /add exited {result.returncode}: {(result.stdout + result.stderr).strip()[-400:]}')
        token = wintypes.HANDLE()
        # LOGON32_LOGON_NETWORK_CLEARTEXT, LOGON32_PROVIDER_DEFAULT
        if not advapi32.LogonUserW(self.name, '.', self.password, 8, 0, ctypes.byref(token)):
            error = ctypes.get_last_error()
            self.remove()
            raise ctypes.WinError(error)
        self.token = token

    def __enter__(self):
        if not advapi32.ImpersonateLoggedOnUser(self.token):
            raise ctypes.WinError(ctypes.get_last_error())
        return self

    def __exit__(self, *exc):
        if not advapi32.RevertToSelf():
            os._exit(3)

    def remove(self):
        subprocess.run(['net', 'user', self.name, '/delete'], capture_output=True)


advapi32.LogonUserW.argtypes = [wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.LPCWSTR, wintypes.DWORD, wintypes.DWORD, ctypes.POINTER(wintypes.HANDLE)]
advapi32.ImpersonateLoggedOnUser.argtypes = [wintypes.HANDLE]


def relay_ports(pid, tcp_port):
    """Loopback ports the server listens on besides its TCP port: the pipe relay."""
    output = subprocess.check_output(['netstat', '-ano', '-p', 'TCP'], text=True)
    ports = set()
    for line in output.splitlines():
        fields = line.split()
        if len(fields) == 5 and fields[3] == 'LISTENING' and fields[4] == str(pid) and fields[1].startswith('127.0.0.1:'):
            port = int(fields[1].rsplit(':', 1)[1])
            if port != tcp_port:
                ports.add(port)
    return ports


# --- The checks ---------------------------------------------------------------
sid = current_sid()
print('this user:', sid, flush=True)

for strategy in ('threaded_probe', 'pool', 'event_loop'):
    print(f'== named pipe: {strategy}', flush=True)
    binary = build('main.lua', 'main-' + strategy, strategy=strategy)
    port, path = free_port(), pipe_path(strategy)
    server = Server(binary, path, port, 'main-' + strategy)
    try:
        wait_ready(server, path)
        check(f'{strategy}: Listening line names the pipe', ('Listening: npipe://' + path) in server.output(), server.output()[-400:])
        for kind in ('tcp', 'pipe'):
            for target, want in (('/health', b'ok'), ('/zig', b'native windows')):
                status, _, body = request(kind, port, path, target=target)
                check(f'{strategy}: {kind} GET {target}', status == 200 and body == want, f'{status} {body!r}')

        s = Pipe(path)
        answers = [request('pipe', port, path, target='/health', sock=s)[2] for _ in range(20)]
        s.close()
        check(f'{strategy}: pipe keep-alive, 20 requests on one connection', answers == [b'ok'] * 20, repr(answers[:3]))

        _, _, body = request('pipe', port, path, target='/peer')
        want = f'sid={sid} pid={os.getpid()} same_user=true uid=nil'.encode()
        check(f'{strategy}: pipe ctx:peer() is this user and process', body == want, f'{body!r} != {want!r}')
        _, _, body = request('tcp', port, path, target='/peer')
        check(f'{strategy}: tcp ctx:peer() is nil', body == b'tcp', body.decode())

        status, _, body = request('tcp', port, path, method='POST', target='/local', body=b'hi')
        check(f'{strategy}: same-user route refuses TCP', status == 403, f'{status} {body!r}')
        status, _, body = request('pipe', port, path, method='POST', target='/local', body=b'hi')
        check(f'{strategy}: same-user route serves the pipe', status == 200 and body == b'local hi', f'{status} {body!r}')

        check(f'{strategy}: pipe WebSocket echo', ws_echo(port, path) == 'over the pipe')

        status, headers, body = request('pipe', port, path, target='/events')
        ticks = [line for line in body.decode().splitlines() if line.startswith('data:')]
        check(f'{strategy}: pipe SSE', status == 200 and headers.get('content-type', '').startswith('text/event-stream')
              and ticks == ['data: tick 1', 'data: tick 2', 'data: tick 3'], f'{status} {ticks}')

        status, _, body = request('pipe', port, path, target='/chunks')
        check(f'{strategy}: pipe 4 MiB chunked stream', status == 200 and len(body) == 64 * 65536, f'{status} {len(body)}')

        results = []

        def client():
            try:
                results.append(request('pipe', port, path, target='/zig')[2])
            except OSError as error:
                results.append(repr(error).encode())

        threads = [threading.Thread(target=client) for _ in range(16)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        check(f'{strategy}: 16 concurrent pipe clients', results == [b'native windows'] * 16, repr(results[:3]))

        if strategy == 'pool':
            sddl = pipe_dacl(path)
            allowed = {sid} | ({'LA'} if sid.endswith('-500') else set())
            trustees = dacl_trustees(sddl)
            check('pipe DACL is protected and grants only this user', sddl.startswith('D:P') and trustees and set(trustees) <= allowed, sddl)

            second = Server(binary, path, free_port(), 'second')
            try:
                second.process.wait(timeout=20)
            except subprocess.TimeoutExpired:
                pass
            alive = second.process.poll() is None
            second_output = second.output()
            if alive:
                second.process.kill()
                second.process.wait(timeout=10)
            second.log.close()
            check('a second server on the same pipe is refused', not alive and 'AddressInUse' in second_output, second_output[-400:])
            check('the first server keeps its pipe', request('pipe', port, path, target='/health')[2] == b'ok')

            ports = relay_ports(server.process.pid, port)
            check('the server listens on one loopback relay port', len(ports) == 1, repr(ports))
            for relay in ports:
                with socket.create_connection(('127.0.0.1', relay), timeout=10) as raw:
                    raw.sendall(b'GET /health HTTP/1.1\r\nHost: x\r\nX-Padding: ' + b'p' * 64 + b'\r\n\r\n')
                    try:
                        answer = raw.recv(4096)
                    except ConnectionError:
                        answer = b''
                check('the relay port closes connections without the secret, unanswered', answer == b'', repr(answer[:80]))
    except BaseException:
        print(server.output(), flush=True)
        raise
    finally:
        server.stop()
    check(f'{strategy}: pipe gone after shutdown', *pipe_gone(path))

print('== peer policy: -Drequire-peer-credentials -Dpeer-allow-uid=0', flush=True)
binary = build('main.lua', 'policy', extra=('-Drequire-peer-credentials=true', '-Dpeer-allow-uid=0'))
port, path = free_port(), pipe_path('policy')
server = Server(binary, path, port, 'policy')
try:
    deadline = time.monotonic() + 30
    while True:
        try:
            status, _, body = request('pipe', port, path, target='/health')
            break
        except OSError:
            if time.monotonic() > deadline or server.process.poll() is not None:
                raise
            time.sleep(.1)
    check('policy: a pipe peer without that uid gets 403', status == 403 and body == b'unauthorized peer', f'{status} {body!r}')
    status, _, body = request('tcp', port, path, target='/health')
    check('policy: TCP is not subject to it', status == 200 and body == b'ok', f'{status} {body!r}')
except BaseException:
    print(server.output(), flush=True)
    raise
finally:
    server.stop()

print('== tcp = false', flush=True)
binary = build('pipe_only.lua', 'only')
port, path = free_port(), pipe_path('only')
server = Server(binary, path, port, 'only')
try:
    status, _, body = wait_ready(server, path)
    check('tcp = false: answers on the pipe', status == 200 and body == b'only pipe', f'{status} {body!r}')
    check('tcp = false: no TCP listener', 'Listening: http' not in server.output(), server.output()[-400:])
    with socket.socket() as probe:
        probe.settimeout(2)
        check('tcp = false: port 18446 refused', probe.connect_ex(('127.0.0.1', 18446)) != 0)
except BaseException:
    print(server.output(), flush=True)
    raise
finally:
    server.stop()

print('== release-static', flush=True)
binary = build('static.lua', 'static', mode='release-static')
port, path = free_port(), pipe_path('static')
server = Server(binary, path, port, 'static')
try:
    status, _, body = wait_ready(server, path, target='/zig')
    check('release-static: pipe GET /zig', status == 200 and body == b'native windows', f'{status} {body!r}')
    status, _, body = request('tcp', port, path, target='/zig')
    check('release-static: tcp GET /zig', status == 200 and body == b'native windows', f'{status} {body!r}')
except BaseException:
    print(server.output(), flush=True)
    raise
finally:
    server.stop()

print('== ipc_unixsocket_http on a pipe', flush=True)
path = pipe_path('ipc-http')
binary = build('ipc_http.lua', 'ipc-http', backend='ipc_unixsocket_http', strategy='event_loop', extra=('-Dunix-socket-path=' + path,))
server = Server(binary, path, free_port(), 'ipc-http')
try:
    status, _, body = wait_ready(server, path)
    check('ipc_unixsocket_http: answers on the pipe, peer is this user', status == 200 and body == b'ipc true', f'{status} {body!r}')
    check('ipc_unixsocket_http: Listening line names the pipe', ('Listening: npipe://' + path) in server.output(), server.output()[-400:])
except BaseException:
    print(server.output(), flush=True)
    raise
finally:
    server.stop()
check('ipc_unixsocket_http: pipe gone after shutdown', *pipe_gone(path))

print('== another local user', flush=True)
try:
    other = OtherUser()
except (OSError, RuntimeError) as error:
    other = None
    check('another local user could be created and logged on', False, repr(error))
if other is not None:
    try:
        binary = build('main.lua', 'main-pool', strategy='pool')
        port, path = free_port(), pipe_path('owner')
        server = Server(binary, path, port, 'owner-only')
        try:
            wait_ready(server, path)
            with other:
                refused = pipe_open_error(path)
            check('default mode: another user cannot open the pipe (ERROR_ACCESS_DENIED)', refused == 5,
                  'opened' if refused == 0 else f'CreateFileW error {refused}')
        finally:
            server.stop()

        binary = build('shared.lua', 'shared')
        port, path = free_port(), pipe_path('shared')
        server = Server(binary, path, port, 'shared')
        try:
            deadline = time.monotonic() + 30
            while True:
                try:
                    _, _, mine = request('pipe', port, path, target='/peer')
                    break
                except OSError:
                    if time.monotonic() > deadline or server.process.poll() is not None:
                        raise
                    time.sleep(.1)
            check('mode 0666: this user is same_user', mine == f'sid={sid} same_user=true'.encode(), mine.decode())
            with other:
                _, _, theirs = request('pipe', port, path, target='/peer')
            match = re.fullmatch(rb'sid=(S-1-[0-9-]+) same_user=false', theirs)
            check('mode 0666: another user connects with its own SID, same_user=false',
                  match is not None and match.group(1).decode() != sid, theirs.decode())
        finally:
            server.stop()
    finally:
        other.remove()

if failures:
    print(f'{len(failures)} failed: {", ".join(failures)}', flush=True)
    sys.exit(1)
print('PASS: Windows named pipe local listener', flush=True)
