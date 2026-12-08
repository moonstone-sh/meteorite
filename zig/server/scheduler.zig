//! Timers for Lua apps (docs/lifecycle.md): one process-wide scheduler
//! thread keeps the pending timers and hands each due one to an executor as a
//! job, so timer code runs where handlers run (event-loop workers, or a small
//! task pool for the other strategies) and never on the scheduler thread.
//!
//! - One-shot (`interval_ms == 0`) and repeating timers. A repeating timer
//!   keeps its cadence (due times are `start + n * interval`); a run that
//!   overruns skips the ticks it missed instead of queueing them, so a timer
//!   never runs twice at once.
//! - `cancel` works from any thread, also from inside the timer's own run
//!   (it then does not run again).
//! - `stop` cancels everything and waits, bounded, for runs in progress.
//!
//! The scheduler knows nothing about Lua: `fire` gets the timer (its `task`
//! index and `data`), or a timer carries its own native `job`.
const std = @import("std");
const Io = std.Io;

pub const Job = struct {
    ptr: *anyopaque,
    run: *const fn (ptr: *anyopaque) void,
};

/// Queues a job to run on some worker thread.
pub const Submit = *const fn (io: Io, job: Job) void;

pub const Timer = struct {
    id: u64,
    due_ms: i64,
    /// 0: runs once.
    interval_ms: u32,
    /// What to run, for `fire` (the caller's task index).
    task: u32 = 0,
    /// Owned copy of the caller's data.
    data: []u8 = &.{},
    /// Native timers run this instead of `fire`.
    native: ?Job = null,
    scheduler: *Scheduler,
    running: bool = false,
    cancelled: bool = false,
};

pub const Scheduler = struct {
    io: Io,
    submit: Submit,
    fire: *const fn (timer: *const Timer) void,

    mutex: Io.Mutex = .init,
    /// Timers waiting to be due.
    waiting: std.ArrayList(*Timer) = .empty,
    /// Every live timer (waiting or running), for `cancel`.
    by_id: std.AutoHashMapUnmanaged(u64, *Timer) = .empty,
    running: usize = 0,
    next_id: u64 = 1,
    stopping: bool = false,
    thread: ?std.Thread = null,
    /// Bumped whenever the earliest due time may have changed.
    wake: std.atomic.Value(u32) = .init(0),

    pub fn init(io: Io, submit: Submit, fire: *const fn (timer: *const Timer) void) Scheduler {
        return .{ .io = io, .submit = submit, .fire = fire };
    }

    fn nowMs(self: *Scheduler) i64 {
        return Io.Timestamp.now(self.io, .awake).toMilliseconds();
    }

    fn poke(self: *Scheduler) void {
        _ = self.wake.fetchAdd(1, .release);
        self.io.futexWake(u32, &self.wake.raw, 1);
    }

    /// Schedules `task` after `delay_ms`, then every `interval_ms` (0: once).
    /// `data` is copied. Returns the timer id (never 0).
    pub fn add(self: *Scheduler, delay_ms: u32, interval_ms: u32, task: u32, data: []const u8) !u64 {
        return self.addTimer(delay_ms, interval_ms, task, data, null);
    }

    /// A one-shot native timer: `job` runs on the executor after `delay_ms`.
    pub fn addNative(self: *Scheduler, delay_ms: u32, job: Job) !u64 {
        return self.addTimer(delay_ms, 0, 0, "", job);
    }

    fn addTimer(self: *Scheduler, delay_ms: u32, interval_ms: u32, task: u32, data: []const u8, native: ?Job) !u64 {
        const allocator = std.heap.smp_allocator;
        const timer = try allocator.create(Timer);
        errdefer allocator.destroy(timer);
        const owned = try allocator.dupe(u8, data);
        errdefer allocator.free(owned);
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            if (self.stopping) return error.ShuttingDown;
            if (self.thread == null) self.thread = try std.Thread.spawn(.{}, loop, .{self});
            timer.* = .{
                .id = self.next_id,
                .due_ms = self.nowMs() + delay_ms,
                .interval_ms = interval_ms,
                .task = task,
                .data = owned,
                .native = native,
                .scheduler = self,
            };
            try self.by_id.put(allocator, timer.id, timer);
            errdefer _ = self.by_id.remove(timer.id);
            try self.waiting.append(allocator, timer);
            self.next_id += 1;
        }
        self.poke();
        return timer.id;
    }

    /// Cancels a timer. True when it was pending or running (a running one
    /// finishes its run but does not run again); false for an unknown id.
    pub fn cancel(self: *Scheduler, id: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const timer = self.by_id.get(id) orelse return false;
        if (timer.cancelled) return false;
        if (timer.running) {
            timer.cancelled = true;
            return true;
        }
        for (self.waiting.items, 0..) |item, i| {
            if (item == timer) {
                _ = self.waiting.swapRemove(i);
                break;
            }
        }
        _ = self.by_id.remove(id);
        destroy(timer);
        return true;
    }

    /// Cancels a timer that has not started running. False when it is
    /// running (it then runs to the end) or unknown: whoever owns what its
    /// job refers to can tell whether the job will still run.
    pub fn cancelPending(self: *Scheduler, id: u64) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const timer = self.by_id.get(id) orelse return false;
        if (timer.running or timer.cancelled) return false;
        for (self.waiting.items, 0..) |item, i| {
            if (item == timer) {
                _ = self.waiting.swapRemove(i);
                break;
            }
        }
        _ = self.by_id.remove(id);
        destroy(timer);
        return true;
    }

    /// Number of timers pending or running.
    pub fn count(self: *Scheduler) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.by_id.count();
    }

    /// Cancels every timer and waits up to `timeout_ms` for runs in progress.
    /// Further `add`s fail with `error.ShuttingDown`.
    pub fn stop(self: *Scheduler, timeout_ms: u32) void {
        {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.stopping = true;
            for (self.waiting.items) |timer| {
                _ = self.by_id.remove(timer.id);
                destroy(timer);
            }
            self.waiting.clearRetainingCapacity();
            var it = self.by_id.valueIterator();
            while (it.next()) |timer| timer.*.cancelled = true;
        }
        self.poke();
        // The scheduler thread sees `stopping` and ends.
        const thread = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            const thread = self.thread;
            self.thread = null;
            break :blk thread;
        };
        if (thread) |t| t.join();
        var waited: u32 = 0;
        while (waited < timeout_ms) : (waited += 10) {
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.running == 0) return;
            }
            self.io.sleep(.fromMilliseconds(10), .awake) catch return;
        }
    }

    fn destroy(timer: *Timer) void {
        std.heap.smp_allocator.free(timer.data);
        std.heap.smp_allocator.destroy(timer);
    }

    fn loop(self: *Scheduler) void {
        var due: std.ArrayList(*Timer) = .empty;
        defer due.deinit(std.heap.smp_allocator);
        while (true) {
            var earliest: ?i64 = null;
            var seq: u32 = undefined;
            {
                self.mutex.lockUncancelable(self.io);
                defer self.mutex.unlock(self.io);
                if (self.stopping) return;
                seq = self.wake.load(.acquire);
                const now = self.nowMs();
                var i: usize = 0;
                while (i < self.waiting.items.len) {
                    const timer = self.waiting.items[i];
                    if (timer.due_ms <= now) {
                        // Out of memory: leave it waiting and retry on the next pass.
                        due.append(std.heap.smp_allocator, timer) catch break;
                        _ = self.waiting.swapRemove(i);
                        timer.running = true;
                        self.running += 1;
                        continue;
                    }
                    earliest = if (earliest) |e| @min(e, timer.due_ms) else timer.due_ms;
                    i += 1;
                }
            }
            if (due.items.len > 0) {
                for (due.items) |timer| self.submit(self.io, .{ .ptr = timer, .run = runTimer });
                due.clearRetainingCapacity();
                continue;
            }
            const timeout: Io.Timeout = if (earliest) |e|
                .{ .duration = .{ .raw = .fromMilliseconds(@max(1, e - self.nowMs())), .clock = .awake } }
            else
                .none;
            self.io.futexWaitTimeout(u32, &self.wake.raw, seq, timeout) catch {};
        }
    }

    fn runTimer(ptr: *anyopaque) void {
        const timer: *Timer = @ptrCast(@alignCast(ptr));
        const self = timer.scheduler;
        if (timer.native) |job| job.run(job.ptr) else self.fire(timer);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.running -= 1;
        timer.running = false;
        if (timer.cancelled or timer.interval_ms == 0 or self.stopping) {
            _ = self.by_id.remove(timer.id);
            destroy(timer);
            return;
        }
        // Keep the cadence; skip the ticks a long run overlapped.
        const now = self.nowMs();
        const interval: i64 = timer.interval_ms;
        var next = timer.due_ms + interval;
        if (next <= now) next += (@divFloor(now - next, interval) + 1) * interval;
        timer.due_ms = next;
        self.waiting.append(std.heap.smp_allocator, timer) catch {
            _ = self.by_id.remove(timer.id);
            destroy(timer);
            return;
        };
        self.poke();
    }
};

/// The executor of strategies without an event loop: a few threads that
/// run timer and task jobs in order of submission.
pub const TaskPool = struct {
    threads: usize,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    jobs: std.ArrayList(Job) = .empty,
    head: usize = 0,
    started: bool = false,

    pub fn submit(self: *TaskPool, io: Io, job: Job) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (!self.started) {
            var spawned: usize = 0;
            for (0..self.threads) |_| {
                const thread = std.Thread.spawn(.{}, worker, .{ self, io }) catch break;
                thread.detach();
                spawned += 1;
            }
            self.started = spawned > 0;
        }
        if (!self.started) {
            // No thread could be started: run it here rather than lose it.
            self.mutex.unlock(io);
            defer self.mutex.lockUncancelable(io);
            return job.run(job.ptr);
        }
        self.jobs.append(std.heap.smp_allocator, job) catch {
            self.mutex.unlock(io);
            defer self.mutex.lockUncancelable(io);
            return job.run(job.ptr);
        };
        self.ready.signal(io);
    }

    fn worker(self: *TaskPool, io: Io) void {
        while (true) {
            const job = blk: {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                while (self.head == self.jobs.items.len) self.ready.waitUncancelable(io, &self.mutex);
                const job = self.jobs.items[self.head];
                self.head += 1;
                if (self.head == self.jobs.items.len) {
                    self.jobs.clearRetainingCapacity();
                    self.head = 0;
                }
                break :blk job;
            };
            job.run(job.ptr);
        }
    }
};

// ------------------------------------------------------------ tests

const testing = std.testing;

const Record = struct {
    var mutex: Io.Mutex = .init;
    var fired: [64]struct { task: u32, at: i64, data_len: usize } = undefined;
    var n: usize = 0;
    var cancel_self: u64 = 0;
    var fail_task: u32 = 99;

    fn reset() void {
        n = 0;
        cancel_self = 0;
    }

    fn fire(timer: *const Timer) void {
        const io = timer.scheduler.io;
        mutex.lockUncancelable(io);
        if (n < fired.len) {
            fired[n] = .{ .task = timer.task, .at = Io.Timestamp.now(io, .awake).toMilliseconds(), .data_len = timer.data.len };
            n += 1;
        }
        const count_for_task = blk: {
            var c: usize = 0;
            for (fired[0..n]) |f| if (f.task == timer.task) {
                c += 1;
            };
            break :blk c;
        };
        mutex.unlock(io);
        // Cancelling itself from its own run: it must not run again.
        if (cancel_self != 0 and timer.id == cancel_self and count_for_task == 2) _ = timer.scheduler.cancel(timer.id);
    }

    fn countOf(task: u32) usize {
        var c: usize = 0;
        for (fired[0..n]) |f| if (f.task == task) {
            c += 1;
        };
        return c;
    }
};

fn inline_submit(io: Io, job: Job) void {
    _ = io;
    job.run(job.ptr);
}

var test_pool: TaskPool = .{ .threads = 2 };
fn pool_submit(io: Io, job: Job) void {
    test_pool.submit(io, job);
}

test "one-shot and repeating timers keep time" {
    const io = testing.io;
    Record.reset();
    var s = Scheduler.init(io, pool_submit, Record.fire);
    const start = Io.Timestamp.now(io, .awake).toMilliseconds();
    _ = try s.add(80, 0, 1, "abc");
    const every = try s.add(30, 30, 2, "");
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expect(s.cancel(every));
    try testing.expect(!s.cancel(every)); // already gone
    try io.sleep(.fromMilliseconds(60), .awake);
    try testing.expectEqual(@as(usize, 1), Record.countOf(1));
    const repeats = Record.countOf(2);
    try testing.expect(repeats >= 5 and repeats <= 7); // ticks at 30, 60, ... 180 (+ scheduling slack)
    for (Record.fired[0..Record.n]) |f| {
        if (f.task == 1) {
            try testing.expectEqual(@as(usize, 3), f.data_len);
            try testing.expect(f.at - start >= 80 and f.at - start < 80 + 40);
        }
    }
    // Repeats stay on the cadence (no drift from run time).
    var k: i64 = 1;
    for (Record.fired[0..Record.n]) |f| {
        if (f.task != 2) continue;
        try testing.expect(f.at - start >= 30 * k and f.at - start < 30 * k + 40);
        k += 1;
    }
    s.stop(1000);
    try testing.expectError(error.ShuttingDown, s.add(1, 0, 3, ""));
}

test "cancel before it fires, and from inside its own run" {
    const io = testing.io;
    Record.reset();
    var s = Scheduler.init(io, inline_submit, Record.fire);
    const never = try s.add(40, 0, 7, "");
    try testing.expect(s.cancel(never));
    Record.cancel_self = try s.add(10, 10, 8, "");
    try io.sleep(.fromMilliseconds(120), .awake);
    try testing.expectEqual(@as(usize, 0), Record.countOf(7));
    try testing.expectEqual(@as(usize, 2), Record.countOf(8));
    try testing.expectEqual(@as(usize, 0), s.count());
    s.stop(1000);
}

const Native = struct {
    var hits = std.atomic.Value(u32).init(0);
    fn run(_: *anyopaque) void {
        _ = hits.fetchAdd(1, .acq_rel);
    }
};

test "native timers and stop" {
    const io = testing.io;
    Record.reset();
    var s = Scheduler.init(io, pool_submit, Record.fire);
    var dummy: u8 = 0;
    _ = try s.addNative(10, .{ .ptr = &dummy, .run = Native.run });
    const pending = try s.addNative(10_000, .{ .ptr = &dummy, .run = Native.run });
    // cancelPending: only a timer that has not started running.
    const pending2 = try s.addNative(10_000, .{ .ptr = &dummy, .run = Native.run });
    try testing.expect(s.cancelPending(pending2));
    try testing.expect(!s.cancelPending(pending2));
    try testing.expect(!s.cancel(pending2));
    _ = pending;
    try io.sleep(.fromMilliseconds(60), .awake);
    try testing.expectEqual(@as(u32, 1), Native.hits.load(.acquire));
    try testing.expectEqual(@as(usize, 1), s.count());
    s.stop(1000);
    try testing.expectEqual(@as(usize, 0), s.count());
}
