const std = @import("std");
const Io = std.Io;
const bench_stats = @import("bridge/lua_bench_stats");
const protocol = @import("meteorite_protocol");

pub const backends = struct {
    pub const std_http = @import("backends/std_http.zig");
    pub const fast_http = @import("backends/fast_http.zig");
    pub const unix_socket = @import("backends/unix_socket.zig");
};

pub const ListenConfig = struct {
    host: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    /// Optional environment variable names that override `host`/`port` when
    /// the built server starts (`meteorite.new({ port_env = "PORT" })`).
    /// Empty: the address is exactly what the app declared at build time.
    host_env: []const u8 = "",
    port_env: []const u8 = "",
    /// `fast_http` only: listen on host:port (false: only on the Unix socket).
    tcp: bool = true,
    /// `fast_http` only: also listen on this Unix-domain socket
    /// (`unix_socket = { path, path_env, mode }`, docs/unix-socket.md).
    unix_path: []const u8 = "",
    unix_path_env: []const u8 = "",
    /// Empty: "0600". (Every default here must be empty: std.zon.parse.free
    /// frees whatever the field holds, and a literal cannot be freed.)
    unix_mode: []const u8 = "",
    /// Concurrent backends (fast_http, ipc_unixsocket_http, ipc_unixsocket):
    /// the app's `read_timeout_ms` / `idle_timeout_ms`; null keeps the build
    /// option (-Dfast-http-read-timeout-ms / -Dfast-http-idle-timeout-ms).
    read_timeout_ms: ?u32 = null,
    idle_timeout_ms: ?u32 = null,
};

pub const BackendContract = struct {
    pub const Method = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, OTHER, ALL };
};

pub const meteorite_pattern_module = @import("meteorite_pattern");
/// multipart/form-data parsing (docs/multipart.md); `Form` is what ctx.form() returns.
pub const multipart = @import("server/multipart.zig");
pub const DfaMatcher = meteorite_pattern_module.DfaMatcher;
pub const patterns = meteorite_pattern_module.patterns;

pub fn compile(comptime spec: anytype) type {
    return struct {
        const Self = @This();
        const graph = spec.graph;
        const backend = spec.backend;
        const build_info = @import("build_options");
        const cached_time = @import("server/cached_time.zig");
        const dev_events = @import("server/dev_events.zig");
        const signals = @import("server/signals.zig");
        const http_date = @import("server/http_date.zig");
        const websocket = @import("server/websocket.zig");
        const ws_session = @import("server/ws_session.zig");
        const stream_response = @import("server/stream_response.zig");
        const sse_events = @import("server/sse.zig");
        const multipart_form = @import("server/multipart.zig");
        const event_poller = @import("server/event_poller.zig");
        /// The event-loop strategy (docs/event-loop.md).
        const event_loop = @hasDecl(backend, "event_loop_connections") and backend.event_loop_connections;
        const server_static = @import("server/static_files.zig");
        const server_limits = @import("server/request_limits.zig");
        const lua_unavailable = @import("server/lua_runtime_unavailable.zig");
        const request_id = @import("server/request_id.zig");
        const request_validation = @import("server/request_validation.zig").Validator(graph, backend);
        const route_match = @import("server/route_match.zig").Matcher(graph, backend, protocol, request_validation.validateParam);
        const lua_runtime = if (@hasField(@TypeOf(spec), "lua_runtime")) spec.lua_runtime else lua_unavailable.Runtime;
        const dev_reload_enabled = std.mem.eql(u8, build_info.meteorite_mode, "dev") or std.mem.eql(u8, build_info.meteorite_mode, "hybrid_dev");
        const startup_log = @import("server/startup_log.zig").StartupLog(graph, backend, build_info, lua_runtime);
        /// Start-up/shutdown hooks, timers, tasks and WebSocket clients (docs/lifecycle.md).
        const lifecycle = @import("server/lifecycle.zig").Lifecycle(graph, lua_runtime, LifecycleExecutor);
        const ws_client = @import("server/ws_client.zig");
        const scheduler_jobs = @import("server/scheduler.zig");
        const graph_requires_lua = graphRequiresLua();
        const inline_lua_handlers = countHandlers(.inline_lua);
        const zig_handlers = countZigHandlers();
        const hybrid_profile = if (@hasField(@TypeOf(spec), "hybrid_profile")) spec.hybrid_profile else "default";

        pub fn run(io: Io) !void {
            try serve(io, .{});
        }

        /// Where multipart file parts are written while a request runs, unless
        /// the route sets `temp_dir`. main.zig sets it from TMPDIR / TEMP.
        var upload_temp_dir: []const u8 = "";

        pub fn setUploadTempDir(dir: []const u8) void {
            upload_temp_dir = dir;
        }

        fn uploadTempDir(route_dir: []const u8) []const u8 {
            if (route_dir.len > 0) return route_dir;
            if (upload_temp_dir.len > 0) return upload_temp_dir;
            return if (@import("builtin").os.tag == .windows) "." else "/tmp";
        }

        pub fn serve(io: Io, config: ListenConfig) !void {
            if (build_info.require_peer_credentials and !build_info.capability_peer_credentials) return error.PeerCredentialsUnsupported;

            cached_time.start(io);
            if (comptime @hasDecl(backend, "timeouts")) {
                if (config.read_timeout_ms) |ms| backend.timeouts.read_ms = ms;
                if (config.idle_timeout_ms) |ms| backend.timeouts.idle_ms = ms;
            }

            var server = if (@hasField(backend.ListenConfig, "path"))
                backend.listen(.{ .path = build_info.unix_socket_path, .mode = build_info.unix_socket_mode, .unlink_stale = build_info.unix_socket_unlink_stale, .io = io }) catch |err| {
                    std.debug.print("meteorite: cannot listen on {s}: {s}\n", .{ build_info.unix_socket_path, @errorName(err) });
                    return err;
                }
            else if (comptime @hasDecl(backend, "unix_alias") and backend.unix_alias)
                // ipc_unixsocket_http: only the socket from the build options.
                backend.listen(.{ .tcp = false, .unix_path = build_info.unix_socket_path, .unix_mode = build_info.unix_socket_mode, .unlink_stale = build_info.unix_socket_unlink_stale, .io = io }) catch |err| {
                    std.debug.print("meteorite: cannot listen on {s}: {s}\n", .{ build_info.unix_socket_path, @errorName(err) });
                    return err;
                }
            else if (@hasField(backend.ListenConfig, "unix_path"))
                backend.listen(.{ .host = config.host, .port = config.port, .tcp = config.tcp, .unix_path = config.unix_path, .unix_mode = if (config.unix_mode.len == 0) "0600" else config.unix_mode, .io = io }) catch |err| {
                    if (config.unix_path.len > 0) std.debug.print("meteorite: cannot listen on {s}: {s}\n", .{ config.unix_path, @errorName(err) });
                    return err;
                }
            else blk: {
                if (config.unix_path.len > 0 or !config.tcp) return error.UnixSocketNeedsFastHttp;
                break :blk try backend.listen(.{ .host = config.host, .port = config.port, .io = io });
            };
            defer server.deinit();

            signals.installHandlers();

            startup_log.print(config, graph_requires_lua, inline_lua_handlers, zig_handlers);

            // Listening: start hooks, then timers (docs/lifecycle.md).
            if (comptime lifecycle.enabled and event_loop) try EventLoop.start(io);
            lifecycle.start(io);

            // The raw listening fd, used only to poll it alongside the
            // shutdown self-pipe in `signals.waitForAcceptable` -- it is
            // never shut down or closed ahead of `server.deinit()` below.
            var listen_fd_storage: [2]Io.net.Socket.Handle = undefined;
            const listen_fds: []const Io.net.Socket.Handle = if (comptime @hasDecl(backend, "listenerFds"))
                backend.listenerFds(&server, &listen_fd_storage)
            else blk: {
                listen_fd_storage[0] = server.inner.socket.handle;
                break :blk listen_fd_storage[0..1];
            };
            var accept_failures: u32 = 0;
            while (true) {
                const ready = (if (listen_fds.len == 1)
                    (if (signals.waitForAcceptable(listen_fds[0])) @as(?usize, 0) else null)
                else
                    signals.waitForAnyAcceptable(listen_fds)) orelse {
                    gracefulShutdown(io);
                    break;
                };
                var request: backend.Request = undefined;
                const accepted = if (comptime @hasDecl(backend, "acceptFrom")) backend.acceptFrom(&server, &request, ready) else backend.accept(&server, &request);
                accepted catch |err| {
                    if (signals.isShutdownRequested()) {
                        // A shutdown signal raced the poll-then-accept
                        // window (e.g. a second signal arrived while this
                        // accept() call was already in flight). Treat it as
                        // shutting down rather than an accept failure --
                        // no backoff, no failure log spam.
                        gracefulShutdown(io);
                        break;
                    }
                    accept_failures += 1;
                    std.debug.print("accept failed: {s}\n", .{@errorName(err)});
                    // Exponential backoff on persistent accept errors (capped at 1s)
                    if (accept_failures <= 10) {
                        const backoff_ms: u64 = @min(@as(u64, accept_failures) * 10, 1000);
                        io.sleep(.{ .nanoseconds = @intCast(backoff_ms * std.time.ns_per_ms) }, .real) catch {};
                    } else {
                        io.sleep(.{ .nanoseconds = std.time.ns_per_s }, .real) catch {};
                    }
                    continue;
                };
                accept_failures = 0;
                if (comptime event_loop) {
                    try EventLoop.start(io);
                    EventLoop.adopt(io, &request);
                    continue;
                }
                if (comptime backend.pooled_connections) {
                    try Pool.start(io);
                    if (!Pool.enqueue(io, request)) {
                        backend.droppedConnection();
                        request.close(io);
                    }
                    continue;
                }
                if (comptime backend.threaded_connections) {
                    const boxed_request = try std.heap.smp_allocator.create(backend.Request);
                    boxed_request.* = request;
                    backend.rebind(boxed_request, io);
                    const thread = std.Thread.spawn(.{}, connectionThread, .{ io, boxed_request }) catch |err| {
                        std.debug.print("thread spawn failed: {s}\n", .{@errorName(err)});
                        boxed_request.close(io);
                        std.heap.smp_allocator.destroy(boxed_request);
                        continue;
                    };
                    backend.threadSpawned();
                    thread.detach();
                    continue;
                }
                try serveConnection(io, &request);
            }
        }

        /// Upper bound on how long a graceful shutdown waits for requests
        /// already in flight to finish before exiting anyway. Chosen to be
        /// generous for a normal request/response cycle while staying well
        /// short of Docker's default 10s SIGKILL grace period.
        const graceful_shutdown_timeout_ms: u64 = 5000;
        const graceful_shutdown_poll_ms: u64 = 20;

        /// Stops accepting new connections (the caller has already broken
        /// out of the accept loop) and waits, bounded, for requests already
        /// in flight to finish -- across every backend concurrency strategy
        /// (single-connection-loop, threaded, and pooled alike), since they
        /// all funnel through the same `requestStarted`/`requestCompleted`
        /// counters in `serveConnection`/`Context`. `Pool.shutdown` itself
        /// only wakes idle pool workers so they stop pulling new work; it
        /// does not wait for anything, so the bounded wait below is what
        /// actually bounds this. A second SIGINT/SIGTERM at any point during
        /// this wait forces an immediate exit from the signal handler
        /// itself (see `signals.zig`), so this can never hang the process.
        fn gracefulShutdown(io: Io) void {
            std.debug.print("Shutting down...\n", .{});
            // Timers stop, stop hooks run, WebSocket clients close (docs/lifecycle.md).
            lifecycle.stop(io);
            Pool.shutdown(io);
            var waited_ms: u64 = 0;
            while (waited_ms < graceful_shutdown_timeout_ms) {
                if (backend.snapshotCounters().inflight_current == 0) return;
                io.sleep(.{ .nanoseconds = graceful_shutdown_poll_ms * std.time.ns_per_ms }, .real) catch return;
                waited_ms += graceful_shutdown_poll_ms;
            }
            std.debug.print("Shutdown: {d} request(s) still in flight after {d}ms; exiting anyway\n", .{ backend.snapshotCounters().inflight_current, graceful_shutdown_timeout_ms });
        }

        /// Where lifecycle code runs (docs/lifecycle.md): under event_loop,
        /// timers are jobs of the loop's workers and open client sessions are
        /// parked like server sessions; otherwise lifecycle.zig keeps a small
        /// task pool and clients keep their own thread.
        const LifecycleExecutor = if (event_loop) struct {
            pub fn submit(io: Io, job: scheduler_jobs.Job) void {
                EventLoop.push(io, .{ .flush = .{ .ptr = job.ptr, .run = job.run } });
            }

            pub fn adoptClient(client: *ws_client.Client) void {
                EventLoop.adoptClient(client);
            }

            /// Session.Scheduler of a parked client: a worker writes its queue.
            pub fn scheduleClient(ptr: *anyopaque) void {
                const client: *ws_client.Client = @ptrCast(@alignCast(ptr));
                client.retain();
                EventLoop.push(client.io, .{ .flush = .{ .ptr = client, .run = flushClient } });
            }

            fn flushClient(ptr: *anyopaque) void {
                const client: *ws_client.Client = @ptrCast(@alignCast(ptr));
                client.session.flushOutbox();
                client.release();
            }
        } else struct {};

        fn connectionThread(io: Io, request: *backend.Request) void {
            serveConnection(io, request) catch |err| {
                std.debug.print("connection failed: {s}\n", .{@errorName(err)});
                backend.connectionError();
                request.close(io);
            };
            std.heap.smp_allocator.destroy(request);
        }

        const Pool = struct {
            const queue_limit = backend.queue_limit;
            var mutex: Io.Mutex = .init;
            var available: Io.Condition = .init;
            var queue: [queue_limit]backend.Request = undefined;
            var head: usize = 0;
            var tail: usize = 0;
            var depth: usize = 0;
            var started = std.atomic.Value(bool).init(false);
            var shutting_down = std.atomic.Value(bool).init(false);

            pub fn shutdown(io: Io) void {
                shutting_down.store(true, .release);
                mutex.lockUncancelable(io);
                available.broadcast(io);
                mutex.unlock(io);
            }

            fn workerCount() usize {
                if (backend.configured_workers > 0) return @intCast(backend.configured_workers);
                return std.Thread.getCpuCount() catch 1;
            }

            fn start(io: Io) !void {
                if (comptime !backend.pooled_connections) return;
                if (started.swap(true, .acquire)) return;
                const count = workerCount();
                var i: usize = 0;
                while (i < count) : (i += 1) {
                    const thread = try std.Thread.spawn(.{}, poolWorker, .{io});
                    backend.threadSpawned();
                    thread.detach();
                }
            }

            fn enqueue(io: Io, request: backend.Request) bool {
                if (queue_limit == 0) return false;
                mutex.lockUncancelable(io);
                defer mutex.unlock(io);
                if (depth == queue_limit) return false;
                queue[tail] = request;
                tail = (tail + 1) % queue_limit;
                depth += 1;
                backend.setQueueDepth(@intCast(depth));
                available.signal(io);
                return true;
            }

            /// The next queued connection; null once shutting down with
            /// nothing queued.
            fn dequeue(io: Io) ?backend.Request {
                mutex.lockUncancelable(io);
                defer mutex.unlock(io);
                while (depth == 0 and !shutting_down.load(.acquire)) {
                    available.waitUncancelable(io, &mutex);
                }
                if (depth == 0) return null; // shutting down, nothing queued
                const request = queue[head];
                head = (head + 1) % queue_limit;
                depth -= 1;
                backend.setQueueDepth(@intCast(depth));
                return request;
            }

            fn poolWorker(io: Io) void {
                while (true) {
                    if (shutting_down.load(.acquire)) return;
                    // A woken worker used to close a placeholder request
                    // with an undefined socket here: EBADF, which Io.Threaded
                    // treats as a use-after-free (a panic in Debug builds;
                    // in release, a close of whatever that number was).
                    var request = dequeue(io) orelse return;
                    if (shutting_down.load(.acquire)) {
                        request.close(io);
                        return;
                    }
                    backend.rebind(&request, io);
                    serveConnection(io, &request) catch |err| {
                        std.debug.print("pooled connection failed: {s}\n", .{@errorName(err)});
                        backend.connectionError();
                        request.close(io);
                    };
                }
            }
        };

        /// The event-loop strategy (docs/event-loop.md): loop threads wait for
        /// sockets to become readable and queue them for a fixed pool of
        /// workers. Idle keep-alive connections and WebSocket sessions hold no
        /// thread while they wait.
        const EventLoop = struct {
            pub const ws_read_buffer_bytes = 4 * 1024;
            const max_loops = 16;

            /// Per-worker arena for WebSocket events (reset by every event; a
            /// session's open event runs inside a request, so it is separate).
            threadlocal var worker_arena: ?[]u8 = null;

            fn workerArena() ![]u8 {
                if (worker_arena) |buffer| return buffer;
                const buffer = try std.heap.page_allocator.alloc(u8, graph.max_request_arena_bytes);
                worker_arena = buffer;
                return buffer;
            }

            /// Set by serveWebSocket when the event loop takes over a session.
            threadlocal var handoff: ?Handoff = null;

            const Handoff = struct {
                ptr: *anyopaque,
                /// Handles what has arrived; `.closed` when the session ended.
                step: *const fn (ptr: *anyopaque) ws_session.Session.Step,
                /// Ends the session and releases the connection.
                end: *const fn (ptr: *anyopaque) void,
                /// True when received bytes wait to be handled.
                buffered: *const fn (ptr: *anyopaque) bool,
            };

            /// A connection known to the loop: parked HTTP keep-alive state, or a
            /// WebSocket session.
            const Conn = struct {
                parked: backend.Parked,
                loop: u8,
                ws: ?Handoff = null,
                /// An outgoing WebSocket (docs/lifecycle.md): not counted
                /// as an accepted connection.
                client: bool = false,
                /// In its loop's idle list (parked HTTP or IPC connection).
                idle_prev: ?*Conn = null,
                idle_next: ?*Conn = null,
                idle_listed: bool = false,
                parked_at_ms: i64 = 0,

                fn socket(self: *const Conn) i32 {
                    return self.parked.stream.socket.handle;
                }
            };

            const Job = union(enum) {
                conn: *Conn,
                flush: struct { ptr: *anyopaque, run: *const fn (ptr: *anyopaque) void },
            };

            /// Parked connections of one loop, oldest first, so the loop
            /// closes those idle longer than the idle timeout. WebSocket
            /// sessions are not listed (they keep their own idle timeout).
            const IdleList = struct {
                mutex: Io.Mutex = .init,
                head: ?*Conn = null,
                tail: ?*Conn = null,

                fn add(self: *IdleList, io: Io, conn: *Conn) void {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    conn.parked_at_ms = nowMs(io);
                    conn.idle_prev = self.tail;
                    conn.idle_next = null;
                    if (self.tail) |tail| tail.idle_next = conn else self.head = conn;
                    self.tail = conn;
                    conn.idle_listed = true;
                }

                fn remove(self: *IdleList, io: Io, conn: *Conn) void {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    self.unlink(conn);
                }

                fn unlink(self: *IdleList, conn: *Conn) void {
                    if (!conn.idle_listed) return;
                    if (conn.idle_prev) |prev| prev.idle_next = conn.idle_next else self.head = conn.idle_next;
                    if (conn.idle_next) |next| next.idle_prev = conn.idle_prev else self.tail = conn.idle_prev;
                    conn.idle_prev = null;
                    conn.idle_next = null;
                    conn.idle_listed = false;
                }

                /// Unlinks and returns the oldest connection parked since
                /// before `cutoff_ms`, if any.
                fn takeExpired(self: *IdleList, io: Io, cutoff_ms: i64) ?*Conn {
                    self.mutex.lockUncancelable(io);
                    defer self.mutex.unlock(io);
                    const conn = self.head orelse return null;
                    if (conn.parked_at_ms > cutoff_ms) return null;
                    self.unlink(conn);
                    return conn;
                }
            };

            fn nowMs(io: Io) i64 {
                return Io.Timestamp.now(io, .awake).toMilliseconds();
            }

            /// The idle timeout parked connections get (0: none).
            fn idleTimeoutMs() u32 {
                if (comptime !@hasDecl(backend, "timeouts")) return 0;
                return backend.timeouts.idle_ms;
            }

            var started = std.atomic.Value(bool).init(false);
            var pollers: [max_loops]event_poller.Poller = undefined;
            var idle_lists: [max_loops]IdleList = @splat(.{});
            var loop_count: usize = 1;
            var next_loop = std.atomic.Value(usize).init(0);

            var queue_mutex: Io.Mutex = .init;
            var queue_ready: Io.Condition = .init;
            var jobs: std.ArrayList(Job) = .empty;
            var jobs_head: usize = 0;

            fn workerCount() usize {
                if (backend.configured_workers > 0) return @intCast(backend.configured_workers);
                return std.Thread.getCpuCount() catch 1;
            }

            fn start(io: Io) !void {
                if (started.load(.acquire)) return;
                if (started.swap(true, .acq_rel)) return;
                const cpus = std.Thread.getCpuCount() catch 1;
                loop_count = @min(max_loops, 1 + cpus / 16);
                for (0..loop_count) |i| {
                    pollers[i] = try event_poller.Poller.init();
                    const thread = try std.Thread.spawn(.{}, loopThread, .{ io, i });
                    backend.threadSpawned();
                    thread.detach();
                }
                for (0..workerCount()) |_| {
                    const thread = try std.Thread.spawn(.{}, worker, .{io});
                    backend.threadSpawned();
                    thread.detach();
                }
            }

            /// Takes a freshly accepted connection: it waits in a loop until the
            /// client sends something.
            fn adopt(io: Io, request: *backend.Request) void {
                const conn = std.heap.smp_allocator.create(Conn) catch {
                    backend.droppedConnection();
                    request.close(io);
                    return;
                };
                conn.* = .{ .parked = backend.park(request), .loop = @intCast(next_loop.fetchAdd(1, .monotonic) % loop_count) };
                backend.connectionStarted();
                park(io, conn, true);
            }

            fn park(io: Io, conn: *Conn, first: bool) void {
                // Listed before it is armed: the loop unlists it when it fires.
                if (conn.ws == null and idleTimeoutMs() > 0) idle_lists[conn.loop].add(io, conn);
                pollers[conn.loop].arm(conn.socket(), conn, first) catch {
                    idle_lists[conn.loop].remove(io, conn);
                    backend.connectionError();
                    drop(io, conn);
                };
            }

            /// Closes an HTTP connection and forgets it.
            fn drop(io: Io, conn: *Conn) void {
                pollers[conn.loop].remove(conn.socket());
                conn.parked.stream.close(io);
                backend.connectionEnded();
                std.heap.smp_allocator.destroy(conn);
            }

            fn push(io: Io, job: Job) void {
                queue_mutex.lockUncancelable(io);
                defer queue_mutex.unlock(io);
                jobs.append(std.heap.smp_allocator, job) catch {
                    // Out of memory: run it on this thread rather than lose it.
                    queue_mutex.unlock(io);
                    defer queue_mutex.lockUncancelable(io);
                    runJob(io, job, null);
                    return;
                };
                queue_ready.signal(io);
            }

            fn pop(io: Io) Job {
                queue_mutex.lockUncancelable(io);
                defer queue_mutex.unlock(io);
                while (jobs_head == jobs.items.len) queue_ready.waitUncancelable(io, &queue_mutex);
                const job = jobs.items[jobs_head];
                jobs_head += 1;
                if (jobs_head == jobs.items.len) {
                    jobs.clearRetainingCapacity();
                    jobs_head = 0;
                } else if (jobs_head > 1024 and jobs_head * 2 > jobs.items.len) {
                    const rest = jobs.items.len - jobs_head;
                    std.mem.copyForwards(Job, jobs.items[0..rest], jobs.items[jobs_head..]);
                    jobs.shrinkRetainingCapacity(rest);
                    jobs_head = 0;
                }
                backend.setQueueDepth(@intCast(jobs.items.len - jobs_head));
                return job;
            }

            fn loopThread(io: Io, index: usize) void {
                var ready: [event_poller.Poller.max_batch]*anyopaque = undefined;
                const idle_ms = idleTimeoutMs();
                // Idle connections are closed between idle_ms and idle_ms + tick.
                const tick_ms: i32 = if (idle_ms == 0) -1 else @intCast(std.math.clamp(idle_ms / 4, 10, 1000));
                var last_sweep_ms = nowMs(io);
                while (true) {
                    const n = pollers[index].wait(&ready, tick_ms);
                    for (ready[0..n]) |ptr| {
                        const conn: *Conn = @ptrCast(@alignCast(ptr));
                        if (idle_ms > 0) idle_lists[index].remove(io, conn);
                        push(io, .{ .conn = conn });
                    }
                    if (idle_ms == 0) continue;
                    // This thread is the only one that takes ready events of
                    // this loop, and a closed socket is removed from the
                    // poller first, so no event can name a swept connection.
                    const now = nowMs(io);
                    if (now - last_sweep_ms < tick_ms) continue;
                    last_sweep_ms = now;
                    while (idle_lists[index].takeExpired(io, now - idle_ms)) |conn| drop(io, conn);
                }
            }

            fn worker(io: Io) void {
                // The request buffers belong to the worker while it serves a
                // connection; a WebSocket session takes them over.
                var request: ?*backend.Request = null;
                while (true) runJob(io, pop(io), &request);
            }

            fn runJob(io: Io, job: Job, request_slot: ?*?*backend.Request) void {
                switch (job) {
                    .flush => |f| f.run(f.ptr),
                    .conn => |conn| {
                        var local: ?*backend.Request = null;
                        serveReady(io, conn, request_slot orelse &local);
                        if (request_slot == null) if (local) |req| std.heap.smp_allocator.destroy(req);
                    },
                }
            }

            /// A parked connection became readable.
            fn serveReady(io: Io, conn: *Conn, request_slot: *?*backend.Request) void {
                if (conn.ws) |session| {
                    switch (session.step(session.ptr)) {
                        .idle => park(io, conn, false),
                        .closed => {
                            pollers[conn.loop].remove(conn.socket());
                            session.end(session.ptr);
                            if (!conn.client) backend.connectionEnded();
                            std.heap.smp_allocator.destroy(conn);
                        },
                    }
                    return;
                }
                const request = request_slot.* orelse (std.heap.smp_allocator.create(backend.Request) catch {
                    backend.connectionError();
                    return drop(io, conn);
                });
                request_slot.* = request;
                backend.unpark(request, &conn.parked, io);
                while (true) {
                    const served = serveOne(io, request) catch |err| blk: {
                        std.debug.print("connection failed: {s}\n", .{@errorName(err)});
                        backend.connectionError();
                        break :blk Served.close;
                    };
                    if (handoff) |session| {
                        // The request now belongs to the session; this worker
                        // gets fresh buffers for its next connection.
                        handoff = null;
                        request_slot.* = null;
                        conn.ws = session;
                        // Frames the client sent along with the handshake are
                        // handled now; otherwise wait for the socket.
                        if (!session.buffered(session.ptr)) return park(io, conn, false);
                        switch (session.step(session.ptr)) {
                            .idle => park(io, conn, false),
                            .closed => {
                                pollers[conn.loop].remove(conn.socket());
                                session.end(session.ptr);
                                backend.connectionEnded();
                                std.heap.smp_allocator.destroy(conn);
                            },
                        }
                        return;
                    }
                    if (served == .close) {
                        pollers[conn.loop].remove(conn.socket());
                        request.close(io);
                        backend.connectionEnded();
                        std.heap.smp_allocator.destroy(conn);
                        return;
                    }
                    // Pipelined requests are served now; otherwise wait parked.
                    if (backend.hasBuffered(request)) continue;
                    conn.parked = backend.park(request);
                    park(io, conn, false);
                    return;
                }
            }

            /// An outgoing WebSocket that just opened (on its dial thread):
            /// the loop parks it between messages like a server session.
            fn adoptClient(client: *ws_client.Client) void {
                const Owned = struct {
                    fn step(ptr: *anyopaque) ws_session.Session.Step {
                        const c: *ws_client.Client = @ptrCast(@alignCast(ptr));
                        return c.session.step(true);
                    }
                    fn end(ptr: *anyopaque) void {
                        ws_client.endParked(@ptrCast(@alignCast(ptr)));
                    }
                    fn buffered(ptr: *anyopaque) bool {
                        const c: *ws_client.Client = @ptrCast(@alignCast(ptr));
                        return c.session.hasBuffered();
                    }
                };
                // Frames that came with the handshake response are handled
                // here, before the socket is first armed.
                if (client.session.hasBuffered() and client.session.step(true) == .closed) return ws_client.endParked(client);
                const conn = std.heap.smp_allocator.create(Conn) catch {
                    client.session.close(websocket.CloseCode.internal_error, "");
                    return ws_client.endParked(client);
                };
                conn.* = .{
                    .parked = .{ .stream = client.stream.? },
                    .loop = @intCast(next_loop.fetchAdd(1, .monotonic) % loop_count),
                    .ws = .{ .ptr = client, .step = Owned.step, .end = Owned.end, .buffered = Owned.buffered },
                    .client = true,
                };
                pollers[conn.loop].arm(conn.socket(), conn, true) catch {
                    std.heap.smp_allocator.destroy(conn);
                    client.session.close(websocket.CloseCode.internal_error, "");
                    return ws_client.endParked(client);
                };
            }

            /// A WebSocket session owned by the event loop. Freed when the
            /// session has ended and no flush job still refers to it.
            fn WsConn(comptime Driver: type, comptime Slots: type) type {
                return struct {
                    const Owned = @This();
                    io: Io,
                    request: *backend.Request,
                    read_buffer: []u8,
                    driver: Driver,
                    session: ws_session.Session,
                    refs: std.atomic.Value(u32) = .init(1),

                    fn handoff(self: *Owned) Handoff {
                        return .{ .ptr = self, .step = step, .end = end, .buffered = buffered };
                    }

                    fn buffered(ptr: *anyopaque) bool {
                        const self: *Owned = @ptrCast(@alignCast(ptr));
                        return self.session.hasBuffered();
                    }

                    fn step(ptr: *anyopaque) ws_session.Session.Step {
                        const self: *Owned = @ptrCast(@alignCast(ptr));
                        return self.session.step(true);
                    }

                    fn end(ptr: *anyopaque) void {
                        const self: *Owned = @ptrCast(@alignCast(ptr));
                        self.session.end();
                        Slots.release();
                        self.release();
                    }

                    /// Session.Scheduler: a worker writes the queued messages.
                    fn schedule(ptr: *anyopaque) void {
                        const self: *Owned = @ptrCast(@alignCast(ptr));
                        _ = self.refs.fetchAdd(1, .acq_rel);
                        push(self.io, .{ .flush = .{ .ptr = self, .run = flush } });
                    }

                    fn flush(ptr: *anyopaque) void {
                        const self: *Owned = @ptrCast(@alignCast(ptr));
                        self.session.flushOutbox();
                        self.release();
                    }

                    fn release(self: *Owned) void {
                        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
                        std.heap.smp_allocator.free(self.read_buffer);
                        self.request.close(self.io);
                        std.heap.smp_allocator.destroy(self.request);
                        std.heap.smp_allocator.destroy(self);
                    }
                };
            }
        };

        fn serveConnection(io: Io, request: *backend.Request) !void {
            backend.connectionStarted();
            defer backend.connectionEnded();
            while (try serveOne(io, request) == .keep_alive) {}
            request.close(io);
        }

        const Served = enum { keep_alive, close };

        const reuse_request_arena = event_loop or backend.pooled_connections;
        /// The request arena of a pool or event-loop worker (reset by every request).
        threadlocal var request_arena: ?[]u8 = null;

        fn workerRequestArena() ![]u8 {
            if (request_arena) |buffer| return buffer;
            const buffer = try std.heap.page_allocator.alloc(u8, graph.max_request_arena_bytes);
            request_arena = buffer;
            return buffer;
        }

        /// Reads and answers one request. The caller closes the connection on
        /// `.close` (unless the event loop took it over as a WebSocket).
        fn serveOne(io: Io, request: *backend.Request) !Served {
            {
                backend.receiveHead(request) catch |err| {
                    if (err != error.HttpConnectionClosing and err != error.ReadFailed and err != error.EndOfStream) {
                        std.debug.print("receive head failed: {s}\n", .{@errorName(err)});
                        respondReceiveHeadError(request, err);
                    }
                    return .close;
                };
                if (!authorizePeer(request)) {
                    request.close_after_response = true;
                    if (@hasDecl(backend, "unauthorizedPeer")) backend.unauthorizedPeer(request);
                    return .close;
                }
                // Route arenas are bounded by the generated graph, but they
                // are not necessarily small: local component workbenches may
                // encode multi-megabyte structured previews. Keeping the
                // maximum as a stack array makes a legitimate route budget
                // crash a connection thread before request handling starts.
                // Allocate the same fixed-capacity buffer for this request's
                // lifetime instead; `FixedBufferAllocator` still enforces the
                // route limit exactly and the buffer is released on every
                // loop iteration.
                // Strategies with a fixed set of workers (pool, event_loop) keep
                // one request arena per worker; with a thread per connection it
                // is mapped per request so idle connections hold no arena.
                const arena_buffer = if (comptime reuse_request_arena) try workerRequestArena() else try std.heap.page_allocator.alloc(u8, graph.max_request_arena_bytes);
                defer if (comptime !reuse_request_arena) std.heap.page_allocator.free(arena_buffer);
                var arena_state = std.heap.FixedBufferAllocator.init(arena_buffer);
                const arena = arena_state.allocator();
                if (!@hasField(@TypeOf(request.*), "frame_buffer")) request.body_cache = null;
                request.close_after_response = !@hasField(@TypeOf(request.*), "frame_buffer");
                // Cache current time for Date header in responses
                if (@hasField(@TypeOf(request.*), "date_seconds")) {
                    request.date_seconds = cached_time.seconds();
                }
                backend.requestStarted();
                // Dev event timing. `dev_events.enabled` is a comptime constant
                // derived from the -Ddev-events= build option, so a build that
                // did not ask for the stream compiles none of this away-branch.
                if (comptime dev_events.enabled) request.status_code = 0;
                const dev_started = if (comptime dev_events.enabled) Io.Timestamp.now(io, .awake) else {};
                serveRequest(arena, io, request) catch |err| {
                    request.close_after_response = true;
                    // A client that stopped sending (read timeout) gets no
                    // answer: the connection is closed.
                    if (comptime @hasDecl(backend, "timedOut")) {
                        if (backend.timedOut(request)) {
                            backend.requestCompleted();
                            return .close;
                        }
                    }
                    std.debug.print("request failed for {s}: {s}\n", .{ backend.path(request), @errorName(err) });
                    backend.respondText(request, 500, "internal server error") catch |respond_err| {
                        std.debug.print("error response failed for {s}: {s}\n", .{ backend.path(request), @errorName(respond_err) });
                    };
                };
                if (comptime dev_events.enabled) {
                    const elapsed = dev_started.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds();
                    dev_events.logRequest(
                        io,
                        backend,
                        request,
                        @tagName(backend.method(request)),
                        backend.path(request),
                        request.status_code,
                        elapsed,
                        if (comptime @hasDecl(backend, "remoteAddr")) backend.remoteAddr(request) else null,
                    );
                }
                // Drain unread body before next keep-alive request.
                // If the handler didn't call body(), unread bytes would corrupt the next request.
                if (@hasDecl(backend, "drainBody")) backend.drainBody(request);
                backend.requestCompleted();
                return if (request.close_after_response) .close else .keep_alive;
            }
        }

        fn respondReceiveHeadError(request: *backend.Request, err: anyerror) void {
            request.close_after_response = true;
            if (@hasDecl(backend, "respondParseError")) {
                switch (err) {
                    error.HeaderTooLarge => backend.respondParseError(request, 400, "bad request"),
                    error.StreamTooLong => backend.respondParseError(request, 400, "bad request"),
                    error.BadRequest => backend.respondParseError(request, 400, "bad request"),
                    error.PayloadTooLarge => backend.respondParseError(request, 413, "payload too large"),
                    else => {},
                }
            }
        }

        fn authorizePeer(request: *backend.Request) bool {
            if (!build_info.require_peer_credentials) return true;
            if (!@hasDecl(backend, "peerAuthorized")) return false;
            return backend.peerAuthorized(request, build_info.peer_allow_uid, build_info.peer_allow_gid);
        }

        const server_info = @import("server/server_info.zig").Info(backend, lua_runtime, build_info);
        const countersJson = server_info.countersJson;
        const metaJson = server_info.metaJson;
        const buildInfoJson = server_info.buildInfoJson;
        const native_message = @import("server/native_message.zig").NativeMessage(graph, backend, bench_stats, Captures, validateParam, respondValidationError, dispatchMatchedRoute, metaJson, countersJson);
        const dispatchNativeMessage = native_message.dispatch;

        fn serveRequest(allocator: std.mem.Allocator, io: Io, request: *backend.Request) !void {
            const raw_method = backend.method(request);
            const req_method = backendMethod(raw_method);
            const req_path = backend.path(request);
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__bench/raw")) return backend.respondRawOk(request);
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__bench/meta")) {
                const json = try metaJson(allocator);
                return backend.respondBytes(request, 200, "application/json", json);
            }
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__bench/counters")) {
                const json = try countersJson(allocator);
                return backend.respondBytes(request, 200, "application/json", json);
            }
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__meteorite/info")) {
                const json = try buildInfoJson(allocator);
                return backend.respondBytes(request, 200, "application/json", json);
            }
            if (req_method == .POST and std.mem.eql(u8, req_path, "/__bench/stats/reset")) {
                backend.resetAuditCounters();
                bench_stats.reset();
                return backend.respondText(request, 200, "ok");
            }
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__meteorite/graph")) {
                // Output route graph as JSON for dev inspection
                const json = try std.fmt.allocPrint(allocator, "[{{\"routes\":{d}}}]", .{graph.routes.len});
                return backend.respondBytes(request, 200, "application/json", json);
            }
            if (req_method == .GET and std.mem.eql(u8, req_path, "/__meteorite/openapi.json")) {
                return backend.respondBytes(request, 200, "application/json", graph.openapi_spec);
            }
            if (comptime dev_reload_enabled) {
                if ((req_method == .GET or req_method == .POST) and std.mem.eql(u8, req_path, "/__meteorite/reload-lua")) {
                    if (@hasDecl(lua_runtime, "reloadAll")) {
                        try lua_runtime.reloadAll(io);
                        return backend.respondText(request, 200, "reloaded");
                    }
                    return backend.respondText(request, 501, "lua reload unavailable");
                }
            }
            if (comptime @hasField(@TypeOf(request.*), "frame_buffer")) {
                if (try dispatchNativeMessage(allocator, io, request, req_path)) return;
                return backend.respondText(request, 404, "not found");
            }
            if (!try enforceGlobalTargetLimits(request, req_path)) return;
            if (try route_dispatch.dispatch(req_method, allocator, io, request, req_path)) return;
            if (raw_method == .OPTIONS) {
                if (try respondOptionsPreflight(allocator, request, req_path)) return;
            }
            if (pathMatchedAnyRoute(req_path)) return respondMethodNotAllowed(allocator, request, req_path);
            return backend.respondText(request, 404, "not found");
        }

        const route_dispatch = @import("server/route_dispatch.zig").Dispatcher(graph, build_info, backend, Captures, matchPath, matchRoutePathSpecialized, isLiteralRoute, dispatchMatchedRoute);
        const route_execution = @import("server/route_execution.zig").Execution(graph, lua_runtime, build_info, serveFileHandler, serveDirHandler);
        const executeScopePlugins = route_execution.executeScopePlugins;
        const respondRouteError = route_execution.respondRouteError;
        const callLuaHandler = route_execution.callLuaHandler;
        const executeRouteBody = route_execution.executeRouteBody;

        fn dispatchMatchedRoute(comptime route: graph.Route, allocator: std.mem.Allocator, io: Io, request: *backend.Request, req_path: []const u8, captures: Captures) !bool {
            if (!try enforceRouteTargetLimits(request, req_path, route)) return true;
            if (validateQuery(route.query, allocator, request)) |validation_error| {
                try respondValidationError(request, validation_error);
                return true;
            }
            if (validateHeaders(route.validation.headers, request)) |validation_error| {
                try respondValidationError(request, validation_error);
                return true;
            }
            if (validateCookies(route.validation.cookies, request)) |validation_error| {
                try respondValidationError(request, validation_error);
                return true;
            }
            if (comptime route.multipart.enabled) {
                if (!try enforceMultipartLength(request, route)) return true;
            } else if (!try enforceBodyLimit(allocator, request, route)) return true;
            if (comptime !route.multipart.enabled) if (try validateJsonBody(route.validation.json_body, request, allocator)) |validation_error| {
                try respondValidationError(request, validation_error);
                return true;
            };
            if (comptime !route.multipart.enabled) if (!jsonContentTypeValid(request)) {
                if (try validateFormBody(route.validation.form_body, request)) |validation_error| {
                    try respondValidationError(request, validation_error);
                    return true;
                }
            };
            var ctx = Context{ .allocator = allocator, .io = io, .request = request, .captures = captures, .route = route };
            defer ctx.finishStreams();
            defer ctx.releaseForm();
            if (executeScopePlugins(route, &ctx) catch |err| return respondRouteError(&ctx, err)) {
                try ctx.commitResponse();
                return true;
            }
            if (comptime route.websocket.enabled) {
                try serveWebSocket(route, io, request, captures);
                return true;
            }
            if (try executeRouteBody(route, &ctx, allocator, io, request, captures)) return true;
            try ctx.commitResponse();
            return true;
        }

        /// Multipart routes read the body as a stream, so only its declared
        /// length is checked up front (docs/multipart.md).
        fn enforceMultipartLength(request: *backend.Request, comptime route: graph.Route) !bool {
            if (comptime !@hasDecl(backend, "bodyStream")) {
                @compileError("multipart routes need an HTTP backend (fast_http, std_http or ipc_unixsocket_http)");
            }
            const length = backend.bodyLength(request) orelse {
                request.close_after_response = true;
                try backend.respondText(request, 411, "multipart uploads need a content-length");
                return false;
            };
            if (length > route.multipart.max_body_bytes) {
                std.debug.print("multipart body exceeded route limit\n\nroute: {s} {s}\nmax_body_bytes: {d}\n", .{ @tagName(route.method), route.raw_path, route.multipart.max_body_bytes });
                request.close_after_response = true;
                try backend.respondText(request, 413, "payload too large");
                return false;
            }
            return true;
        }

        /// Long-lived connections (WebSocket sessions, SSE streams) running on
        /// pool workers: the pool strategy keeps one worker free for HTTP.
        var pooled_long_lived = std.atomic.Value(u32).init(0);

        /// Claims a pool worker for a long-lived connection; false when only the
        /// HTTP reserve is left. Always true for thread-per-connection.
        fn acquireLongLived() bool {
            if (comptime !backend.pooled_connections and !event_loop) return true;
            const configured: u32 = if (@hasDecl(backend, "configured_workers")) backend.configured_workers else 0;
            const workers: u32 = if (configured > 0) configured else @intCast(std.Thread.getCpuCount() catch 1);
            if (pooled_long_lived.fetchAdd(1, .acq_rel) + 1 >= workers) {
                _ = pooled_long_lived.fetchSub(1, .acq_rel);
                return false;
            }
            return true;
        }

        fn releaseLongLived() void {
            if (comptime backend.pooled_connections or event_loop) _ = pooled_long_lived.fetchSub(1, .acq_rel);
        }

        /// Backends that serve one connection at a time from the accept loop
        /// cannot hold a connection open without stopping everyone else.
        const concurrent_backend = backend.threaded_connections or backend.pooled_connections or event_loop;

        fn respondUpgradeError(request: *backend.Request, err: websocket.UpgradeError) !void {
            request.close_after_response = true;
            if (err == error.UnsupportedVersion) {
                return backend.respondBytesWithHeaders(request, 426, "text/plain; charset=utf-8", "websocket version 13 required", &.{.{ .name = "sec-websocket-version", .value = "13" }});
            }
            return backend.respondText(request, 400, "bad websocket upgrade request");
        }

        /// Runs a WebSocket route's pipeline for one event, in declaration order,
        /// as executeRouteBody does for HTTP. A failing stage is logged and its
        /// error returned: the session closes with 1011 (no HTTP 500 on a socket).
        fn runWebSocketPipeline(comptime route: graph.Route, ctx: *Context) !void {
            inline for (route.pipeline) |stage| {
                runWebSocketStage(route, stage, ctx) catch |err| {
                    std.debug.print("pipeline stage error route_id={s} route={s} stage_id={s} kind={s} strat={s} event={s} error={s}\n", .{
                        route.id, route.raw_path, stage.id, @tagName(stage.kind), @tagName(stage.strat), @tagName(ctx.ws_event.kind), @errorName(err),
                    });
                    return err;
                };
                // A stage that closed the connection (a hook rejecting a message)
                // ends the pipeline for this event.
                if (ctx.ws.?.close_sent) return;
            }
        }

        fn runWebSocketStage(comptime route: graph.Route, comptime stage: graph.PipelineStage, ctx: *Context) !void {
            switch (stage.strat) {
                .inline_lua, .lua => if (stage.kind == .handle) switch (route.handler) {
                    .inline_lua => |handler| try callLuaHandler(route, handler, ctx),
                    .lua_file => |handler| try callLuaHandler(route, handler, ctx),
                    else => {},
                },
                .zig => switch (stage.kind) {
                    .handle => try graph.bindings.callRoute(route.id, ctx),
                    .transform, .hook => try graph.bindings.callHandlerBySymbol(stage.symbol, ctx),
                },
                .rust => {},
            }
        }

        /// Upgrades the connection and serves it on this thread until it closes.
        fn serveWebSocket(comptime route: graph.Route, io: Io, request: *backend.Request, captures: Captures) !void {
            comptime {
                if (!@hasField(backend.Request, "stream") or !@hasField(backend.Request, "writer") or !@hasField(backend.Request, "reader"))
                    @compileError("WebSocket routes need the fast_http backend; route " ++ route.raw_path);
                // A session holds its connection's thread until it closes; backends
                // that serve connections one at a time from the accept loop would
                // stop serving everyone else.
                if (!concurrent_backend)
                    @compileError("WebSocket route " ++ route.raw_path ++ " needs a concurrent backend: -Dbackend=fast_http (threaded_probe, pool or event_loop); this backend serves one connection at a time");
                switch (route.handler) {
                    .inline_lua, .lua_file, .zig_symbol, .zig_file => {},
                    else => @compileError("WebSocket route " ++ route.raw_path ++ " needs a Lua or Zig handler"),
                }
            }
            const key = websocket.validateUpgrade(.{
                .is_get = backend.method(request) == .GET,
                .upgrade = backend.header(request, "upgrade"),
                .connection = backend.header(request, "connection"),
                .version = backend.header(request, "sec-websocket-version"),
                .key = backend.header(request, "sec-websocket-key"),
            }) catch |err| return respondUpgradeError(request, err);

            const Slots = ws_session.RouteSlots(route.id);
            if (!Slots.acquire(route.websocket.max_connections)) {
                request.close_after_response = true;
                return backend.respondText(request, 503, "too many websocket connections");
            }
            // The event loop parks sessions between messages: the slot then
            // belongs to the parked session, and no worker is held.
            var slot_held = true;
            defer if (slot_held) Slots.release();
            if (comptime !event_loop) {
                if (!acquireLongLived()) {
                    request.close_after_response = true;
                    return backend.respondText(request, 503, "websocket capacity of the worker pool reached");
                }
            }
            defer if (comptime !event_loop) releaseLongLived();

            var head_buffer: [256]u8 = undefined;
            const head = try websocket.writeUpgradeResponse(&head_buffer, key);
            try request.writer.interface.writeAll(head);
            try request.writer.interface.flush();
            request.close_after_response = true;

            // One arena per event, reset each time; the request head stays where it is.
            // One arena per event, reset each time. Event-loop sessions borrow
            // their worker's arena instead of keeping one while they idle.
            const arena_buffer: []u8 = if (comptime event_loop) &.{} else try std.heap.page_allocator.alloc(u8, route.request_arena_bytes);
            defer if (comptime !event_loop) std.heap.page_allocator.free(arena_buffer);

            const Driver = struct {
                io: Io,
                request: *backend.Request,
                captures: Captures,
                arena_buffer: []u8,

                fn call(ptr: *anyopaque, session: *ws_session.Session, event: ws_session.Event) anyerror!void {
                    const self: *@This() = @ptrCast(@alignCast(ptr));
                    const event_arena = if (comptime event_loop) try EventLoop.workerArena() else self.arena_buffer;
                    var arena_state = std.heap.FixedBufferAllocator.init(event_arena[0..@min(event_arena.len, route.request_arena_bytes)]);
                    var ctx = Context{
                        .allocator = arena_state.allocator(),
                        .io = self.io,
                        .request = self.request,
                        .captures = self.captures,
                        .route = route,
                        .ws = session,
                        .ws_event = event,
                        // A handler's ordinary response is the reply to a message.
                        .response_committed = false,
                    };
                    if (comptime route.pipeline.len > 0) {
                        try runWebSocketPipeline(route, &ctx);
                    } else switch (route.handler) {
                        .zig_symbol, .zig_file => try graph.bindings.callRoute(route.id, &ctx),
                        .inline_lua => |handler| try callLuaHandler(route, handler, &ctx),
                        .lua_file => |handler| try callLuaHandler(route, handler, &ctx),
                        else => unreachable,
                    }
                    if (event.kind == .message and ctx.response_staged and ctx.response_body.len > 0) {
                        const binary = std.mem.startsWith(u8, ctx.response_content_type, "application/octet-stream");
                        try session.send(if (binary) .binary else .text, ctx.response_body);
                    }
                }
            };
            const ws_spec: ws_session.Spec = .{
                .max_message_bytes = route.websocket.max_message_bytes,
                .max_frame_bytes = route.websocket.max_frame_bytes,
                .ping_interval_ms = route.websocket.ping_interval_ms,
                .idle_timeout_ms = route.websocket.idle_timeout_ms,
                .send_timeout_ms = route.websocket.send_timeout_ms,
                .max_connections = route.websocket.max_connections,
            };
            if (comptime event_loop) {
                // Hand the session to the event loop: it owns the request, the
                // arena and the route slot from here on.
                const Parked = EventLoop.WsConn(Driver, Slots);
                const conn = try std.heap.smp_allocator.create(Parked);
                errdefer std.heap.smp_allocator.destroy(conn);
                const read_buffer = try std.heap.smp_allocator.alloc(u8, EventLoop.ws_read_buffer_bytes);
                conn.* = .{
                    .io = io,
                    .request = request,
                    .read_buffer = read_buffer,
                    .driver = .{ .io = io, .request = request, .captures = captures, .arena_buffer = arena_buffer },
                    .session = ws_session.Session.init(io, request.stream, &request.writer.interface, ws_spec),
                };
                conn.session.scheduler = .{ .ptr = conn, .schedule = Parked.schedule };
                conn.session.begin(request.reader.interface.buffered(), .{ .ptr = &conn.driver, .call = Driver.call }, read_buffer) catch |err| {
                    std.heap.smp_allocator.free(read_buffer);
                    return err;
                };
                slot_held = false;
                EventLoop.handoff = conn.handoff();
                return;
            }
            var driver = Driver{ .io = io, .request = request, .captures = captures, .arena_buffer = arena_buffer };
            var session = ws_session.Session.init(io, request.stream, &request.writer.interface, .{
                .max_message_bytes = route.websocket.max_message_bytes,
                .max_frame_bytes = route.websocket.max_frame_bytes,
                .ping_interval_ms = route.websocket.ping_interval_ms,
                .idle_timeout_ms = route.websocket.idle_timeout_ms,
                .send_timeout_ms = route.websocket.send_timeout_ms,
                .max_connections = route.websocket.max_connections,
            });
            const leftover = request.reader.interface.buffered();
            try session.run(leftover, .{ .ptr = &driver, .call = Driver.call });
        }

        const static_response = @import("server/static_response.zig").StaticResponse(graph, backend, server_static, Captures, Io);
        const serveFileHandler = static_response.serveFileHandler;
        const serveDirHandler = static_response.serveDirHandler;

        fn routeMatchesRequestPath(comptime route: graph.Route, req_path: []const u8) bool {
            if (comptime (std.mem.eql(u8, build_info.router_dispatch, "static_fast_path") or std.mem.eql(u8, build_info.router_dispatch, "param_matchers")) and isLiteralRoute(route)) {
                return std.mem.eql(u8, req_path, route.raw_path);
            }
            if (comptime std.mem.eql(u8, build_info.router_dispatch, "param_matchers")) {
                var captures = Captures{};
                return matchRoutePathSpecialized(route, req_path, &captures);
            }
            var captures = Captures{};
            return matchPath(route.path, req_path, route.params, &captures);
        }

        const method_negotiation = @import("server/method_negotiation.zig").Negotiator(graph, backend, routeMatchesRequestPath);
        const pathMatchedAnyRoute = method_negotiation.pathMatchedAnyRoute;
        const respondMethodNotAllowed = method_negotiation.respondMethodNotAllowed;
        const respondOptionsPreflight = method_negotiation.respondOptionsPreflight;

        const request_enforcement = @import("server/request_enforcement.zig").Enforcer(graph, backend, server_limits, server_static);
        const enforceGlobalTargetLimits = request_enforcement.enforceGlobalTargetLimits;
        const enforceRouteTargetLimits = request_enforcement.enforceRouteTargetLimits;
        const enforceBodyLimit = request_enforcement.enforceBodyLimit;
        const context_response = @import("server/context_response.zig").Response(backend, protocol, build_info);
        const context_request = @import("server/context_request.zig").RequestContext(backend, protocol, build_info, request_id, backendProtocolMethod, queryValue, queryAllValues);

        fn graphRequiresLua() bool {
            return !std.mem.eql(u8, lua_runtime.lua_state_strategy, "none");
        }

        fn countHandlers(comptime tag: std.meta.Tag(graph.Handler)) usize {
            // Unrolled per route: the default quota of 1000 fails past ~1000 routes.
            @setEvalBranchQuota(1000 + graph.routes.len * 64);
            comptime var count: usize = 0;
            inline for (graph.routes) |route| {
                if (std.meta.activeTag(route.handler) == tag) count += 1;
            }
            return count;
        }

        fn countZigHandlers() usize {
            // Unrolled per route: the default quota of 1000 fails past ~1000 routes.
            @setEvalBranchQuota(1000 + graph.routes.len * 64);
            comptime var count: usize = 0;
            inline for (graph.routes) |route| {
                switch (route.handler) {
                    .zig_symbol, .zig_file => count += 1,
                    else => {},
                }
            }
            return count;
        }

        const Method = route_match.Method;
        const Captures = route_match.Captures;
        const isLiteralRoute = route_match.isLiteralRoute;
        const backendMethod = route_match.backendMethod;
        const backendProtocolMethod = route_match.backendProtocolMethod;
        const matchPath = route_match.matchPath;
        const matchRoutePathSpecialized = route_match.matchRoutePathSpecialized;

        const validateParam = request_validation.validateParam;
        const respondValidationError = request_validation.respondError;
        const validateQuery = request_validation.validateQuery;
        const validateHeaders = request_validation.validateHeaders;
        const validateCookies = request_validation.validateCookies;
        const jsonContentTypeValid = request_validation.jsonContentTypeValid;
        const validateJsonBody = request_validation.validateJsonBody;
        const validateFormBody = request_validation.validateFormBody;
        const queryValue = request_validation.queryValue;
        const queryAllValues = request_validation.queryAllValues;

        pub const Context = struct {
            const StateEntry = struct { key: []const u8, value: []const u8 };

            allocator: std.mem.Allocator,
            io: Io,
            request: *backend.Request,
            captures: Captures,
            route: graph.Route,
            cached_body: ?[]const u8 = null,
            responded: bool = false,
            response_staged: bool = false,
            response_committed: bool = false,
            response_status: u16 = 204,
            response_content_type: []const u8 = "text/plain; charset=utf-8",
            response_body: []const u8 = "",
            response_headers: [16]backend.Header = undefined,
            response_header_count: usize = 0,
            request_id_cache: ?[]const u8 = null,
            state: [32]StateEntry = undefined,
            state_len: usize = 0,
            /// Set for WebSocket routes while a session runs (see docs/websockets.md).
            ws: ?*ws_session.Session = null,
            ws_event: ws_session.Event = .{ .kind = .open },
            /// Streamed response state (docs/streaming.md).
            stream_open: bool = false,
            stream_head_only: bool = false,
            stream_remaining: ?u64 = null,
            /// Set while the handler serves a Server-Sent Events stream.
            sse: ?*sse_events.Subscriber = null,
            sse_keepalive_ms: u32 = 15_000,
            sse_last_write_ms: i64 = 0,
            sse_last: ?sse_events.Message = null,
            /// The parsed multipart body (docs/multipart.md), freed after the request.
            form_value: ?*multipart_form.Form = null,
            form_failed: bool = false,

            pub fn method(self: *Context) Method {
                return backendMethod(backend.method(self.request));
            }

            fn captureEntries(self: *Context) ![]const protocol.MetadataEntry {
                return context_request.captureEntries(self);
            }

            fn queryEntries(self: *Context) ![]const protocol.MetadataEntry {
                return context_request.queryEntries(self);
            }

            fn requestMetadataEntries(self: *Context) ![]const protocol.MetadataEntry {
                return context_request.requestMetadataEntries(self);
            }

            pub fn meteoriteRequest(self: *Context) !protocol.MeteoriteRequest {
                return context_request.meteoriteRequest(self);
            }

            pub fn path(self: *Context) []const u8 {
                return context_request.path(self);
            }

            pub fn target(self: *Context) []const u8 {
                return context_request.target(self);
            }

            pub fn routeId(self: *Context) []const u8 {
                return context_request.routeId(self);
            }

            pub fn message(self: *Context) []const u8 {
                return context_request.message(self);
            }

            pub fn run(self: *Context, allocator: std.mem.Allocator, argv: []const []const u8) ![]const u8 {
                return context_request.run(self, allocator, argv);
            }

            pub fn param(self: *Context, name: []const u8) ?[]const u8 {
                return context_request.param(self, name);
            }

            pub fn paramAt(self: *Context, index: usize) ?[]const u8 {
                return context_request.paramAt(self, index);
            }

            pub fn query(self: *Context, name: []const u8) ?[]const u8 {
                return context_request.query(self, name);
            }

            pub fn queryAll(self: *Context, name: []const u8) ?[][]const u8 {
                return context_request.queryAll(self, name);
            }

            pub fn metadata(self: *Context, name: []const u8) ?[]const u8 {
                return context_request.metadata(self, name);
            }

            pub fn peer(self: *Context) ?protocol.Peer {
                return context_request.peer(self);
            }

            pub fn header(self: *Context, name: []const u8) ?[]const u8 {
                return context_request.header(self, name);
            }

            pub fn requestId(self: *Context) ![]const u8 {
                return context_request.requestId(self);
            }

            pub fn stateGet(self: *Context, key: []const u8) ?[]const u8 {
                return context_request.stateGet(self, key);
            }

            pub fn stateSet(self: *Context, key: []const u8, value: []const u8) !void {
                try context_request.stateSet(self, key, value);
            }

            // --- WebSocket (routes declared with app:ws) and topics (any route)

            fn wsOrError(self: *Context) !*ws_session.Session {
                return self.ws orelse error.NotAWebSocket;
            }

            pub fn wsSend(self: *Context, kind: websocket.MessageKind, data: []const u8) !void {
                try (try self.wsOrError()).send(kind, data);
            }

            pub fn wsClose(self: *Context, code: u16, reason: []const u8) !void {
                if (!websocket.isValidCloseCode(code)) return error.InvalidCloseCode;
                (try self.wsOrError()).close(code, reason);
            }

            pub fn wsSubscribe(self: *Context, topic: []const u8) !void {
                try (try self.wsOrError()).subscribe(topic);
            }

            pub fn wsUnsubscribe(self: *Context, topic: []const u8) !void {
                (try self.wsOrError()).unsubscribe(topic);
            }

            pub fn wsGet(self: *Context, key: []const u8) ?[]const u8 {
                const session = self.ws orelse return null;
                return session.stateGet(key);
            }

            pub fn wsSet(self: *Context, key: []const u8, value: []const u8) !void {
                try (try self.wsOrError()).stateSet(key, value);
            }

            pub fn wsId(self: *Context) u64 {
                return if (self.ws) |session| session.id else 0;
            }

            /// Publish to a topic from any handler. Inside a WebSocket route the
            /// sending connection is skipped.
            pub fn publish(self: *Context, topic: []const u8, kind: websocket.MessageKind, data: []const u8) !usize {
                if (self.ws) |session| return (try session.publish(topic, kind, data)).delivered;
                // An SSE stream does not hear its own publishes either.
                const except: ?u64 = if (self.sse) |sub| sub.id else null;
                return (try ws_session.hub().publish(self.io, topic, kind, data, except)).delivered;
            }

            // --- Server-Sent Events (docs/streaming.md) -----------------

            pub const SseOptions = struct {
                /// A comment line is sent when nothing else was written for this long.
                keepalive_ms: u32 = 15_000,
                /// Sent once as `retry:`, the client's reconnection delay.
                retry_ms: ?u32 = null,
                max_queued_messages: usize = 256,
                max_queued_bytes: usize = 1 << 20,
            };

            fn nowMs(self: *Context) i64 {
                return Io.Timestamp.now(self.io, .awake).toMilliseconds();
            }

            /// Starts the event stream. It ends when the handler returns.
            pub fn sseBegin(self: *Context, options: SseOptions) !void {
                if (comptime !concurrent_backend or !@hasField(backend.Request, "stream")) return error.SseNeedsConcurrentBackend;
                if (self.sse != null) return error.SseAlreadyStarted;
                if (options.keepalive_ms == 0) return error.InvalidKeepalive;
                if (!acquireLongLived()) {
                    try self.text(503, "event stream capacity of the worker pool reached");
                    try self.commitResponse();
                    return error.SseCapacityReached;
                }
                errdefer releaseLongLived();
                const headers = [_]backend.Header{
                    .{ .name = "cache-control", .value = "no-cache" },
                    .{ .name = "x-accel-buffering", .value = "no" },
                };
                try self.beginStreamWith(200, "text/event-stream; charset=utf-8", null, if (build_info.capability_http_headers) &headers else &.{});
                const sub = try std.heap.smp_allocator.create(sse_events.Subscriber);
                sub.* = sse_events.Subscriber.init(std.heap.smp_allocator, self.io, ws_session.hub(), .{
                    .max_messages = options.max_queued_messages,
                    .max_bytes = options.max_queued_bytes,
                });
                self.sse = sub;
                self.sse_keepalive_ms = options.keepalive_ms;
                self.sse_last_write_ms = self.nowMs();
                if (options.retry_ms) |retry| {
                    var buffer: [32]u8 = undefined;
                    try self.sseWrite(try std.fmt.bufPrint(&buffer, "retry: {d}\n\n", .{retry}));
                }
            }

            fn sseWrite(self: *Context, payload: []const u8) !void {
                if (self.sse == null) return error.SseNotStarted;
                try self.writeChunk(payload);
                self.sse_last_write_ms = self.nowMs();
            }

            pub fn sseSend(self: *Context, data: []const u8, fields: sse_events.EventFields) !void {
                var out: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
                defer out.deinit();
                try sse_events.writeEvent(&out.writer, data, fields);
                try self.sseWrite(out.written());
            }

            pub fn sseComment(self: *Context, text_value: []const u8) !void {
                var out: std.Io.Writer.Allocating = .init(std.heap.smp_allocator);
                defer out.deinit();
                try sse_events.writeComment(&out.writer, text_value);
                try self.sseWrite(out.written());
            }

            pub fn sseSubscribe(self: *Context, topic: []const u8) !void {
                const sub = self.sse orelse return error.SseNotStarted;
                try sub.subscribe(topic);
            }

            pub fn sseUnsubscribe(self: *Context, topic: []const u8) !void {
                const sub = self.sse orelse return error.SseNotStarted;
                sub.unsubscribe(topic);
            }

            /// Waits for the next message published to a subscribed topic, up to
            /// `timeout_ms` (null: until one arrives). Sends keep-alives while it
            /// waits. Returns null on timeout; `error.ClientDisconnected` once the
            /// client is gone. The message stays valid until the next call.
            pub fn sseNext(self: *Context, timeout_ms: ?u32) !?sse_events.Message {
                const sub = self.sse orelse return error.SseNotStarted;
                if (self.sse_last) |last| {
                    last.deinit(sub.allocator);
                    self.sse_last = null;
                }
                const started = self.nowMs();
                while (true) {
                    const now = self.nowMs();
                    var slice: i64 = 1000; // disconnect checks at least this often
                    if (timeout_ms) |limit| {
                        const left = @as(i64, limit) - (now - started);
                        if (left <= 0) return null;
                        slice = @min(slice, left);
                    }
                    const until_keepalive = @as(i64, self.sse_keepalive_ms) - (now - self.sse_last_write_ms);
                    if (until_keepalive <= 0) {
                        try self.sseComment("");
                        continue;
                    }
                    slice = @min(slice, until_keepalive);
                    switch (sub.wait(@intCast(@max(slice, 1)))) {
                        .message => |next_message| {
                            self.sse_last = next_message;
                            return next_message;
                        },
                        .lagging => {
                            self.request.close_after_response = true;
                            return error.SubscriberLagging;
                        },
                        .timeout => if (self.sseClosed()) {
                            self.request.close_after_response = true;
                            return error.ClientDisconnected;
                        },
                    }
                }
            }

            /// True once the client has gone away (POSIX; elsewhere the next
            /// write notices).
            pub fn sseClosed(self: *Context) bool {
                if (comptime !@hasField(backend.Request, "stream")) return false;
                return sse_events.peerClosed(self.request.stream.socket.handle);
            }

            /// Ends whatever the handler left open: an unfinished stream gets its
            /// terminator, an SSE subscriber leaves the hub.
            pub fn finishStreams(self: *Context) void {
                if (self.stream_open) self.endStream() catch {};
                if (self.sse) |sub| {
                    if (self.sse_last) |last| last.deinit(sub.allocator);
                    self.sse_last = null;
                    sub.deinit();
                    std.heap.smp_allocator.destroy(sub);
                    self.sse = null;
                    releaseLongLived();
                }
            }

            pub fn body(self: *Context) ![]const u8 {
                if (self.route.multipart.enabled) return error.MultipartRouteUseForm;
                return context_request.body(self);
            }

            /// The multipart form of a route declared with `multipart = {...}`,
            /// parsed on first call: fields in memory, files in temp files that
            /// are deleted after the request unless moved with `Form.save`.
            /// A body that breaks a limit or is malformed gets its 413/400/415
            /// response here, and the call returns error.MultipartRejected: the
            /// handler should just return.
            pub fn form(self: *Context) !*multipart_form.Form {
                if (self.form_value) |value| return value;
                if (self.form_failed) return error.MultipartRejected;
                if (!self.route.multipart.enabled) return error.MultipartNotDeclared;
                if (comptime !@hasDecl(backend, "bodyStream")) return error.MultipartUnavailable;
                const parsed = parseForm(self, self.route.multipart) catch |err| {
                    self.form_failed = true;
                    if (err == error.MultipartRejected) return err;
                    const status = multipart_form.statusFor(err);
                    std.debug.print("multipart rejected route={s} status={d} error={s}\n", .{ self.route.raw_path, status, @errorName(err) });
                    self.request.close_after_response = true;
                    if (!self.response_committed) {
                        try backend.respondText(self.request, status, multipart_form.messageFor(err));
                        self.response_committed = true;
                        self.response_staged = false;
                        self.responded = true;
                    }
                    return error.MultipartRejected;
                };
                self.form_value = parsed;
                return parsed;
            }

            fn parseForm(self: *Context, limits: graph.MultipartSpec) !*multipart_form.Form {
                const content_type = backend.header(self.request, "content-type") orelse return error.NotMultipart;
                const boundary_value = try multipart_form.boundaryFrom(content_type);
                // The boundary lives in header memory that std_http's body reader
                // invalidates: copy it first.
                const boundary_copy = try self.allocator.dupe(u8, boundary_value);
                const buffer = try self.allocator.alloc(u8, 64 * 1024);
                const reader = backend.bodyStream(self.request, buffer) catch |err| switch (err) {
                    error.ExpectationFailed => return error.Malformed,
                    else => return err,
                };
                const result = try self.allocator.create(multipart_form.Form);
                result.* = multipart_form.parse(self.allocator, self.io, reader, boundary_copy, .{
                    .max_parts = limits.max_parts,
                    .max_field_bytes = limits.max_field_bytes,
                    .max_file_bytes = limits.max_file_bytes,
                }, uploadTempDir(limits.temp_dir)) catch |err| {
                    backend.bodyStreamDone(self.request, false);
                    return err;
                };
                backend.bodyStreamDone(self.request, true);
                return result;
            }

            /// Deletes the temp files of the form that were not saved.
            pub fn releaseForm(self: *Context) void {
                const read = self.form_value != null or self.form_failed;
                if (self.form_value) |value| value.deinit();
                self.form_value = null;
                if (comptime @hasDecl(backend, "abandonBody")) {
                    // Answered without reading the upload: a client waiting for
                    // 100 Continue never sends the body, so do not wait to drain it.
                    if (self.route.multipart.enabled and !read and backend.header(self.request, "expect") != null) {
                        backend.abandonBody(self.request);
                    }
                }
            }

            pub fn text(self: *Context, status: u16, response_body: []const u8) !void {
                try context_response.text(self, status, response_body);
            }

            pub fn textWithHeaders(self: *Context, status: u16, response_body: []const u8, headers: []const backend.Header) !void {
                try context_response.textWithHeaders(self, status, response_body, headers);
            }

            pub fn bytes(self: *Context, status: u16, content_type: []const u8, response_body: []const u8) !void {
                try context_response.bytes(self, status, content_type, response_body);
            }

            pub fn bytesWithHeaders(self: *Context, status: u16, content_type: []const u8, response_body: []const u8, headers: []const backend.Header) !void {
                try context_response.bytesWithHeaders(self, status, content_type, response_body, headers);
            }

            pub fn responseHeader(self: *Context, name: []const u8, value: []const u8) !void {
                try context_response.responseHeader(self, name, value);
            }

            fn stageBytes(self: *Context, status: u16, content_type: []const u8, response_body: []const u8, headers: []const backend.Header) !void {
                try context_response.stageBytes(self, status, content_type, response_body, headers);
            }

            pub fn commitResponse(self: *Context) !void {
                try context_response.commitResponse(self);
            }

            pub fn beginStream(self: *Context, status: u16, content_type: []const u8) !void {
                try context_response.beginStream(self, status, content_type);
            }

            pub fn writeChunk(self: *Context, chunk: []const u8) !void {
                try context_response.writeChunk(self, chunk);
            }

            pub fn endStream(self: *Context) !void {
                try context_response.endStream(self);
            }

            pub fn beginStreamWith(self: *Context, status: u16, content_type: []const u8, content_length: ?u64, headers: []const backend.Header) !void {
                try context_response.beginStreamWith(self, status, content_type, content_length, headers);
            }

            pub fn sendFile(self: *Context, file_path: []const u8, options: stream_response.SendFileOptions, headers: []const backend.Header) !void {
                try context_response.sendFile(self, file_path, options, headers);
            }

            pub fn meteoriteResponse(self: *Context) protocol.MeteoriteResponse {
                return context_response.meteoriteResponse(self);
            }

            pub fn json(self: *Context, status: u16, response_body: []const u8) !void {
                try context_response.json(self, status, response_body);
            }

            pub fn jsonWithHeaders(self: *Context, status: u16, response_body: []const u8, headers: []const backend.Header) !void {
                try context_response.jsonWithHeaders(self, status, response_body, headers);
            }

            pub fn empty(self: *Context, status: u16) !void {
                try context_response.empty(self, status);
            }

            pub fn emptyWithHeaders(self: *Context, status: u16, headers: []const backend.Header) !void {
                try context_response.emptyWithHeaders(self, status, headers);
            }

            pub fn redirect(self: *Context, status: u16, location: []const u8) !void {
                try context_response.redirect(self, status, location);
            }

            pub fn setCookie(self: *Context, buffer: []u8, name: []const u8, value: []const u8, options: protocol.CookieOptions) !backend.Header {
                _ = self;
                return context_response.setCookie(buffer, name, value, options);
            }

            pub fn scope(self: *Context, name: []const u8) ?[]const u8 {
                for (self.route.scope.context) |ref| {
                    if (std.mem.eql(u8, ref.key, name)) return ref.value;
                }
                return null;
            }
        };
    };
}
