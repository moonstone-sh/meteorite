# Meteorite Deployment Guide

Meteorite binaries are self-contained Zig HTTP servers. This guide covers
common deployment patterns for production.

## Static Binary (Default)

The simplest deployment: a single binary with no runtime dependencies.

```bash
# Build a static release
meteorite build --mode release-static --backend fast_http

# The binary is at dist/server
./dist/server
```

### Listen address

The address is compiled into the binary from the app's declaration
(`m.app({ host = "127.0.0.1", port = 8080 })`, the defaults). A built server
reads no environment variables for it unless the app names them:

```lua
local app = m.app({ name = "api", port = 8080, port_env = "PORT", host_env = "HOST" })
```

With that declaration, `PORT=9000 ./dist/server` listens on 9000, and an
unset `PORT` keeps 8080. An invalid `PORT` stops start-up with an error
instead of falling back. Use `port_env = "PORT"` on platforms that assign the
port at run time.

UNIX socket backends take their path and mode from build options
(`-Dunix-socket-path`, `-Dunix-socket-mode`), not from the environment.

### Backends and concurrency

| Backend | Connections |
|---|---|
| `fast_http` | concurrent: `-Dfast-http-strategy` `threaded_probe` (default), `pool` or `event_loop` (docs/event-loop.md) |
| `ipc_unixsocket_http` | `fast_http` on a Unix socket only; same strategies |
| `ipc_unixsocket` | concurrent: event loop (pool without epoll/kqueue), `-Dfast-http-workers` workers |
| `std_http` | **one at a time**: a reference backend, not for exposed servers |

`std_http` serves one connection at a time, so a slow client delays every
other one. Its read timeout bounds that: `-Dstd-http-timeout-ms` (default
`10000`, `0` waits forever) is the time a whole request head has to arrive
(also the idle time allowed between keep-alive requests) and the longest a
body read waits. A connection out of time is closed without a response. The
timeout is not applied on Windows. The server states the limitation at
start-up. Use `fast_http` for anything reachable by untrusted clients.

### Read and idle timeouts

`fast_http` (every strategy), `ipc_unixsocket_http` and `ipc_unixsocket` bound
how long a client can keep the server waiting:

| | build option | app option | default | |
|---|---|---|---|---|
| read | `-Dfast-http-read-timeout-ms` | `read_timeout_ms` | `10000` | once the first byte of a request head (or `meteorite.ipc.v0` frame) has arrived, all of it must arrive within this; after the head, each body read waits at most this long |
| idle | `-Dfast-http-idle-timeout-ms` | `idle_timeout_ms` | `60000` | a connection with no request under way (just accepted, or keep-alive between requests or frames) is closed after this |

`0` disables either. The app option, when declared, replaces the build option:

```lua
local app = m.app({ name = "api", read_timeout_ms = 5000, idle_timeout_ms = 30000 })
```

A connection out of time is closed without a response. Two limits because
their costs differ: a started request holds a thread or worker under every
strategy, so it gets a short limit; an idle connection holds nothing under
`event_loop` (it is parked and closed by its loop when the limit passes) and a
thread or worker under `threaded_probe` / `pool`, and a longer limit lets
clients and proxies reuse it. Responses being written (SSE, `ctx:stream`,
`send_file`) do not read and are not cut; WebSocket sessions keep their own
`idle_timeout_ms` and pings (docs/websockets.md). Not applied on Windows.
`std_http` keeps its single `-Dstd-http-timeout-ms` (the app options are a
build error there).

## Systemd (Linux)

### Service Unit

```ini
# /etc/systemd/system/meteorite.service
[Unit]
Description=Meteorite HTTP Server
After=network.target

[Service]
Type=simple
User=meteorite
Group=meteorite
WorkingDirectory=/opt/meteorite
ExecStart=/opt/meteorite/bin/server
# Requires the app to declare host_env = "HOST", port_env = "PORT".
Environment=HOST=0.0.0.0
Environment=PORT=8080
Restart=on-failure
RestartSec=5

# Security hardening
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadWritePaths=/opt/meteorite

# Resource limits
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

### UNIX Socket Variant

```ini
[Service]
# Compile with -Dunix-socket-path=/run/meteorite/meteorite.sock
# and -Dunix-socket-mode=0660; these are build options.
ExecStart=/opt/meteorite/bin/server
RuntimeDirectory=meteorite
```

### Managing the Service

```bash
sudo systemctl daemon-reload
sudo systemctl enable meteorite
sudo systemctl start meteorite
sudo systemctl status meteorite
journalctl -u meteorite -f
```

## Launchd (macOS)

### plist File

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>com.meteorite.server</string>
  <key>ProgramArguments</key>
  <array>
    <string>/opt/meteorite/bin/server</string>
  </array>
  <key>EnvironmentVariables</key>
  <dict>
    <!-- Requires the app to declare host_env = "HOST", port_env = "PORT". -->
    <key>HOST</key>
    <string>127.0.0.1</string>
    <key>PORT</key>
    <string>8080</string>
  </dict>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <true/>
  <key>StandardErrorPath</key>
  <string>/var/log/meteorite/error.log</string>
  <key>StandardOutPath</key>
  <string>/var/log/meteorite/output.log</string>
</dict>
</plist>
```

### Managing the Service

```bash
sudo cp com.meteorite.server.plist /Library/LaunchDaemons/
sudo launchctl load /Library/LaunchDaemons/com.meteorite.server.plist
sudo launchctl start com.meteorite.server
sudo launchctl stop com.meteorite.server
tail -f /var/log/meteorite/output.log
```

## Supervisor (Cross-Platform)

### Configuration

```ini
; /etc/supervisor/conf.d/meteorite.conf
[program:meteorite]
command=/opt/meteorite/bin/server
directory=/opt/meteorite
user=meteorite
; Requires the app to declare host_env = "HOST", port_env = "PORT".
environment=HOST="0.0.0.0",PORT="8080"
autostart=true
autorestart=true
startsecs=5
stopwaitsecs=30
stdout_logfile=/var/log/meteorite/output.log
stderr_logfile=/var/log/meteorite/error.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=5
```

### Managing the Service

```bash
sudo supervisorctl reread
sudo supervisorctl update
sudo supervisorctl start meteorite
sudo supervisorctl status meteorite
sudo supervisorctl tail -f meteorite
```

## Container (Docker)

```dockerfile
FROM scratch
COPY dist/release/bin/server /server
EXPOSE 8080
ENTRYPOINT ["/server"]
```

```bash
meteorite build --mode release-static --backend fast_http
docker build -t meteorite-app .
docker run -p 8080:8080 meteorite-app
```

## Reverse Proxy (Nginx)

```nginx
upstream meteorite {
  server 127.0.0.1:8080;
  # Or for UNIX socket:
  # server unix:/run/meteorite/meteorite.sock;
}

server {
  listen 80;
  server_name api.example.com;

  location / {
    proxy_pass http://meteorite;
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
  }

  # Serve OpenAPI spec directly from Meteorite
  location /openapi.json {
    proxy_pass http://meteorite/__meteorite/openapi.json;
  }
}
```

## Health Checks

```bash
# Health endpoint
curl http://127.0.0.1:8080/health

# Build info
curl http://127.0.0.1:8080/__meteorite/info

# OpenAPI spec (dev/hybrid mode)
curl http://127.0.0.1:8080/__meteorite/openapi.json
```

## Serverless / Edge

Meteorite is a compiled binary server, not a serverless function runtime.
Serverless/edge deployment is explicitly out of scope for the current release.
Future adapter work could target WASM or edge-compute platforms, but the core
Meteorite compiler focuses on self-contained binary deployments.

`meteorite.release({ adapter = "serverless" })`, `adapter = "edge"`, and
related deployment-adapter spellings fail during release contract validation.
Use the default binary/native adapter and place Meteorite behind your platform's
proxy, CDN, load balancer, or function edge layer when you need edge routing.

If you need edge deployment today, run Meteorite behind an edge proxy or CDN
that forwards to a Meteorite instance deployed via systemd, launchd, or container.
