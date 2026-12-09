//! A shared HTTP cache (RFC 9111) of GET responses, kept on disk & shared by every proxy, in & out of process, & every
//! run of doup. The least recently used responses are evicted once it holds more than its `max_size`.
//!
//! Several processes may use one cache dir at once (the host & any number of sidecar proxies, through a bind mount),
//! so there's no database, only files that are each replaced atomically:
//!
//! - `entries/<sha256 of the URL>.json`: the response's cache policy (headers included), status & body file. Its
//!   mtime is when it was last used.
//! - `bodies/<random>`: a response body. A new one is written for every response stored, so replacing an entry never
//!   changes a body someone may be reading.
//!
//! Races between processes are benign: the worst case is a response that's stored twice, or a body that's orphaned
//! until the next sweep.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const known_folders = @import("known-folders");
const spec = @import("spec.zig");
const cache_policy = @import("cache_policy.zig");
const CachePolicy = cache_policy.CachePolicy;
const Headers = @import("headers.zig").Headers;
const dates = @import("dates.zig");

/// Names doup's cache dir, the proxy's cache is its `proxy` subdir.
pub const cache_dir_env = "DOUP_CACHE_DIR";

/// Bodies no entry refers to are removed once they're this old, younger ones may still be being written.
const sweep_age_ms: i64 = 60 * 60 * 1000;

/// The largest entry file read, they only hold a URL, headers & a few numbers.
const max_entry_file = 16 * 1024 * 1024;

/// `$DOUP_CACHE_DIR/proxy`, else `<the OS's cache dir>/doup/proxy`, eg: `~/.cache/doup/proxy`. `null` when there's no
/// cache dir, eg: no `$HOME`.
pub fn defaultDir(allocator: Allocator, io: Io, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get(cache_dir_env)) |dir| {
        if (dir.len > 0) return try std.fs.path.join(allocator, &.{ dir, "proxy" });
    }
    const cache = try known_folders.getPath(io, allocator, env, .cache) orelse return null;
    defer allocator.free(cache);
    return try std.fs.path.join(allocator, &.{ cache, "doup", "proxy" });
}

/// What's in an entry file.
const Entry = struct {
    url: []const u8,
    status: u16,
    policy: CachePolicy,
    body: []const u8,
    size: u64,
};

/// A cached response, see `ResponseCache.lookup`.
pub const Lookup = union(enum) {
    /// May be used as is.
    fresh: Cached,
    /// Must be revalidated first, by sending the request upstream with `Stale.conditional` headers.
    stale: Stale,
};

/// A response from the cache: its head & its body, already open so it can't vanish. Close `body` once read.
pub const Cached = struct {
    status: u16,
    headers: []const Header,
    body: Io.File,
};

/// A stale response, see `ResponseCache.revalidated`.
pub const Stale = struct {
    key: Key,
    entry: Entry,
    /// The headers to revalidate it with, eg: `If-None-Match`.
    conditional: cache_policy.Conditional,
};

/// The hex SHA-256 of a URL.
const Key = [64]u8;

fn keyOf(url: []const u8) Key {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(url, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// A response cache in a dir. Safe to use from many threads at once.
pub const ResponseCache = struct {
    gpa: Allocator,
    io: Io,
    entries: Io.Dir,
    bodies: Io.Dir,
    options: spec.CacheOptions,
    /// What this process thinks the cache holds, re-counted from disk whenever it's over `max_size`.
    size: std.atomic.Value(u64) = .init(0),

    /// Opens the cache in `path` (relative to `dir`, or absolute), creating it if need be, then removes leftovers &
    /// evicts what's over `max_size`. Close it with `close`.
    pub fn open(gpa: Allocator, io: Io, dir: Io.Dir, path: []const u8, options: spec.CacheOptions) !*ResponseCache {
        var root = try dir.createDirPathOpen(io, path, .{});
        defer root.close(io);
        var entries = try root.createDirPathOpen(io, "entries", .{ .open_options = .{ .iterate = true } });
        errdefer entries.close(io);
        var bodies = try root.createDirPathOpen(io, "bodies", .{ .open_options = .{ .iterate = true } });
        errdefer bodies.close(io);
        const self = try gpa.create(ResponseCache);
        self.* = .{ .gpa = gpa, .io = io, .entries = entries, .bodies = bodies, .options = options };
        self.sweep();
        self.evict(true);
        return self;
    }

    pub fn close(self: *ResponseCache) void {
        self.entries.close(self.io);
        self.bodies.close(self.io);
        self.gpa.destroy(self);
    }

    /// The cached response to `request`, which must be a GET with an absolute URL & the headers the plugin sent (ie:
    /// with placeholders rather than secrets). Allocates in `arena`.
    pub fn lookup(self: *ResponseCache, arena: Allocator, request: cache_policy.Request) Allocator.Error!?Lookup {
        if (!std.mem.eql(u8, request.method, "GET")) return null;
        const key = keyOf(request.url);
        const entry = try self.read(arena, &key) orelse return null;
        if (!std.mem.eql(u8, entry.url, request.url)) return null;
        switch (try entry.policy.beforeRequest(arena, request, dates.nowMs(self.io))) {
            .fresh => |headers| {
                const body = self.openBody(arena, &key, entry) orelse return null;
                self.touch(&key);
                return .{ .fresh = .{ .status = entry.status, .headers = headers, .body = body } };
            },
            .stale => |stale| {
                if (!stale.matches or stale.conditional.isEmpty()) return null;
                return .{ .stale = .{ .key = key, .entry = entry, .conditional = stale.conditional } };
            },
        }
    }

    /// Updates a stale entry with `status` & `headers`, the response to its revalidation, returning what to send the
    /// plugin when the stored response is still valid (a 304), `null` when the response must be used instead.
    pub fn revalidated(self: *ResponseCache, arena: Allocator, stale: Stale, request: cache_policy.Request, status: u16, headers: []const Header) Allocator.Error!?Cached {
        var response: Headers = try .fromSlice(arena, headers);
        response.remove("set-cookie");
        var entry = stale.entry;
        const now = dates.nowMs(self.io);
        const policy = try entry.policy.afterResponse(arena, request, status, response.items(), now) orelse {
            // The stored response can't be used anymore, forget it rather than revalidate it in vain every time.
            self.forget(arena, &stale.key, entry);
            return null;
        };
        const body = self.openBody(arena, &stale.key, entry) orelse return null;
        entry.policy = policy;
        bestEffort(self.writeEntry(arena, &stale.key, entry));
        return .{ .status = entry.status, .headers = try policy.cachedResponseHeaders(arena, now), .body = body };
    }

    /// Starts storing the response to `request`, `null` when it may not be stored. The writer borrows from `arena`, so
    /// must be finished or aborted before it's freed.
    pub fn store(self: *ResponseCache, arena: Allocator, request: cache_policy.Request, status: u16, headers: []const Header) Allocator.Error!?CacheWriter {
        if (!std.mem.eql(u8, request.method, "GET") or status != 200) return null;
        // Cookies are never replayed to another client. A response that sets one is only stored when it explicitly
        // allows caching, as it may be personalised otherwise. Some CDNs, eg: Cloudflare, add one to every response.
        var response: Headers = try .fromSlice(arena, headers);
        if (response.contains("set-cookie")) {
            if (!explicitlyCacheable(response)) return null;
            response.remove("set-cookie");
        }
        const now = dates.nowMs(self.io);
        const policy: CachePolicy = .init(request, status, response.items(), now);
        const revalidatable = response.contains("etag") or response.contains("last-modified");
        if (!policy.isStorable() or (policy.timeToLive(now) == 0 and !revalidatable)) return null;
        if (response.get("content-length")) |text| {
            const length = std.fmt.parseInt(u64, std.mem.trim(u8, text, " "), 10) catch 0;
            if (length > self.options.max_entry_size) return null;
        }
        const body = try randomHex(arena, self.io, 16);
        const file = self.bodies.createFile(self.io, body, .{}) catch return null;
        return .{
            .cache = self,
            .arena = arena,
            .file = file,
            .key = keyOf(request.url),
            .entry = .{ .url = request.url, .status = status, .policy = policy, .body = body, .size = 0 },
        };
    }

    /// How many responses the cache holds & their total size.
    pub fn stats(self: *ResponseCache) Allocator.Error!spec.CacheStats {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        var out: spec.CacheStats = .{};
        for (try self.scan(arena.allocator())) |entry| {
            out.entries += 1;
            out.size += entry.size;
        }
        return out;
    }

    /// Removes every response.
    pub fn clear(self: *ResponseCache) !void {
        for ([_]Io.Dir{ self.entries, self.bodies }) |dir| {
            var it = dir.iterate();
            while (try it.next(self.io)) |file| {
                if (file.kind != .file) continue;
                dir.deleteFile(self.io, file.name) catch |err| switch (err) {
                    error.FileNotFound => {},
                    else => |e| return e,
                };
            }
        }
        self.size.store(0, .monotonic);
    }

    fn entryName(key: *const Key) [@sizeOf(Key) + ".json".len]u8 {
        return key.* ++ ".json".*;
    }

    fn read(self: *ResponseCache, arena: Allocator, key: *const Key) Allocator.Error!?Entry {
        const name = &entryName(key);
        const text = self.entries.readFileAlloc(self.io, name, arena, .limited(max_entry_file)) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        return std.json.parseFromSliceLeaky(Entry, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => {
                // Written by an incompatible doup, or corrupt.
                bestEffort(self.entries.deleteFile(self.io, name));
                return null;
            },
        };
    }

    /// Writes `entry` atomically, so a reader sees either the old or the new one.
    fn writeEntry(self: *ResponseCache, arena: Allocator, key: *const Key, entry: Entry) !void {
        const tmp = try std.fmt.allocPrint(arena, ".{s}.{s}.tmp", .{ key, try randomHex(arena, self.io, 4) });
        errdefer bestEffort(self.entries.deleteFile(self.io, tmp));
        try self.entries.writeFile(self.io, .{ .sub_path = tmp, .data = try std.json.Stringify.valueAlloc(arena, entry, .{}) });
        try self.entries.rename(tmp, self.entries, &entryName(key), self.io);
    }

    /// Opens an entry's body, forgetting the entry when its body has gone.
    fn openBody(self: *ResponseCache, arena: Allocator, key: *const Key, entry: Entry) ?Io.File {
        return self.bodies.openFile(self.io, entry.body, .{}) catch {
            // Only if it still refers to that body, another process may have replaced it since.
            const current = self.read(arena, key) catch return null;
            if (current != null and std.mem.eql(u8, current.?.body, entry.body)) {
                bestEffort(self.entries.deleteFile(self.io, &entryName(key)));
            }
            return null;
        };
    }

    /// Removes an entry & its body, if it still refers to that body.
    fn forget(self: *ResponseCache, arena: Allocator, key: *const Key, entry: Entry) void {
        const current = self.read(arena, key) catch return orelse return;
        if (!std.mem.eql(u8, current.body, entry.body)) return;
        bestEffort(self.entries.deleteFile(self.io, &entryName(key)));
        bestEffort(self.bodies.deleteFile(self.io, entry.body));
    }

    /// Marks an entry as just used.
    fn touch(self: *ResponseCache, key: *const Key) void {
        bestEffort(self.entries.setTimestampsNow(self.io, &entryName(key), .{}));
    }

    fn commit(self: *ResponseCache, arena: Allocator, key: *const Key, entry: Entry) !void {
        const old = try self.read(arena, key);
        try self.writeEntry(arena, key, entry);
        if (old) |previous| {
            if (!std.mem.eql(u8, previous.body, entry.body)) bestEffort(self.bodies.deleteFile(self.io, previous.body));
        }
        _ = self.size.fetchAdd(entry.size, .monotonic);
        self.evict(false);
    }

    const Scanned = struct {
        key: Key,
        /// When it was last used.
        used: i96,
        size: u64,
        body: []const u8,
    };

    /// Every entry, with when it was last used.
    fn scan(self: *ResponseCache, arena: Allocator) Allocator.Error![]Scanned {
        var out: std.ArrayList(Scanned) = .empty;
        var it = self.entries.iterate();
        while (it.next(self.io) catch null) |file| {
            if (file.kind != .file or file.name.len != 64 + ".json".len or !std.mem.endsWith(u8, file.name, ".json")) continue;
            const key: Key = file.name[0..64].*;
            const stat = self.entries.statFile(self.io, file.name, .{}) catch continue;
            const entry = try self.read(arena, &key) orelse continue;
            try out.append(arena, .{ .key = key, .used = stat.mtime.nanoseconds, .size = entry.size, .body = entry.body });
        }
        return out.items;
    }

    /// Removes the least recently used entries until the cache fits in `max_size`. Only counts what's on disk when
    /// this process thinks it's over, or when `force`d.
    fn evict(self: *ResponseCache, force: bool) void {
        const max = self.options.max_size;
        if (!force and self.size.load(.monotonic) <= max) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const entries = self.scan(arena.allocator()) catch return;
        var total: u64 = 0;
        for (entries) |entry| total += entry.size;
        std.mem.sort(Scanned, entries, {}, struct {
            fn lessThan(_: void, a: Scanned, b: Scanned) bool {
                return a.used < b.used;
            }
        }.lessThan);
        for (entries) |entry| {
            if (total <= max) break;
            bestEffort(self.entries.deleteFile(self.io, &entryName(&entry.key)));
            bestEffort(self.bodies.deleteFile(self.io, entry.body));
            total -|= entry.size;
        }
        self.size.store(total, .monotonic);
    }

    /// Removes old bodies that no entry refers to, eg: from a proxy that stopped while storing a response, & leftover
    /// temp files of entries that were being written.
    fn sweep(self: *ResponseCache) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const entries = self.scan(a) catch return;
        var referenced: std.StringHashMapUnmanaged(void) = .empty;
        for (entries) |entry| referenced.put(a, entry.body, {}) catch return;
        const before: i96 = @as(i96, dates.nowMs(self.io) - sweep_age_ms) * std.time.ns_per_ms;
        var bodies = self.bodies.iterate();
        while (bodies.next(self.io) catch null) |file| {
            if (file.kind != .file or referenced.contains(file.name)) continue;
            if (self.isOlderThan(self.bodies, file.name, before)) bestEffort(self.bodies.deleteFile(self.io, file.name));
        }
        var tmps = self.entries.iterate();
        while (tmps.next(self.io) catch null) |file| {
            if (file.kind != .file or !std.mem.startsWith(u8, file.name, ".")) continue;
            if (self.isOlderThan(self.entries, file.name, before)) bestEffort(self.entries.deleteFile(self.io, file.name));
        }
    }

    fn isOlderThan(self: *ResponseCache, dir: Io.Dir, name: []const u8, before: i96) bool {
        const stat = dir.statFile(self.io, name, .{}) catch return false;
        return stat.mtime.nanoseconds < before;
    }
};

/// Writes a response body to the cache as it's streamed to the plugin, abandoning it if it gets too large.
pub const CacheWriter = struct {
    cache: *ResponseCache,
    arena: Allocator,
    file: ?Io.File,
    size: u64 = 0,
    key: Key,
    entry: Entry,

    /// Appends a chunk of the body.
    pub fn write(self: *CacheWriter, chunk: []const u8) void {
        const file = self.file orelse return;
        self.size += chunk.len;
        if (self.size > self.cache.options.max_entry_size) return self.abort();
        file.writeStreamingAll(self.cache.io, chunk) catch self.abort();
    }

    /// The whole body has been written, adds the response to the cache.
    pub fn finish(self: *CacheWriter) void {
        const file = self.file orelse return;
        self.file = null;
        const io = self.cache.io;
        self.entry.size = self.size;
        const synced = if (file.sync(io)) true else |_| false;
        file.close(io);
        if (!synced or std.meta.isError(self.cache.commit(self.arena, &self.key, self.entry))) {
            bestEffort(self.cache.bodies.deleteFile(io, self.entry.body));
        }
    }

    /// Gives up on the response, eg: the plugin went away before it was all sent. Does nothing once finished.
    pub fn abort(self: *CacheWriter) void {
        const file = self.file orelse return;
        self.file = null;
        file.close(self.cache.io);
        bestEffort(self.cache.bodies.deleteFile(self.cache.io, self.entry.body));
    }
};

/// Best effort: the cache still works when it fails, eg: another process removed the file first.
fn bestEffort(result: anytype) void {
    if (result) |_| {} else |_| {}
}

/// `bytes` random bytes as lower case hex.
pub fn randomHex(allocator: Allocator, io: Io, comptime bytes: usize) Allocator.Error![]const u8 {
    var buf: [bytes]u8 = undefined;
    io.random(&buf);
    return allocator.dupe(u8, &std.fmt.bytesToHex(buf, .lower));
}

fn explicitlyCacheable(headers: Headers) bool {
    for (headers.items()) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, "cache-control")) continue;
        var it = std.mem.splitScalar(u8, header.value, ',');
        while (it.next()) |directive| {
            const trimmed = std.mem.trim(u8, directive, " \t");
            const name = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '=') orelse trimmed.len];
            for ([_][]const u8{ "public", "s-maxage", "max-age" }) |explicit| {
                if (std.ascii.eqlIgnoreCase(name, explicit)) return true;
            }
        }
    }
    return false;
}

const testing = std.testing;

const test_url = "https://example.com/a";

const TestCache = struct {
    tmp: testing.TmpDir,
    cache: *ResponseCache,
    arena: std.heap.ArenaAllocator,

    fn init(options: spec.CacheOptions) !TestCache {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .cache = try .open(testing.allocator, testing.io, tmp.dir, "cache", options), .arena = .init(testing.allocator) };
    }

    fn deinit(self: *TestCache) void {
        self.cache.close();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// Another instance on the same dir, eg: another process's.
    fn reopen(self: *TestCache, options: spec.CacheOptions) !*ResponseCache {
        return .open(testing.allocator, testing.io, self.tmp.dir, "cache", options);
    }

    fn store(self: *TestCache, cache: *ResponseCache, url: []const u8, headers: []const Header, body: []const u8) !bool {
        var writer = try cache.store(self.arena.allocator(), .{ .url = url }, 200, headers) orelse return false;
        writer.write(body);
        writer.finish();
        return true;
    }

    fn freshBody(self: *TestCache, cache: *ResponseCache, url: []const u8) !?[]const u8 {
        const found = try cache.lookup(self.arena.allocator(), .{ .url = url }) orelse return null;
        const cached = switch (found) {
            .fresh => |cached| cached,
            .stale => return null,
        };
        defer cached.body.close(testing.io);
        var buf: [256]u8 = undefined;
        var reader = cached.body.reader(testing.io, &buf);
        return try reader.interface.allocRemaining(self.arena.allocator(), .unlimited);
    }

    fn count(self: *TestCache, sub_path: []const u8) !usize {
        var dir = try self.tmp.dir.openDir(testing.io, sub_path, .{ .iterate = true });
        defer dir.close(testing.io);
        var n: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |_| n += 1;
        return n;
    }
};

const small: spec.CacheOptions = .{ .max_size = 1000, .max_entry_size = 100 };
const max_age_60: []const Header = &.{.{ .name = "cache-control", .value = "max-age=60" }};

test "fresh responses are served by another instance" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    try testing.expect(try t.store(t.cache, test_url, max_age_60, "hello"));
    const other = try t.reopen(small);
    defer other.close();
    try testing.expectEqualStrings("hello", (try t.freshBody(other, test_url)).?);
    try testing.expectEqual(spec.CacheStats{ .entries = 1, .size = 5 }, try other.stats());
    try testing.expectEqual(@as(?[]const u8, null), try t.freshBody(other, "https://example.com/b"));
}

test "only storable responses are stored" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    const a = t.arena.allocator();
    try testing.expect(!try t.store(t.cache, test_url, &.{.{ .name = "cache-control", .value = "no-store" }}, "x"));
    try testing.expect(!try t.store(t.cache, test_url, &.{.{ .name = "cache-control", .value = "private, max-age=60" }}, "x"));
    try testing.expect(!try t.store(t.cache, test_url, &.{}, "x")); // no freshness & nothing to revalidate with
    try testing.expect(!try t.store(t.cache, test_url, &.{ max_age_60[0], .{ .name = "content-length", .value = "101" } }, "x"));
    try testing.expect(try t.cache.store(a, .{ .url = test_url }, 404, max_age_60) == null);
    try testing.expect(try t.cache.store(a, .{ .url = test_url, .method = "POST" }, 200, max_age_60) == null);
}

test "cookies need explicit caching" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    try testing.expect(!try t.store(t.cache, test_url, &.{ .{ .name = "set-cookie", .value = "a=b" }, .{ .name = "etag", .value = "\"1\"" } }, "x"));
    try testing.expect(try t.store(t.cache, test_url, &.{ .{ .name = "set-cookie", .value = "a=b" }, .{ .name = "cache-control", .value = "public, max-age=60" } }, "x"));
    const cached = (try t.cache.lookup(t.arena.allocator(), .{ .url = test_url })).?.fresh;
    defer cached.body.close(testing.io);
    const headers: Headers = try .fromSlice(t.arena.allocator(), cached.headers);
    try testing.expect(!headers.contains("set-cookie"));
}

test "oversized bodies are abandoned" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    var writer = (try t.cache.store(t.arena.allocator(), .{ .url = test_url }, 200, max_age_60)).?;
    writer.write(&@as([60]u8, @splat(0)));
    writer.write(&@as([60]u8, @splat(0)));
    writer.finish();
    try testing.expect(try t.cache.lookup(t.arena.allocator(), .{ .url = test_url }) == null);
    try testing.expectEqual(@as(usize, 0), try t.count("cache/bodies"));
}

test "stale responses are revalidated" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    const a = t.arena.allocator();
    try testing.expect(try t.store(t.cache, test_url, &.{ .{ .name = "cache-control", .value = "no-cache" }, .{ .name = "etag", .value = "\"v1\"" } }, "cached"));
    const request: cache_policy.Request = .{ .url = test_url };
    const stale = (try t.cache.lookup(a, request)).?.stale;
    try testing.expectEqualStrings("\"v1\"", stale.conditional.if_none_match.?);
    const cached = (try t.cache.revalidated(a, stale, request, 304, &.{.{ .name = "etag", .value = "\"v1\"" }})).?;
    defer cached.body.close(testing.io);
    try testing.expectEqual(@as(u16, 200), cached.status);
    var buf: [64]u8 = undefined;
    var reader = cached.body.reader(testing.io, &buf);
    try testing.expectEqualStrings("cached", try reader.interface.allocRemaining(a, .unlimited));

    const again = (try t.cache.lookup(a, request)).?.stale;
    try testing.expect(try t.cache.revalidated(a, again, request, 200, &.{.{ .name = "etag", .value = "\"v2\"" }}) == null);
    // A response that can't be revalidated is forgotten.
    try testing.expect(try t.cache.lookup(a, request) == null);
}

test "least recently used entries are evicted" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    for ([_][]const u8{ "a", "b", "c" }) |name| {
        const url = try std.fmt.allocPrint(t.arena.allocator(), "https://example.com/{s}", .{name});
        try testing.expect(try t.store(t.cache, url, max_age_60, &@as([100]u8, @splat(0))));
        try testing.io.sleep(.fromMilliseconds(20), .awake);
    }
    // Using `a` makes `b` the least recently used.
    try testing.expect(try t.freshBody(t.cache, "https://example.com/a") != null);
    const smaller = try t.reopen(.{ .max_size = 250, .max_entry_size = 100 });
    defer smaller.close();
    try testing.expect(try t.freshBody(smaller, "https://example.com/b") == null);
    try testing.expect(try t.freshBody(smaller, "https://example.com/a") != null);
    try testing.expect(try t.freshBody(smaller, "https://example.com/c") != null);
    try testing.expectEqual(@as(usize, 2), try t.count("cache/bodies"));
}

test "replacing an entry removes its old body and clear removes everything" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    try testing.expect(try t.store(t.cache, test_url, max_age_60, "one"));
    try testing.expect(try t.store(t.cache, test_url, max_age_60, "two"));
    try testing.expectEqualStrings("two", (try t.freshBody(t.cache, test_url)).?);
    try testing.expectEqual(@as(usize, 1), try t.count("cache/bodies"));

    try t.cache.clear();
    try testing.expectEqual(spec.CacheStats{}, try t.cache.stats());
    try testing.expect(try t.freshBody(t.cache, test_url) == null);
}

test "entries whose body has gone are forgotten" {
    var t: TestCache = try .init(small);
    defer t.deinit();
    try testing.expect(try t.store(t.cache, test_url, max_age_60, "x"));
    var bodies = try t.tmp.dir.openDir(testing.io, "cache/bodies", .{ .iterate = true });
    defer bodies.close(testing.io);
    var it = bodies.iterate();
    while (try it.next(testing.io)) |file| try bodies.deleteFile(testing.io, file.name);
    try testing.expect(try t.cache.lookup(t.arena.allocator(), .{ .url = test_url }) == null);
    try testing.expectEqual(@as(u64, 0), (try t.cache.stats()).entries);
}

test "the default dir is under DOUP_CACHE_DIR, else the OS's cache dir" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(cache_dir_env, "/tmp/doup-cache");
    const dir = (try defaultDir(testing.allocator, testing.io, &env)).?;
    defer testing.allocator.free(dir);
    try testing.expectEqualStrings("/tmp/doup-cache" ++ std.fs.path.sep_str ++ "proxy", dir);

    try env.put(cache_dir_env, "");
    try env.put("HOME", "/home/someone");
    try env.put("XDG_CACHE_HOME", "/home/someone/.cache");
    if (try defaultDir(testing.allocator, testing.io, &env)) |os_dir| {
        defer testing.allocator.free(os_dir);
        try testing.expect(std.mem.endsWith(u8, os_dir, std.fs.path.sep_str ++ "doup" ++ std.fs.path.sep_str ++ "proxy"));
    }
}
