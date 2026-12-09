//! When a response may be stored in & served from a shared HTTP cache (RFC 9111). A port of the parts of
//! [http-cache-semantics](https://github.com/kornelski/rusty-http-cache-semantics) (which the Rust crate used) that
//! the response cache needs, always configured as a shared cache.
//!
//! A `CachePolicy` is plain data (JSON serializable), it borrows its strings. Times are unix milliseconds.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const Headers = @import("headers.zig").Headers;
const dates = @import("dates.zig");

/// How long an `immutable` response is fresh for, at least, when it says nothing else.
const immutable_min_ttl_s: f64 = 24 * 60 * 60;

/// The share of the time since `Last-Modified` a response without explicit freshness is fresh for.
const heuristic_fraction: f64 = 0.1;

const understood_statuses = [_]u16{ 200, 203, 204, 300, 301, 302, 303, 307, 308, 404, 405, 410, 414, 501 };
const cacheable_by_default = [_]u16{ 200, 203, 204, 206, 300, 301, 308, 404, 405, 410, 414, 501 };

/// Never taken from a revalidation's response, they describe its own body.
const excluded_from_revalidation_update = [_][]const u8{ "content-length", "content-encoding", "transfer-encoding", "content-range" };

/// Dropped from a cached response: they're about the connection it arrived on, or set anew (`date`).
const hop_by_hop = [_][]const u8{ "date", "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te", "trailer", "transfer-encoding", "upgrade" };

/// A request, as far as the cache is concerned.
pub const Request = struct {
    method: []const u8 = "GET",
    /// Absolute, eg: `https://example.com/a?b`.
    url: []const u8,
    headers: []const Header = &.{},
};

/// The headers to revalidate a stale response with, see `CachePolicy.beforeRequest`.
pub const Conditional = struct {
    if_none_match: ?[]const u8 = null,
    if_modified_since: ?[]const u8 = null,

    pub fn isEmpty(self: Conditional) bool {
        return self.if_none_match == null and self.if_modified_since == null;
    }
};

pub const BeforeRequest = union(enum) {
    /// May be used as is, with these headers.
    fresh: []const Header,
    /// Must be revalidated first. `matches` is false when the request is for something else (eg: another `Vary`).
    stale: struct { matches: bool, conditional: Conditional },
};

pub const CachePolicy = struct {
    method: []const u8,
    url: []const u8,
    request_headers: []const Header,
    status: u16,
    response_headers: []const Header,
    /// When the response was received.
    response_time: i64,

    /// The policy of `request`'s response, received at `now`.
    pub fn init(request: Request, status: u16, response_headers: []const Header, now: i64) CachePolicy {
        return .{
            .method = request.method,
            .url = request.url,
            .request_headers = request.headers,
            .status = status,
            .response_headers = response_headers,
            .response_time = now,
        };
    }

    /// Whether the response may be stored at all, by a shared cache.
    pub fn isStorable(self: CachePolicy) bool {
        const req_cc: CacheControl = .parse(self.request_headers);
        const res_cc = self.responseCacheControl();
        const method_ok = eql(self.method, "GET") or eql(self.method, "HEAD") or (eql(self.method, "POST") and self.hasExplicitExpiration(res_cc));
        const authorized = get(self.request_headers, "authorization") != null;
        return !req_cc.no_store and
            method_ok and
            contains(&understood_statuses, self.status) and
            !res_cc.no_store and
            !res_cc.private and
            (!authorized or res_cc.must_revalidate or res_cc.public or res_cc.s_maxage != null) and
            (get(self.response_headers, "expires") != null or res_cc.max_age != null or res_cc.s_maxage != null or
                res_cc.public or contains(&cacheable_by_default, self.status));
    }

    /// How long the response stays fresh, from `now`, in milliseconds. 0 once it's stale.
    pub fn timeToLive(self: CachePolicy, now: i64) i64 {
        const ttl_s = self.maxAge() - self.age(now);
        return if (ttl_s <= 0) 0 else @intFromFloat(ttl_s * 1000);
    }

    /// Whether it may be served without revalidation, `matches` when the request is for the same thing.
    pub fn beforeRequest(self: CachePolicy, allocator: Allocator, request: Request, now: i64) Allocator.Error!BeforeRequest {
        const matches = self.requestMatches(request, false);
        if (matches and self.satisfiesWithoutRevalidation(request, now)) {
            return .{ .fresh = try self.cachedResponseHeaders(allocator, now) };
        }
        return .{ .stale = .{ .matches = matches, .conditional = try self.conditional(allocator, request) } };
    }

    /// The updated policy when `status` & `response_headers`, the response to revalidating with `request`, say the
    /// stored response is still valid (a `304` with the same validators). `null` when it can't be used anymore.
    pub fn afterResponse(self: CachePolicy, allocator: Allocator, request: Request, status: u16, response_headers: []const Header, now: i64) Allocator.Error!?CachePolicy {
        if (!self.requestMatches(request, false) or status != 304) return null;
        const old_etag = get(self.response_headers, "etag");
        const new_etag = get(response_headers, "etag");
        const old_modified = get(self.response_headers, "last-modified");
        const new_modified = get(response_headers, "last-modified");
        const matches = if (new_etag != null and !isWeak(new_etag.?))
            old_etag != null and eql(stripWeak(old_etag.?), new_etag.?)
        else if (old_etag != null and new_etag != null)
            eql(stripWeak(old_etag.?), stripWeak(new_etag.?))
        else if (old_modified) |old|
            new_modified != null and eql(old, new_modified.?)
        else
            old_etag == null and new_etag == null and new_modified == null;
        if (!matches) return null;

        // The stored headers, updated with those the revalidation's response gave.
        var merged: std.ArrayList(Header) = .empty;
        for (self.response_headers, 0..) |header, i| {
            const updated = get(response_headers, header.name) != null and !containsName(&excluded_from_revalidation_update, header.name);
            if (!updated) {
                try merged.append(allocator, header);
            } else if (firstIndex(self.response_headers, header.name) == i) {
                for (response_headers) |new| {
                    if (std.ascii.eqlIgnoreCase(new.name, header.name)) try merged.append(allocator, new);
                }
            }
        }
        return init(request, self.status, try merged.toOwnedSlice(allocator), now);
    }

    /// The stored response's headers, to serve it with at `now`: without hop-by-hop headers, with `Age` & `Date`.
    pub fn cachedResponseHeaders(self: CachePolicy, allocator: Allocator, now: i64) Allocator.Error![]const Header {
        const stored: Headers = try .fromSlice(allocator, self.response_headers);
        var headers = try stored.endToEnd(allocator);
        for (hop_by_hop) |name| headers.remove(name);
        headers.remove("age");
        const age_s = @max(0, @round(self.age(now)));
        try headers.append(allocator, "age", try std.fmt.allocPrint(allocator, "{d}", .{@as(i64, @intFromFloat(age_s))}));
        try headers.append(allocator, "date", try dates.formatHttpDate(allocator, now));
        return headers.list.toOwnedSlice(allocator);
    }

    /// How old the response is at `now`, in seconds.
    fn age(self: CachePolicy, now: i64) f64 {
        const received: f64 = @floatFromInt(@max(0, std.fmt.parseInt(i64, get(self.response_headers, "age") orelse "0", 10) catch 0));
        const resident: f64 = @as(f64, @floatFromInt(now - self.response_time)) / 1000;
        return received + resident;
    }

    /// How long the response is fresh for, from when it was generated, in seconds.
    fn maxAge(self: CachePolicy) f64 {
        const cc = self.responseCacheControl();
        if (!self.isStorable() or cc.no_cache) return 0;
        // A shared cache must not serve a response that sets a cookie to another client, unless told it may.
        if (get(self.response_headers, "set-cookie") != null and !cc.public and !cc.immutable) return 0;
        if (eql(std.mem.trim(u8, get(self.response_headers, "vary") orelse "", " "), "*")) return 0;
        if (cc.proxy_revalidate) return 0;
        if (cc.s_maxage) |seconds| return @floatFromInt(seconds);
        if (cc.max_age) |seconds| return @floatFromInt(seconds);

        const default_min_ttl: f64 = if (cc.immutable) immutable_min_ttl_s else 0;
        const server_date = self.date();
        if (get(self.response_headers, "expires")) |text| {
            const expires = dates.parseHttpDate(text) orelse return 0;
            if (expires < server_date) return 0;
            return @max(default_min_ttl, @as(f64, @floatFromInt(expires - server_date)) / 1000);
        }
        if (get(self.response_headers, "last-modified")) |text| {
            if (dates.parseHttpDate(text)) |last_modified| {
                if (server_date > last_modified) {
                    return @max(default_min_ttl, @as(f64, @floatFromInt(server_date - last_modified)) / 1000 * heuristic_fraction);
                }
            }
        }
        return default_min_ttl;
    }

    /// When the response was generated, by its `Date`, else when it was received.
    fn date(self: CachePolicy) i64 {
        if (get(self.response_headers, "date")) |text| {
            if (dates.parseHttpDate(text)) |server_date| return server_date;
        }
        return self.response_time;
    }

    fn responseCacheControl(self: CachePolicy) CacheControl {
        var cc: CacheControl = .parse(self.response_headers);
        // `Pragma: no-cache` only counts without `Cache-Control`, for HTTP/1.0 servers.
        if (get(self.response_headers, "cache-control") == null) {
            if (get(self.response_headers, "pragma")) |pragma| cc.no_cache = std.mem.indexOf(u8, pragma, "no-cache") != null;
        }
        return cc;
    }

    fn hasExplicitExpiration(self: CachePolicy, cc: CacheControl) bool {
        return cc.s_maxage != null or cc.max_age != null or get(self.response_headers, "expires") != null;
    }

    fn satisfiesWithoutRevalidation(self: CachePolicy, request: Request, now: i64) bool {
        const cc: CacheControl = .parse(request.headers);
        if (cc.no_cache) return false;
        if (get(request.headers, "pragma")) |pragma| if (std.mem.indexOf(u8, pragma, "no-cache") != null) return false;
        const current_age = self.age(now);
        if (cc.max_age) |max| if (current_age > @as(f64, @floatFromInt(max))) return false;
        if (cc.min_fresh) |min| if (self.timeToLive(now) < min * 1000) return false;
        const max_age = self.maxAge();
        if (max_age <= current_age) {
            const allows_stale = if (cc.max_stale) |max_stale| !self.responseCacheControl().must_revalidate and switch (max_stale) {
                .any => true,
                .seconds => |seconds| @as(f64, @floatFromInt(seconds)) > current_age - max_age,
            } else false;
            if (!allows_stale) return false;
        }
        return true;
    }

    fn requestMatches(self: CachePolicy, request: Request, allow_head: bool) bool {
        if (self.url.len > 0 and !eql(self.url, request.url)) return false;
        if (!optionalEql(get(self.request_headers, "host"), get(request.headers, "host"))) return false;
        if (!eql(self.method, request.method) and !(allow_head and eql(request.method, "HEAD"))) return false;
        return self.varyMatches(request);
    }

    fn varyMatches(self: CachePolicy, request: Request) bool {
        const vary = get(self.response_headers, "vary") orelse return true;
        if (eql(std.mem.trim(u8, vary, " "), "*")) return false;
        var it = std.mem.splitScalar(u8, vary, ',');
        while (it.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;
            if (!optionalEql(get(request.headers, name), get(self.request_headers, name))) return false;
        }
        return true;
    }

    /// `If-None-Match` & `If-Modified-Since` for revalidating with `request`, keeping any it has of its own.
    fn conditional(self: CachePolicy, allocator: Allocator, request: Request) Allocator.Error!Conditional {
        if (!self.requestMatches(request, true) or !self.isStorable()) return .{};
        var out: Conditional = .{
            .if_none_match = get(request.headers, "if-none-match"),
            .if_modified_since = get(request.headers, "if-modified-since"),
        };
        if (get(self.response_headers, "etag")) |etag| {
            out.if_none_match = if (out.if_none_match) |theirs| try std.fmt.allocPrint(allocator, "{s}, {s}", .{ theirs, etag }) else etag;
        }
        const forbids_weak = get(request.headers, "accept-ranges") != null or get(request.headers, "if-match") != null or
            get(request.headers, "if-unmodified-since") != null or !eql(self.method, "GET");
        if (forbids_weak) {
            out.if_modified_since = null;
            if (out.if_none_match) |list| {
                var strong: std.ArrayList(u8) = .empty;
                var it = std.mem.splitScalar(u8, list, ',');
                while (it.next()) |raw| {
                    const etag = std.mem.trim(u8, raw, " \t");
                    if (etag.len == 0 or isWeak(etag)) continue;
                    if (strong.items.len > 0) try strong.appendSlice(allocator, ", ");
                    try strong.appendSlice(allocator, etag);
                }
                out.if_none_match = if (strong.items.len == 0) null else strong.items;
            }
        } else if (out.if_modified_since == null) {
            out.if_modified_since = get(self.response_headers, "last-modified");
        }
        return out;
    }
};

/// The directives of every `Cache-Control` header in a list.
const CacheControl = struct {
    no_store: bool = false,
    no_cache: bool = false,
    private: bool = false,
    public: bool = false,
    must_revalidate: bool = false,
    proxy_revalidate: bool = false,
    immutable: bool = false,
    max_age: ?i64 = null,
    s_maxage: ?i64 = null,
    min_fresh: ?i64 = null,
    max_stale: ?union(enum) { any, seconds: i64 } = null,

    fn parse(headers: []const Header) CacheControl {
        var cc: CacheControl = .{};
        for (headers) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "cache-control")) continue;
            var it = std.mem.splitScalar(u8, header.value, ',');
            while (it.next()) |directive| {
                const trimmed = std.mem.trim(u8, directive, " \t");
                const eq = std.mem.indexOfScalar(u8, trimmed, '=');
                const name = std.mem.trim(u8, trimmed[0 .. eq orelse trimmed.len], " \t");
                const value: ?[]const u8 = if (eq) |i| std.mem.trim(u8, std.mem.trim(u8, trimmed[i + 1 ..], " \t"), "\"") else null;
                if (std.ascii.eqlIgnoreCase(name, "no-store")) cc.no_store = true;
                if (std.ascii.eqlIgnoreCase(name, "no-cache")) cc.no_cache = true;
                if (std.ascii.eqlIgnoreCase(name, "private")) cc.private = true;
                if (std.ascii.eqlIgnoreCase(name, "public")) cc.public = true;
                if (std.ascii.eqlIgnoreCase(name, "must-revalidate")) cc.must_revalidate = true;
                if (std.ascii.eqlIgnoreCase(name, "proxy-revalidate")) cc.proxy_revalidate = true;
                if (std.ascii.eqlIgnoreCase(name, "immutable")) cc.immutable = true;
                if (std.ascii.eqlIgnoreCase(name, "max-age")) cc.max_age = seconds(value);
                if (std.ascii.eqlIgnoreCase(name, "s-maxage")) cc.s_maxage = seconds(value);
                if (std.ascii.eqlIgnoreCase(name, "min-fresh")) cc.min_fresh = seconds(value);
                if (std.ascii.eqlIgnoreCase(name, "max-stale")) cc.max_stale = if (value) |v| .{ .seconds = seconds(v) } else .any;
            }
        }
        return cc;
    }

    /// A directive's number of seconds, 0 when it isn't one.
    fn seconds(value: ?[]const u8) i64 {
        return std.fmt.parseInt(i64, value orelse return 0, 10) catch 0;
    }
};

/// The value of the first header called `name`.
fn get(headers: []const Header, name: []const u8) ?[]const u8 {
    for (headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
    }
    return null;
}

fn firstIndex(headers: []const Header, name: []const u8) ?usize {
    for (headers, 0..) |header, i| {
        if (std.ascii.eqlIgnoreCase(header.name, name)) return i;
    }
    return null;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn optionalEql(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return eql(a.?, b.?);
}

fn contains(list: []const u16, status: u16) bool {
    return std.mem.indexOfScalar(u16, list, status) != null;
}

fn containsName(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(item, name)) return true;
    }
    return false;
}

fn isWeak(etag: []const u8) bool {
    return std.mem.startsWith(u8, std.mem.trimStart(u8, etag, " \t"), "W/");
}

fn stripWeak(etag: []const u8) []const u8 {
    const trimmed = std.mem.trimStart(u8, etag, " \t");
    return if (std.mem.startsWith(u8, trimmed, "W/")) trimmed[2..] else trimmed;
}

const testing = std.testing;

const test_url = "https://example.com/a";
const t0: i64 = 1_700_000_000_000;

fn policy(response_headers: []const Header) CachePolicy {
    return .init(.{ .url = test_url }, 200, response_headers, t0);
}

test "only responses a shared cache may keep are storable" {
    try testing.expect(policy(&.{.{ .name = "cache-control", .value = "max-age=60" }}).isStorable());
    try testing.expect(!policy(&.{.{ .name = "cache-control", .value = "no-store" }}).isStorable());
    try testing.expect(!policy(&.{.{ .name = "Cache-Control", .value = "private, max-age=60" }}).isStorable());
    try testing.expect(!CachePolicy.init(.{ .url = test_url }, 500, &.{.{ .name = "cache-control", .value = "max-age=60" }}, t0).isStorable());
    try testing.expect(!CachePolicy.init(.{ .url = test_url, .method = "POST" }, 200, &.{}, t0).isStorable());

    // Authorized requests are only stored when the response explicitly allows it.
    const authorized: Request = .{ .url = test_url, .headers = &.{.{ .name = "authorization", .value = "x" }} };
    try testing.expect(!CachePolicy.init(authorized, 200, &.{.{ .name = "cache-control", .value = "max-age=60" }}, t0).isStorable());
    try testing.expect(CachePolicy.init(authorized, 200, &.{.{ .name = "cache-control", .value = "public, max-age=60" }}, t0).isStorable());
}

test "freshness comes from s-maxage, max-age, expires or last-modified" {
    try testing.expectEqual(@as(i64, 60_000), policy(&.{.{ .name = "cache-control", .value = "max-age=60" }}).timeToLive(t0));
    try testing.expectEqual(@as(i64, 10_000), policy(&.{.{ .name = "cache-control", .value = "max-age=60, s-maxage=10" }}).timeToLive(t0));
    try testing.expectEqual(@as(i64, 30_000), policy(&.{.{ .name = "cache-control", .value = "max-age=60" }}).timeToLive(t0 + 30_000));
    try testing.expectEqual(@as(i64, 50_000), policy(&.{ .{ .name = "cache-control", .value = "max-age=60" }, .{ .name = "age", .value = "10" } }).timeToLive(t0));
    try testing.expectEqual(@as(i64, 0), policy(&.{.{ .name = "cache-control", .value = "no-cache, max-age=60" }}).timeToLive(t0));
    try testing.expectEqual(@as(i64, 0), policy(&.{.{ .name = "pragma", .value = "no-cache" }}).timeToLive(t0));

    const date = "Sun, 06 Nov 1994 08:49:37 GMT";
    try testing.expectEqual(@as(i64, 3_600_000), policy(&.{
        .{ .name = "date", .value = date },
        .{ .name = "expires", .value = "Sun, 06 Nov 1994 09:49:37 GMT" },
    }).timeToLive(t0));
    try testing.expectEqual(@as(i64, 0), policy(&.{ .{ .name = "date", .value = date }, .{ .name = "expires", .value = "0" } }).timeToLive(t0));
    // A tenth of the time since it was last modified.
    try testing.expectEqual(@as(i64, 360_000), policy(&.{
        .{ .name = "date", .value = date },
        .{ .name = "last-modified", .value = "Sun, 06 Nov 1994 07:49:37 GMT" },
    }).timeToLive(t0));
}

test "cookies & vary star are never served to another client" {
    try testing.expectEqual(@as(i64, 0), policy(&.{ .{ .name = "cache-control", .value = "max-age=60" }, .{ .name = "set-cookie", .value = "a=b" } }).timeToLive(t0));
    try testing.expectEqual(@as(i64, 60_000), policy(&.{ .{ .name = "cache-control", .value = "public, max-age=60" }, .{ .name = "set-cookie", .value = "a=b" } }).timeToLive(t0));
    try testing.expectEqual(@as(i64, 0), policy(&.{ .{ .name = "cache-control", .value = "max-age=60" }, .{ .name = "vary", .value = "*" } }).timeToLive(t0));
}

test "fresh responses are served with their age & date" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = policy(&.{ .{ .name = "cache-control", .value = "max-age=60" }, .{ .name = "connection", .value = "close" }, .{ .name = "x-a", .value = "1" } });
    const before = try p.beforeRequest(arena.allocator(), .{ .url = test_url }, t0 + 5_000);
    const headers: Headers = try .fromSlice(arena.allocator(), before.fresh);
    try testing.expectEqualStrings("5", headers.get("age").?);
    try testing.expectEqualStrings("1", headers.get("x-a").?);
    try testing.expect(headers.get("date") != null);
    try testing.expect(headers.get("connection") == null);

    // Unless the request wants a fresher one.
    const no_cache: Request = .{ .url = test_url, .headers = &.{.{ .name = "cache-control", .value = "no-cache" }} };
    try testing.expect((try p.beforeRequest(arena.allocator(), no_cache, t0)) == .stale);
    try testing.expect((try p.beforeRequest(arena.allocator(), .{ .url = test_url }, t0 + 61_000)) == .stale);
}

test "stale responses are revalidated with their validators" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = policy(&.{
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "etag", .value = "\"v1\"" },
        .{ .name = "last-modified", .value = "Sun, 06 Nov 1994 07:49:37 GMT" },
    });
    const stale = (try p.beforeRequest(a, .{ .url = test_url }, t0)).stale;
    try testing.expect(stale.matches);
    try testing.expectEqualStrings("\"v1\"", stale.conditional.if_none_match.?);
    try testing.expectEqualStrings("Sun, 06 Nov 1994 07:49:37 GMT", stale.conditional.if_modified_since.?);

    // The request's own validators are kept.
    const own: Request = .{ .url = test_url, .headers = &.{.{ .name = "if-none-match", .value = "\"v0\"" }} };
    try testing.expectEqualStrings("\"v0\", \"v1\"", (try p.beforeRequest(a, own, t0)).stale.conditional.if_none_match.?);
}

test "vary must match" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const request: Request = .{ .url = test_url, .headers = &.{.{ .name = "accept", .value = "a" }} };
    const p: CachePolicy = .init(request, 200, &.{ .{ .name = "cache-control", .value = "max-age=60" }, .{ .name = "vary", .value = "Accept" } }, t0);
    try testing.expect((try p.beforeRequest(arena.allocator(), request, t0)) == .fresh);
    const other: Request = .{ .url = test_url, .headers = &.{.{ .name = "accept", .value = "b" }} };
    try testing.expect(!(try p.beforeRequest(arena.allocator(), other, t0)).stale.matches);
}

test "a 304 with the same validators updates the stored response" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = policy(&.{
        .{ .name = "cache-control", .value = "no-cache" },
        .{ .name = "etag", .value = "\"v1\"" },
        .{ .name = "content-length", .value = "6" },
        .{ .name = "x-a", .value = "old" },
    });
    const updated = (try p.afterResponse(a, .{ .url = test_url }, 304, &.{
        .{ .name = "etag", .value = "\"v1\"" },
        .{ .name = "x-a", .value = "new" },
        .{ .name = "content-length", .value = "0" },
    }, t0 + 1_000)).?;
    try testing.expectEqual(@as(u16, 200), updated.status);
    try testing.expectEqualStrings("new", get(updated.response_headers, "x-a").?);
    try testing.expectEqualStrings("6", get(updated.response_headers, "content-length").?);

    try testing.expect(try p.afterResponse(a, .{ .url = test_url }, 304, &.{.{ .name = "etag", .value = "\"v2\"" }}, t0) == null);
    try testing.expect(try p.afterResponse(a, .{ .url = test_url }, 200, &.{.{ .name = "etag", .value = "\"v1\"" }}, t0) == null);
    // Without validators it can't tell it's the same response.
    const by_date = policy(&.{.{ .name = "last-modified", .value = "Sun, 06 Nov 1994 07:49:37 GMT" }});
    try testing.expect(try by_date.afterResponse(a, .{ .url = test_url }, 304, &.{}, t0) == null);
}

test "policies round trip through json" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const p = policy(&.{.{ .name = "cache-control", .value = "max-age=60" }});
    const text = try std.json.Stringify.valueAlloc(arena.allocator(), p, .{});
    const parsed = try std.json.parseFromSliceLeaky(CachePolicy, arena.allocator(), text, .{});
    try testing.expectEqual(p.timeToLive(t0), parsed.timeToLive(t0));
    try testing.expectEqualStrings(test_url, parsed.url);
}
