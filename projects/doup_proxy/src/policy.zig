//! Decides where a session's requests may go, & resolves hosts to the address they're sent to.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const rules = @import("rules.zig");
const Rule = rules.Rule;
const Ip = rules.Ip;
const Destination = rules.Destination;

/// Every way resolving a host can fail.
pub const ResolveError = error{
    /// The host doesn't exist, or isn't a valid host name.
    UnknownHostName,
    /// Resolving failed for any other reason, eg: no name server could be reached.
    ResolveFailed,
    OutOfMemory,
    Canceled,
};

/// Resolves a host to every IP address it has.
pub const Resolver = struct {
    ptr: *anyopaque,
    resolveFn: *const fn (ptr: *anyopaque, io: Io, allocator: Allocator, host: []const u8) ResolveError![]Ip,

    /// Every address of `host`, allocated with `allocator`.
    pub fn resolve(self: Resolver, io: Io, allocator: Allocator, host: []const u8) ResolveError![]Ip {
        return self.resolveFn(self.ptr, io, allocator, host);
    }
};

/// How long `CachingResolver` remembers what the OS resolved by default. `getaddrinfo` doesn't give the record's TTL,
/// this is short enough to follow a host that moves & long enough to cover a burst of requests.
pub const dns_cache_ttl: Io.Duration = .fromSeconds(30);

/// Resolves with the OS (or `/etc/hosts` & `/etc/resolv.conf`), through `std.Io`.
pub const SystemResolver = struct {
    pub fn resolver(self: *SystemResolver) Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(_: *anyopaque, io: Io, allocator: Allocator, host: []const u8) ResolveError![]Ip {
        const name = Io.net.HostName.init(host) catch return error.UnknownHostName;
        // `lookup` never blocks with room for 16 results.
        var buffer: [32]Io.net.HostName.LookupResult = undefined;
        var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&buffer);
        name.lookup(io, &queue, .{ .port = 0 }) catch |err| return switch (err) {
            error.Canceled => error.Canceled,
            error.UnknownHostName, error.NoAddressReturned => error.UnknownHostName,
            else => error.ResolveFailed,
        };
        var ips: std.ArrayList(Ip) = .empty;
        errdefer ips.deinit(allocator);
        while (queue.getOne(io)) |result| switch (result) {
            .address => |address| {
                const ip = Ip.fromAddress(address);
                for (ips.items) |known| {
                    if (known.eql(ip)) break;
                } else try ips.append(allocator, ip);
            },
            .canonical_name => {},
        } else |err| switch (err) {
            error.Closed => {},
            error.Canceled => return error.Canceled,
        }
        return ips.toOwnedSlice(allocator);
    }
};

/// Remembers what `inner` resolved each host to for `ttl`, & has lookups of a host that's being resolved wait for
/// that rather than resolve it again. Failures are not remembered. Resolving can be slow, eg: ~50ms a lookup in a
/// docker container, which would otherwise be paid by every request. Safe to use from many threads at once.
pub const CachingResolver = struct {
    gpa: Allocator,
    inner: Resolver,
    ttl: Io.Duration,
    mutex: Io.Mutex = .init,
    entries: std.StringHashMapUnmanaged(*Entry) = .empty,

    const Entry = struct {
        /// The map's reference, plus one for every lookup using it.
        refs: usize,
        host: []u8,
        at: Io.Timestamp,
        done: Io.Event = .unset,
        ips: []Ip = &.{},
        err: ?ResolveError = null,
    };

    pub fn init(gpa: Allocator, inner: Resolver, ttl: Io.Duration) CachingResolver {
        return .{ .gpa = gpa, .inner = inner, .ttl = ttl };
    }

    /// Asserts no lookup is in progress.
    pub fn deinit(self: *CachingResolver) void {
        var it = self.entries.valueIterator();
        while (it.next()) |entry| self.free(entry.*);
        self.entries.deinit(self.gpa);
    }

    pub fn resolver(self: *CachingResolver) Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(ptr: *anyopaque, io: Io, allocator: Allocator, host: []const u8) ResolveError![]Ip {
        const self: *CachingResolver = @ptrCast(@alignCast(ptr));
        const entry, const resolving = try self.acquire(io, host);
        defer self.release(io, entry);
        if (resolving) {
            if (self.inner.resolve(io, self.gpa, host)) |ips| {
                entry.ips = ips;
            } else |err| entry.err = err;
            entry.done.set(io);
        } else try entry.done.wait(io);
        if (entry.err) |err| return err;
        return allocator.dupe(Ip, entry.ips);
    }

    /// The entry for `host`, & whether the caller must resolve it.
    fn acquire(self: *CachingResolver, io: Io, host: []const u8) ResolveError!struct { *Entry, bool } {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const now = Io.Clock.awake.now(io);
        if (self.entries.get(host)) |entry| {
            if (self.usable(entry, now)) {
                entry.refs += 1;
                return .{ entry, false };
            }
        }

        // Forget what can't be used anymore.
        var stale: std.ArrayList(*Entry) = .empty;
        defer stale.deinit(self.gpa);
        var it = self.entries.valueIterator();
        while (it.next()) |entry| {
            if (!self.usable(entry.*, now)) try stale.append(self.gpa, entry.*);
        }
        for (stale.items) |entry| {
            _ = self.entries.remove(entry.host);
            self.unref(entry);
        }

        const entry = try self.gpa.create(Entry);
        errdefer self.gpa.destroy(entry);
        entry.* = .{ .refs = 2, .host = try self.gpa.dupe(u8, host), .at = now };
        errdefer self.gpa.free(entry.host);
        try self.entries.put(self.gpa, entry.host, entry);
        return .{ entry, true };
    }

    fn usable(self: *CachingResolver, entry: *const Entry, now: Io.Timestamp) bool {
        if (!entry.done.isSet()) return true;
        if (entry.err != null) return false;
        return entry.at.durationTo(now).nanoseconds < self.ttl.nanoseconds;
    }

    fn release(self: *CachingResolver, io: Io, entry: *Entry) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.unref(entry);
    }

    fn unref(self: *CachingResolver, entry: *Entry) void {
        entry.refs -= 1;
        if (entry.refs == 0) self.free(entry);
    }

    fn free(self: *CachingResolver, entry: *Entry) void {
        self.gpa.free(entry.ips);
        self.gpa.free(entry.host);
        self.gpa.destroy(entry);
    }
};

/// Where a request may go, see the README's Rules section.
///
/// `deny` always wins. An empty `allow` allows every destination, a non-empty one only those it matches. `bot_allow`
/// works the same way, but on top of `allow`: a destination must be allowed by both, so a repo's config can never
/// widen it.
///
/// Addresses that are not on the internet (loopback, private, link-local, ...) are denied even when allowed, unless
/// they are explicitly allowed by an IP/CIDR rule or by a non-wildcard host rule. This keeps a plugin from reaching
/// the docker host, other containers & cloud metadata endpoints, including through DNS that it controls.
pub const Policy = struct {
    allow: []const Rule = &.{},
    deny: []const Rule = &.{},
    bot_allow: []const Rule = &.{},
    /// Host rules from the bot config (eg: a secret's hosts) whose non-public addresses count as explicitly allowed,
    /// eg: a GitHub Enterprise server on a private network. They never add to `allow`. Wildcards are ignored.
    trusted: []const Rule = &.{},

    /// Why a destination whose IP address is known is denied, `null` when it's allowed.
    pub fn check(self: Policy, allocator: Allocator, dest: Destination) Allocator.Error!?[]const u8 {
        for (self.deny) |rule| {
            if (rule.matches(dest)) return try std.fmt.allocPrint(allocator, "{f} is denied by \"{f}\"", .{ describe(dest), rule });
        }
        const allowed = firstMatch(self.allow, dest);
        if (self.allow.len > 0 and allowed == null) {
            return try std.fmt.allocPrint(allocator, "{f} is not in the allow list", .{describe(dest)});
        }
        const bot_allowed = firstMatch(self.bot_allow, dest);
        if (self.bot_allow.len > 0 and bot_allowed == null) {
            return try std.fmt.allocPrint(allocator, "{f} is not in the bot's allow list", .{describe(dest)});
        }
        const ip = dest.ip orelse return null;
        if (!rules.isNonPublicIp(ip)) return null;
        const explicit = anyExplicit(self.allow, dest) or anyExplicit(self.bot_allow, dest) or anyExplicit(self.trusted, dest);
        if (explicit) return null;
        return try std.fmt.allocPrint(allocator, "{f} is not a public address & is not explicitly allowed", .{describe(dest)});
    }

    /// Checks what can be checked before resolving `host`, so obviously denied requests fail early.
    pub fn precheck(self: Policy, allocator: Allocator, host: []const u8, port: u16) Allocator.Error!?[]const u8 {
        const normalized = try rules.normalizeHostAlloc(allocator, host);
        if (Ip.parse(normalized)) |ip| return self.check(allocator, .{ .host = normalized, .port = port, .ip = ip.normalize() });
        const dest: Destination = .{ .host = normalized, .port = port };
        for (self.deny) |rule| {
            if (rule.isHostRule() and rule.matches(dest)) {
                return try std.fmt.allocPrint(allocator, "{f} is denied by \"{f}\"", .{ describe(dest), rule });
            }
        }
        // Only host rules can be checked without an address, any other rule may still match once resolved.
        if (onlyHostRules(self.allow) and firstMatch(self.allow, dest) == null) {
            return try std.fmt.allocPrint(allocator, "{f} is not in the allow list", .{describe(dest)});
        }
        if (onlyHostRules(self.bot_allow) and firstMatch(self.bot_allow, dest) == null) {
            return try std.fmt.allocPrint(allocator, "{f} is not in the bot's allow list", .{describe(dest)});
        }
        return null;
    }

    pub const Resolved = union(enum) {
        /// The first allowed address, the request must be sent to exactly this.
        ip: Ip,
        /// Why the destination is denied, or could not be resolved.
        denied: []const u8,
    };

    /// Resolves `host` & picks the first of its addresses that is allowed. The request must then be sent to exactly
    /// that address, so a second DNS lookup can't send it somewhere else.
    pub fn resolve(self: Policy, io: Io, allocator: Allocator, host: []const u8, port: u16, resolver: Resolver) (Allocator.Error || Io.Cancelable)!Resolved {
        const normalized = try rules.normalizeHostAlloc(allocator, host);
        var single: [1]Ip = undefined;
        const ips: []const Ip = if (Ip.parse(normalized)) |ip| blk: {
            single[0] = ip;
            break :blk &single;
        } else resolver.resolve(io, allocator, normalized) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => return .{ .denied = try std.fmt.allocPrint(allocator, "could not resolve {s}: {t}", .{ normalized, err }) },
        };
        var first: ?[]const u8 = null;
        for (ips) |raw| {
            const ip = raw.normalize();
            const reason = try self.check(allocator, .{ .host = normalized, .port = port, .ip = ip }) orelse return .{ .ip = ip };
            if (first == null) first = reason;
        }
        return .{ .denied = first orelse try std.fmt.allocPrint(allocator, "could not resolve {s}", .{normalized}) };
    }
};

fn firstMatch(list: []const Rule, dest: Destination) ?Rule {
    for (list) |rule| {
        if (rule.matches(dest)) return rule;
    }
    return null;
}

fn anyExplicit(list: []const Rule, dest: Destination) bool {
    for (list) |rule| {
        if (!rule.isWildcard() and rule.matches(dest)) return true;
    }
    return false;
}

fn onlyHostRules(list: []const Rule) bool {
    if (list.len == 0) return false;
    for (list) |rule| {
        if (!rule.isHostRule()) return false;
    }
    return true;
}

/// `host:port`, & the IP address when it isn't the host, eg: `example.com:443 (10.0.0.1)`.
fn describe(dest: Destination) Described {
    return .{ .dest = dest };
}

const Described = struct {
    dest: Destination,

    pub fn format(self: Described, writer: *Io.Writer) Io.Writer.Error!void {
        const dest = self.dest;
        if (std.mem.indexOfScalar(u8, dest.host, ':') != null) {
            try writer.print("[{s}]:{d}", .{ dest.host, dest.port });
        } else {
            try writer.print("{s}:{d}", .{ dest.host, dest.port });
        }
        const ip = dest.ip orelse return;
        // SAFETY: only what `format` wrote is read, through `text`.
        var buf: [64]u8 = undefined;
        var text: Io.Writer = .fixed(&buf);
        try ip.format(&text);
        if (!std.mem.eql(u8, text.buffered(), dest.host)) try writer.print(" ({s})", .{text.buffered()});
    }
};

const testing = std.testing;

/// A policy for tests, its rules leak into `arena`.
fn testPolicy(arena: Allocator, allow: []const []const u8, deny: []const []const u8, bot_allow: []const []const u8) !Policy {
    return .{
        .allow = try rules.parseAll(arena, allow, null),
        .deny = try rules.parseAll(arena, deny, null),
        .bot_allow = try rules.parseAll(arena, bot_allow, null),
    };
}

fn testCheck(arena: Allocator, policy: Policy, host: []const u8, port: u16, ip: []const u8) !?[]const u8 {
    return policy.check(arena, .{ .host = host, .port = port, .ip = Ip.parse(ip).? });
}

fn expectContains(haystack: ?[]const u8, needle: []const u8) !void {
    const text = haystack orelse return error.TestExpectedDenied;
    // Shows both when it fails.
    if (std.mem.indexOf(u8, text, needle) == null) try testing.expectEqualStrings(needle, text);
}

/// Resolves every host to `ips`.
const FixedResolver = struct {
    ips: []const []const u8,

    fn resolver(self: *FixedResolver) Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(ptr: *anyopaque, _: Io, allocator: Allocator, _: []const u8) ResolveError![]Ip {
        const self: *FixedResolver = @ptrCast(@alignCast(ptr));
        const ips = try allocator.alloc(Ip, self.ips.len);
        for (self.ips, ips) |text, *ip| ip.* = Ip.parse(text).?;
        return ips;
    }
};

test "an empty allow list allows every public address" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open = try testPolicy(a, &.{}, &.{}, &.{});
    try testing.expectEqual(@as(?[]const u8, null), try testCheck(a, open, "example.com", 443, "93.184.216.34"));
    try testing.expectEqualStrings(
        "example.com:443 (10.0.0.1) is not a public address & is not explicitly allowed",
        (try testCheck(a, open, "example.com", 443, "10.0.0.1")).?,
    );
}

test "deny wins over allow" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policy = try testPolicy(a, &.{"*.example.com"}, &.{"evil.example.com"}, &.{});
    try testing.expectEqual(@as(?[]const u8, null), try testCheck(a, policy, "api.example.com", 443, "1.1.1.1"));
    try expectContains(try testCheck(a, policy, "evil.example.com", 443, "1.1.1.1"), "is denied by \"evil.example.com\"");
    try expectContains(try testCheck(a, policy, "other.com", 443, "1.1.1.1"), "is not in the allow list");
}

test "non public addresses need an explicit rule" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try testCheck(a, try testPolicy(a, &.{"*.corp.example"}, &.{}, &.{}), "a.corp.example", 443, "10.0.0.1") != null);
    try testing.expect(try testCheck(a, try testPolicy(a, &.{"a.corp.example"}, &.{}, &.{}), "a.corp.example", 443, "10.0.0.1") == null);
    try testing.expect(try testCheck(a, try testPolicy(a, &.{"10.0.0.0/8"}, &.{}, &.{}), "a.corp.example", 443, "10.0.0.1") == null);
    try testing.expect(try testCheck(a, try testPolicy(a, &.{"127.0.0.1"}, &.{}, &.{}), "127.0.0.1", 8080, "127.0.0.1") == null);
}

test "trusted rules only allow their own non public addresses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const trusted = try rules.parseAll(a, &.{ "ghe.corp.example", "*.corp.example" }, null);
    var open = try testPolicy(a, &.{}, &.{}, &.{});
    open.trusted = trusted;
    try testing.expect(try testCheck(a, open, "ghe.corp.example", 443, "10.0.0.1") == null);
    try testing.expect(try testCheck(a, open, "other.corp.example", 443, "10.0.0.1") != null);
    // Trust never adds to the allow list.
    var limited = try testPolicy(a, &.{"a.com"}, &.{}, &.{});
    limited.trusted = trusted;
    try expectContains(try testCheck(a, limited, "ghe.corp.example", 443, "10.0.0.1"), "allow list");
}

test "the bots allow list is a ceiling the allow list cannot widen" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const open = try testPolicy(a, &.{}, &.{}, &.{"*.example.com"});
    try testing.expect(try testCheck(a, open, "api.example.com", 443, "1.1.1.1") == null);
    try expectContains(try testCheck(a, open, "other.com", 443, "1.1.1.1"), "is not in the bot's allow list");

    // Both lists must allow it.
    const both = try testPolicy(a, &.{ "api.example.com", "other.com" }, &.{}, &.{"*.example.com"});
    try testing.expect(try testCheck(a, both, "api.example.com", 443, "1.1.1.1") == null);
    try expectContains(try testCheck(a, both, "other.com", 443, "1.1.1.1"), "bot's allow list");
    try expectContains(try testCheck(a, both, "www.example.com", 443, "1.1.1.1"), "is not in the allow list");

    // Deny still wins, & no bot allow list means no ceiling.
    const denied = try testPolicy(a, &.{}, &.{"evil.example.com"}, &.{"*.example.com"});
    try expectContains(try testCheck(a, denied, "evil.example.com", 443, "1.1.1.1"), "denied");
    try testing.expect(try testCheck(a, try testPolicy(a, &.{}, &.{}, &.{}), "other.com", 443, "1.1.1.1") == null);
}

test "the bots allow list can explicitly allow non public addresses" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try testCheck(a, try testPolicy(a, &.{}, &.{}, &.{"ghe.corp.example"}), "ghe.corp.example", 443, "10.0.0.1") == null);
    try testing.expect(try testCheck(a, try testPolicy(a, &.{}, &.{}, &.{"10.0.0.0/8"}), "a.corp.example", 443, "10.0.0.1") == null);
    try testing.expect(try testCheck(a, try testPolicy(a, &.{}, &.{}, &.{"*.corp.example"}), "a.corp.example", 443, "10.0.0.1") != null);
}

test "prechecks apply the bots allow list" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const host_only = try testPolicy(a, &.{}, &.{}, &.{"example.com"});
    try expectContains(try host_only.precheck(a, "other.com", 443), "bot's allow list");
    try testing.expect(try host_only.precheck(a, "example.com", 443) == null);

    const cidr = try testPolicy(a, &.{}, &.{}, &.{"10.0.0.0/8"});
    try testing.expect(try cidr.precheck(a, "anything.com", 443) == null);
    try testing.expect(try cidr.precheck(a, "8.8.8.8", 443) != null);
}

test "prechecks deny what they can without resolving" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policy = try testPolicy(a, &.{"example.com"}, &.{"*.evil.com"}, &.{});
    try testing.expect(try policy.precheck(a, "x.evil.com", 443) != null);
    try testing.expect(try policy.precheck(a, "other.com", 443) != null);
    try testing.expect(try policy.precheck(a, "Example.COM", 443) == null);
    try testing.expect(try policy.precheck(a, "169.254.169.254", 80) != null);

    // A CIDR rule can only be checked once the host is resolved.
    const cidr = try testPolicy(a, &.{"10.0.0.0/8"}, &.{}, &.{});
    try testing.expect(try cidr.precheck(a, "anything.com", 443) == null);
}

test "resolving picks the first allowed address" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const policy = try testPolicy(a, &.{}, &.{"1.1.1.1"}, &.{});
    var three: FixedResolver = .{ .ips = &.{ "1.1.1.1", "10.0.0.1", "8.8.8.8" } };
    const picked = try policy.resolve(testing.io, a, "example.com", 443, three.resolver());
    try testing.expect(picked.ip.eql(Ip.parse("8.8.8.8").?));

    var denied: FixedResolver = .{ .ips = &.{"1.1.1.1"} };
    try expectContains((try policy.resolve(testing.io, a, "example.com", 443, denied.resolver())).denied, "denied");
    var none: FixedResolver = .{ .ips = &.{} };
    try testing.expectEqualStrings("could not resolve example.com", (try policy.resolve(testing.io, a, "example.com", 443, none.resolver())).denied);
}

test "an ip host is not resolved" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var other: FixedResolver = .{ .ips = &.{"1.1.1.1"} };
    const picked = try (Policy{}).resolve(testing.io, arena.allocator(), "8.8.4.4", 53, other.resolver());
    try testing.expect(picked.ip.eql(Ip.parse("8.8.4.4").?));
}

/// Counts its lookups, each takes 20ms, & `fails.example` fails.
const SlowResolver = struct {
    calls: std.atomic.Value(u8) = .init(0),

    fn resolver(self: *SlowResolver) Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(ptr: *anyopaque, io: Io, allocator: Allocator, host: []const u8) ResolveError![]Ip {
        const self: *SlowResolver = @ptrCast(@alignCast(ptr));
        const n = self.calls.fetchAdd(1, .seq_cst);
        try io.sleep(.fromMilliseconds(20), .awake);
        if (std.mem.eql(u8, host, "fails.example")) return error.UnknownHostName;
        const ips = try allocator.alloc(Ip, 1);
        ips[0] = .{ .v4 = 0x01010100 + @as(u32, n) };
        return ips;
    }
};

fn lookupInto(resolver: Resolver, io: Io, host: []const u8, out: *Ip) ResolveError!void {
    const ips = try resolver.resolve(io, testing.allocator, host);
    defer testing.allocator.free(ips);
    out.* = ips[0];
}

/// For `Io.Group`, whose tasks may only fail with `Canceled`.
fn lookupConcurrently(resolver: Resolver, io: Io, host: []const u8, out: *(ResolveError!Ip)) Io.Cancelable!void {
    // SAFETY: only read when `lookupInto` succeeded, so set it.
    var ip: Ip = undefined;
    out.* = if (lookupInto(resolver, io, host, &ip)) ip else |err| err;
}

test "the caching resolver shares lookups until they expire" {
    const io = testing.io;
    var inner: SlowResolver = .{};
    var cached: CachingResolver = .init(testing.allocator, inner.resolver(), .fromMilliseconds(100));
    defer cached.deinit();
    const resolver = cached.resolver();

    // Lookups made at once share the one resolution, as do those after it.
    var first: ResolveError!Ip = undefined;
    var second: ResolveError!Ip = undefined;
    var group: Io.Group = .init;
    try group.concurrent(io, lookupConcurrently, .{ resolver, io, "a.example", &first });
    try group.concurrent(io, lookupConcurrently, .{ resolver, io, "a.example", &second });
    try group.await(io);
    var a = try first;
    try testing.expect(a.eql(.{ .v4 = 0x01010100 }) and (try second).eql(a));
    try testing.expectEqual(@as(u8, 1), inner.calls.load(.seq_cst));
    try lookupInto(resolver, io, "a.example", &a);
    try testing.expectEqual(@as(u8, 1), inner.calls.load(.seq_cst));

    // Failures aren't remembered.
    for (0..2) |_| try testing.expectError(error.UnknownHostName, resolver.resolve(io, testing.allocator, "fails.example"));
    try testing.expectEqual(@as(u8, 3), inner.calls.load(.seq_cst));

    try io.sleep(.fromMilliseconds(150), .awake);
    try lookupInto(resolver, io, "a.example", &a);
    try testing.expect(a.eql(.{ .v4 = 0x01010103 }));
}

test "the system resolver resolves localhost" {
    var system: SystemResolver = .{};
    const ips = try system.resolver().resolve(testing.io, testing.allocator, "localhost");
    defer testing.allocator.free(ips);
    try testing.expect(ips.len > 0);
    for (ips) |ip| try testing.expect(rules.isNonPublicIp(ip));
}
