//! Benchmarks the in process proxy (what WASM plugins' requests go through) against the real crates.io sparse index,
//! fetching the index file of every crate in `support/bench_crates.txt`, with & without the response cache. A port of
//! the Rust crate's `tests/bench.rs`.
//!
//! Needs the network, so it's skipped unless `DOUP_BENCH=1`, see `task bench:proxy`. `DOUP_BENCH_CONCURRENCY` (default
//! 8) sets how many requests are in flight at once.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;

/// The sparse index URL of every crate in the list.
fn indexUrls(arena: Allocator) ![]const []const u8 {
    var urls: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, @embedFile("support/bench_crates.txt"), '\n');
    while (lines.next()) |line| {
        const name = std.mem.trim(u8, line, " \r");
        if (name.len == 0 or name[0] == '#') continue;
        const path = switch (name.len) {
            1 => try std.fmt.allocPrint(arena, "1/{s}", .{name}),
            2 => try std.fmt.allocPrint(arena, "2/{s}", .{name}),
            3 => try std.fmt.allocPrint(arena, "3/{s}/{s}", .{ name[0..1], name }),
            else => try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ name[0..2], name[2..4], name }),
        };
        try urls.append(arena, try std.fmt.allocPrint(arena, "https://index.crates.io/{s}", .{path}));
    }
    return urls.items;
}

/// Every request's duration & cache status.
const Logs = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    durations: std.ArrayList(f64) = .empty,
    statuses: std.ArrayList(spec.CacheStatus) = .empty,
    failures: usize = 0,

    fn sink(self: *Logs) doup_proxy.session.LogSink {
        return .{ .ptr = self, .logFn = logFn };
    }

    fn logFn(ptr: ?*anyopaque, entry: spec.LogEntry) void {
        const self: *Logs = @ptrCast(@alignCast(ptr.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (entry.decision != .allowed) {
            std.debug.print("{s}: {s}\n", .{ entry.url, entry.reason orelse "" });
            self.failures += 1;
        }
        self.durations.append(testing.allocator, entry.duration_ms) catch @panic("out of memory");
        self.statuses.append(testing.allocator, entry.cache) catch @panic("out of memory");
    }

    fn clear(self: *Logs) void {
        self.durations.clearRetainingCapacity();
        self.statuses.clearRetainingCapacity();
    }

    fn deinit(self: *Logs) void {
        self.durations.deinit(testing.allocator);
        self.statuses.deinit(testing.allocator);
    }
};

/// Hands out the URLs to the workers.
const Work = struct {
    session: *doup_proxy.Session,
    urls: []const []const u8,
    next: std.atomic.Value(usize) = .init(0),

    fn worker(self: *Work) Io.Cancelable!void {
        while (true) {
            const index = self.next.fetchAdd(1, .monotonic);
            if (index >= self.urls.len) return;
            self.fetch(self.urls[index]) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => std.debug.print("{s}: {t}\n", .{ self.urls[index], err }),
            };
        }
    }

    fn fetch(self: *Work, url: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const target = (try doup_proxy.upstream.Target.fromUrl(a, url)).?;
        const outcome = try self.session.send(a, target, .{ .method = .GET, .path = url[std.mem.indexOfScalarPos(u8, url, "https://".len, '/').?..], .headers = .empty }, .{});
        switch (outcome) {
            .response => |value| {
                var response = value;
                defer response.deinit();
                // 404s are fine, eg: crates from git.
                _ = try response.body.discardRemaining();
            },
            else => {},
        }
    }
};

fn run(io: Io, name: []const u8, session: *doup_proxy.Session, logs: *Logs, urls: []const []const u8, concurrency: usize) !void {
    logs.clear();
    var work: Work = .{ .session = session, .urls = urls };
    const started = Io.Clock.awake.now(io);
    var group: Io.Group = .init;
    for (0..concurrency) |_| try group.concurrent(io, Work.worker, .{&work});
    try group.await(io);
    const wall_ns: f64 = @floatFromInt(started.durationTo(Io.Clock.awake.now(io)).nanoseconds);

    std.mem.sort(f64, logs.durations.items, {}, std.sort.asc(f64));
    const durations = logs.durations.items;
    const pick = struct {
        fn pick(sorted: []const f64, q: f64) f64 {
            if (sorted.len == 0) return 0;
            return sorted[@intFromFloat(@as(f64, @floatFromInt(sorted.len - 1)) * q)];
        }
    }.pick;
    var counts: std.EnumArray(spec.CacheStatus, usize) = .initFill(0);
    for (logs.statuses.items) |status| counts.getPtr(status).* += 1;
    std.debug.print("{s:<28} n={d:<4} wall={d:>7.2}s p50={d:>6.1}ms p90={d:>6.1}ms max={d:>6.1}ms hit={d} revalidated={d} miss={d} bypass={d}\n", .{
        name,                 durations.len,    wall_ns / std.time.ns_per_s, pick(durations, 0.5), pick(durations, 0.9),
        pick(durations, 1.0), counts.get(.hit), counts.get(.revalidated),    counts.get(.miss),    counts.get(.bypass),
    });
}

fn newSession(io: Io, cache: ?*doup_proxy.ResponseCache, logs: *Logs) !*doup_proxy.Session {
    return .create(testing.allocator, io, .{ .id = "bench", .cache = cache != null }, .{ .cache = cache, .log = logs.sink() }, null);
}

test "in process session against the crates.io index" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const enabled = testing.environ.getAlloc(a, "DOUP_BENCH") catch return error.SkipZigTest;
    if (!std.mem.eql(u8, enabled, "1")) return error.SkipZigTest;
    const concurrency_text = testing.environ.getAlloc(a, "DOUP_BENCH_CONCURRENCY") catch "8";
    const concurrency = std.fmt.parseInt(usize, concurrency_text, 10) catch 8;

    const urls = try indexUrls(a);
    std.debug.print("\n{d} index files, {d} at a time\n", .{ urls.len, concurrency });
    var logs: Logs = .{ .io = io };
    defer logs.deinit();

    const uncached = try newSession(io, null, &logs);
    defer uncached.destroy();
    try run(io, "no cache, 1st", uncached, &logs, urls, concurrency);
    try run(io, "no cache, 2nd (same session)", uncached, &logs, urls, concurrency);

    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const cache: *doup_proxy.ResponseCache = try .open(testing.allocator, io, tmp.dir, "cache", .{});
    defer cache.close();
    const cached = try newSession(io, cache, &logs);
    defer cached.destroy();
    try run(io, "cold cache", cached, &logs, urls, concurrency);
    try run(io, "warm cache", cached, &logs, urls, concurrency);
    // A new session, as every run of doup gets, on the same cache.
    const fresh = try newSession(io, cache, &logs);
    defer fresh.destroy();
    try run(io, "warm cache, new session", fresh, &logs, urls, concurrency);
    try testing.expectEqual(@as(usize, 0), logs.failures);
}
