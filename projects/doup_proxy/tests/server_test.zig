//! Drives the MITM proxy server end to end: a client talks to it through `HTTP_PROXY` & `CONNECT`, it talks to a local
//! upstream that echoes back what it received. A port of the Rust crate's `tests/server.rs`.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;
const support = @import("support/http.zig");

const placeholder = "doup_0123456789abcdef0123456789abcdef01234567";
const secret = "ghp_real_secret";
const bearer = "Bearer " ++ placeholder;

/// Resolves only `localhost`, to 127.0.0.1.
const Localhost = struct {
    fn resolver(self: *Localhost) doup_proxy.policy.Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(_: *anyopaque, _: Io, allocator: Allocator, host: []const u8) doup_proxy.policy.ResolveError![]doup_proxy.rules.Ip {
        if (!std.mem.eql(u8, host, "localhost")) return error.UnknownHostName;
        const ips = try allocator.alloc(doup_proxy.rules.Ip, 1);
        ips[0] = doup_proxy.rules.Ip.parse("127.0.0.1").?;
        return ips;
    }
};

/// Every request the proxy logged, from any thread.
const Logs = struct {
    io: Io,
    mutex: Io.Mutex = .init,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    entries: std.ArrayList(spec.LogEntry) = .empty,

    fn sink(self: *Logs) doup_proxy.session.LogSink {
        return .{ .ptr = self, .logFn = logFn };
    }

    fn logFn(ptr: ?*anyopaque, entry: spec.LogEntry) void {
        const self: *Logs = @ptrCast(@alignCast(ptr.?));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const a = self.arena.allocator();
        // A deep copy, through JSON.
        const text = std.json.Stringify.valueAlloc(a, entry, .{}) catch return;
        const copy = std.json.parseFromSliceLeaky(spec.LogEntry, a, text, .{ .allocate = .alloc_always }) catch return;
        self.entries.append(a, copy) catch return;
    }

    fn snapshot(self: *Logs, arena: Allocator) ![]const spec.LogEntry {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return arena.dupe(spec.LogEntry, self.entries.items);
    }
};

/// The proxy server, on 127.0.0.1, with a session for `session_spec`.
const Proxy = struct {
    io: Io,
    ca: *doup_proxy.CertAuthority,
    upstream: *doup_proxy.Upstream,
    session: *doup_proxy.Session,
    server: doup_proxy.Server,
    listener: net.Server,
    group: Io.Group = .init,
    logs: Logs,
    localhost: Localhost = .{},

    /// Trusts `upstream_ca` (PEM) besides Mozilla's roots. Stop it with `stop`.
    fn start(session_spec: spec.SessionSpec, upstream_ca: ?[]const u8, cache: ?*doup_proxy.ResponseCache) !*Proxy {
        const io = testing.io;
        const self = try testing.allocator.create(Proxy);
        errdefer testing.allocator.destroy(self);
        self.* = .{
            .io = io,
            .ca = try .init(testing.allocator, io),
            .upstream = try .init(testing.allocator, io, if (upstream_ca) |pem| &.{pem} else &.{}),
            // SAFETY: the rest is set just below, before the proxy is used.
            .session = undefined,
            // SAFETY: as above.
            .server = undefined,
            // SAFETY: as above.
            .listener = undefined,
            .logs = .{ .io = io },
        };
        self.session = try .create(testing.allocator, io, session_spec, .{
            .cache = cache,
            .resolver = self.localhost.resolver(),
            .upstream = self.upstream,
            .log = self.logs.sink(),
        }, null);
        self.server = .{ .gpa = testing.allocator, .io = io, .session = self.session, .ca = self.ca };
        var address: net.IpAddress = try .parse("127.0.0.1", 0);
        self.listener = try address.listen(io, .{ .reuse_address = true });
        try self.group.concurrent(io, serve, .{self});
        return self;
    }

    fn serve(self: *Proxy) Io.Cancelable!void {
        self.server.serve(&self.listener) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => std.debug.panic("the proxy stopped serving: {t}", .{err}),
        };
    }

    fn stop(self: *Proxy) void {
        self.group.cancel(self.io);
        self.listener.deinit(self.io);
        self.session.destroy();
        self.upstream.deinit();
        self.ca.deinit();
        self.logs.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn client(self: *Proxy, arena: Allocator) !*support.Client {
        return .open(self.io, arena, self.listener.socket.address);
    }

    /// A plain HTTP request through the proxy, in absolute-form.
    fn httpGet(self: *Proxy, arena: Allocator, url: []const u8, auth: []const u8) !support.Response {
        const c = try self.client(arena);
        defer c.close();
        const host = (try doup_proxy.upstream.Target.fromUrl(arena, url)).?;
        return c.request("GET", url, &.{
            .{ .name = "host", .value = try host.authority(arena) },
            .{ .name = "authorization", .value = auth },
            .{ .name = "connection", .value = "close" },
        });
    }

    /// An HTTPS request through a `CONNECT` tunnel to `authority`, trusting the proxy's CA.
    fn httpsGet(self: *Proxy, arena: Allocator, authority: []const u8, path: []const u8, host: []const u8) !support.Response {
        const c = try self.client(arena);
        defer c.close();
        const connected = try c.connect(authority);
        try testing.expectEqual(@as(u16, 200), connected.status);
        _ = try c.tunnel("localhost", self.ca.certPem(), &.{});
        return c.request("GET", path, &.{
            .{ .name = "host", .value = host },
            .{ .name = "authorization", .value = bearer },
            .{ .name = "connection", .value = "close" },
        });
    }
};

/// An upstream CA & the leaf for `localhost` the HTTPS upstream serves.
const UpstreamTls = struct {
    ca: *doup_proxy.CertAuthority,
    leaf: *doup_proxy.CertAuthority.Leaf,

    fn init() !UpstreamTls {
        const ca: *doup_proxy.CertAuthority = try .init(testing.allocator, testing.io);
        return .{ .ca = ca, .leaf = try ca.acquire("localhost") };
    }

    fn deinit(self: *UpstreamTls) void {
        self.ca.release(self.leaf);
        self.ca.deinit();
    }
};

fn testSpec(allow: []const []const u8, deny: []const []const u8, cache: bool) spec.SessionSpec {
    return .{
        .id = "test",
        .allow = allow,
        .deny = deny,
        .cache = cache,
        .secrets = &.{.{ .name = "token", .placeholder = placeholder, .hosts = &.{"localhost"}, .source = .{ .value = secret } }},
    };
}

test "plain http gets its secrets injected and scrubbed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, false), null, null);
    defer proxy.stop();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/echo", .{upstream.port()});

    const response = try proxy.httpGet(a, url, bearer);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "auth=Bearer {s};host=localhost:{d}", .{ secret, upstream.port() }), response.body);
    // The echoed secret is swapped back before the plugin sees it.
    try testing.expectEqualStrings(bearer, response.headers.get("x-echo").?);

    const logs = try proxy.logs.snapshot(a);
    try testing.expectEqual(spec.Decision.allowed, logs[0].decision);
    try testing.expectEqualStrings("token", logs[0].secrets_used[0]);
    try testing.expectEqualStrings(url, logs[0].url);
}

test "secrets are never sent to other hosts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"127.0.0.1"}, &.{}, false), null, null);
    defer proxy.stop();
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/echo", .{upstream.port()});

    const denied = try proxy.httpGet(a, url, bearer);
    try testing.expectEqual(@as(u16, 403), denied.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "secret token may not be sent to 127.0.0.1:{d}", .{upstream.port()}), denied.headers.get("x-doup-reason").?);
    try testing.expectEqual(@as(u32, 0), upstream.hitCount());

    // Without the placeholder it's fine.
    const allowed = try proxy.httpGet(a, url, "Bearer other");
    try testing.expectEqual(@as(u16, 200), allowed.status);
    try testing.expect(std.mem.startsWith(u8, allowed.body, "auth=Bearer other;"));
}

test "non public and denied destinations are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/", .{upstream.port()});

    // Loopback isn't public, so an open allow list doesn't let a plugin reach it. (The hosts of a secret could.)
    const open: *Proxy = try .start(.{ .id = "test" }, null, null);
    defer open.stop();
    const refused = try open.httpGet(a, url, "x");
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expect(std.mem.indexOf(u8, refused.headers.get("x-doup-reason").?, "not a public address") != null);

    const denied: *Proxy = try .start(testSpec(&.{"localhost"}, &.{"localhost"}, false), null, null);
    defer denied.stop();
    try testing.expectEqual(@as(u16, 403), (try denied.httpGet(a, url, "x")).status);
    // A CONNECT is refused before any TLS, & logged.
    const c = try denied.client(a);
    defer c.close();
    try testing.expectEqual(@as(u16, 403), (try c.connect(try std.fmt.allocPrint(a, "localhost:{d}", .{upstream.port()}))).status);
    var connect_denied = false;
    for (try denied.logs.snapshot(a)) |entry| {
        if (std.mem.eql(u8, entry.method, "CONNECT") and entry.decision == .denied) connect_denied = true;
    }
    try testing.expect(connect_denied);
    try testing.expectEqual(@as(u32, 0), upstream.hitCount());
}

test "the bots allow list limits what a plugins allow list permits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/", .{upstream.port()});

    var limited_spec = testSpec(&.{"localhost"}, &.{}, false);
    limited_spec.bot_allow = &.{"example.com"};
    const limited: *Proxy = try .start(limited_spec, null, null);
    defer limited.stop();
    const refused = try limited.httpGet(a, url, "x");
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expect(std.mem.indexOf(u8, refused.headers.get("x-doup-reason").?, "bot's allow list") != null);
    try testing.expectEqual(@as(u32, 0), upstream.hitCount());

    var allowed_spec = testSpec(&.{"localhost"}, &.{}, false);
    allowed_spec.bot_allow = &.{"localhost"};
    const allowed: *Proxy = try .start(allowed_spec, null, null);
    defer allowed.stop();
    try testing.expectEqual(@as(u16, 200), (try allowed.httpGet(a, url, "x")).status);
    try testing.expectEqual(@as(u32, 1), upstream.hitCount());
}

test "https is intercepted" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var upstream_tls: UpstreamTls = try .init();
    defer upstream_tls.deinit();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, &upstream_tls.leaf.identity);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, false), upstream_tls.ca.certPem(), null);
    defer proxy.stop();
    const authority = try std.fmt.allocPrint(a, "localhost:{d}", .{upstream.port()});

    const response = try proxy.httpsGet(a, authority, "/echo", authority);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "auth=Bearer {s};host={s}", .{ secret, authority }), response.body);
    try testing.expectEqualStrings(bearer, response.headers.get("x-echo").?);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "https://{s}/echo", .{authority}), (try proxy.logs.snapshot(a))[0].url);

    // A request within the tunnel can't claim to be for another host.
    try testing.expectEqual(@as(u16, 421), (try proxy.httpsGet(a, authority, "/echo", "evil.com")).status);
}

test "clients offering http/2 are answered with http/1.1" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var upstream_tls: UpstreamTls = try .init();
    defer upstream_tls.deinit();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, &upstream_tls.leaf.identity);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, false), upstream_tls.ca.certPem(), null);
    defer proxy.stop();
    const authority = try std.fmt.allocPrint(a, "localhost:{d}", .{upstream.port()});

    const c = try proxy.client(a);
    defer c.close();
    try testing.expectEqual(@as(u16, 200), (try c.connect(authority)).status);
    try testing.expectEqualStrings("http/1.1", (try c.tunnel("localhost", proxy.ca.certPem(), &.{ "h2", "http/1.1" })).?);
    // Several requests on the one tunnel.
    for (0..3) |_| {
        const response = try c.request("GET", "/echo", &.{ .{ .name = "host", .value = authority }, .{ .name = "authorization", .value = bearer } });
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "auth=Bearer {s};host={s}", .{ secret, authority }), response.body);
    }
}

test "connections to the upstream are reused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer plain.stop(testing.allocator);
    const plain_proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, false), null, null);
    defer plain_proxy.stop();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/echo", .{plain.port()});
    // The connection is back in the pool by the time the plugin has the whole response.
    for (0..3) |_| try testing.expectEqual(@as(u16, 200), (try plain_proxy.httpGet(a, url, "x")).status);
    try testing.expectEqual(@as(u32, 3), plain.hitCount());
    try testing.expectEqual(@as(u32, 1), plain.connectionCount());

    // Every tunnel shares the upstream connections too.
    var upstream_tls: UpstreamTls = try .init();
    defer upstream_tls.deinit();
    const secure: *support.Echo = try .start(testing.allocator, testing.io, &upstream_tls.leaf.identity);
    defer secure.stop(testing.allocator);
    const secure_proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, false), upstream_tls.ca.certPem(), null);
    defer secure_proxy.stop();
    const authority = try std.fmt.allocPrint(a, "localhost:{d}", .{secure.port()});
    for (0..3) |_| try testing.expectEqual(@as(u16, 200), (try secure_proxy.httpsGet(a, authority, "/echo", authority)).status);
    try testing.expectEqual(@as(u32, 3), secure.hitCount());
    try testing.expectEqual(@as(u32, 1), secure.connectionCount());
}

/// A response cache in a temp dir.
const TempCache = struct {
    tmp: testing.TmpDir,
    cache: *doup_proxy.ResponseCache,

    fn init() !TempCache {
        var tmp = testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        return .{ .tmp = tmp, .cache = try .open(testing.allocator, testing.io, tmp.dir, "cache", .{}) };
    }

    fn deinit(self: *TempCache) void {
        self.cache.close();
        self.tmp.cleanup();
    }
};

test "responses are cached" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache: TempCache = try .init();
    defer cache.deinit();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, true), null, cache.cache);
    defer proxy.stop();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/cached", .{upstream.port()});

    const first = try proxy.httpGet(a, url, bearer);
    const second = try proxy.httpGet(a, url, bearer);
    try testing.expectEqualStrings(first.body, second.body);
    try testing.expectEqual(@as(u32, 1), upstream.hitCount());
    const logs = try proxy.logs.snapshot(a);
    try testing.expectEqual(spec.CacheStatus.miss, logs[0].cache);
    try testing.expectEqual(spec.CacheStatus.hit, logs[1].cache);

    // The cache only ever holds placeholders.
    var entries = try cache.tmp.dir.openDir(testing.io, "cache/entries", .{ .iterate = true });
    defer entries.close(testing.io);
    var it = entries.iterate();
    var count: usize = 0;
    while (try it.next(testing.io)) |file| {
        const text = try entries.readFileAlloc(testing.io, file.name, a, .unlimited);
        try testing.expect(std.mem.indexOf(u8, text, secret) == null);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 1), count);
}

test "a revalidation the cache cant use is retried as the plugin asked" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var cache: TempCache = try .init();
    defer cache.deinit();
    const upstream: *support.Echo = try .start(testing.allocator, testing.io, null);
    defer upstream.stop(testing.allocator);
    const proxy: *Proxy = try .start(testSpec(&.{"localhost"}, &.{}, true), null, cache.cache);
    defer proxy.stop();
    const url = try std.fmt.allocPrint(a, "http://localhost:{d}/revalidate", .{upstream.port()});

    const first = try proxy.httpGet(a, url, "x");
    const second = try proxy.httpGet(a, url, "x");
    try testing.expectEqual(@as(u16, 200), first.status);
    try testing.expectEqual(@as(u16, 200), second.status);
    try testing.expectEqualStrings(first.body, second.body);
    // The first, then the revalidation & the retry of the second.
    try testing.expectEqual(@as(u32, 3), upstream.hitCount());
}

/// Mints every OIDC token as `minted-token`, recording what it was asked.
const FakeOidc = struct {
    exchanges: std.atomic.Value(u32) = .init(0),

    fn idTokens(self: *FakeOidc) doup_proxy.oidc.IdTokenSource {
        return .{ .ptr = self, .idTokenFn = idToken };
    }

    fn idToken(_: *anyopaque, _: Io, _: Allocator, _: []const u8, _: *doup_proxy.oidc.Diagnostic) doup_proxy.oidc.Error![]const u8 {
        return "id-token";
    }

    fn fetcher(self: *FakeOidc) doup_proxy.fetch.Fetch {
        return .{ .ptr = self, .fetchFn = fetch };
    }

    fn fetch(ptr: *anyopaque, _: Io, arena: Allocator, request: doup_proxy.fetch.Request) doup_proxy.fetch.Error!doup_proxy.fetch.Response {
        const self: *FakeOidc = @ptrCast(@alignCast(ptr));
        _ = self.exchanges.fetchAdd(1, .seq_cst);
        std.debug.assert(std.mem.indexOf(u8, request.body, "client_assertion=id-token") != null);
        return .{ .status = 200, .body = try arena.dupe(u8, "{\"access_token\":\"minted-token\",\"expires_in\":3600}") };
    }
};

test "oidc secrets are minted on first use & reused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    const upstream: *support.Echo = try .start(testing.allocator, io, null);
    defer upstream.stop(testing.allocator);
    var fake: FakeOidc = .{};
    var localhost: Localhost = .{};
    const session: *doup_proxy.Session = try .create(testing.allocator, io, .{
        .id = "oidc",
        .allow = &.{"localhost"},
        .secrets = &.{.{ .name = "azure", .placeholder = placeholder, .hosts = &.{"localhost"}, .source = .{ .oidc = .{ .azure = .{ .tenant_id = "t", .client_id = "c" } } } }},
    }, .{ .resolver = localhost.resolver(), .id_tokens = fake.idTokens(), .fetch = fake.fetcher() }, null);
    defer session.destroy();

    const target: doup_proxy.upstream.Target = try .init(a, .http, "localhost", upstream.port());
    for (0..2) |_| {
        const outcome = try session.send(a, target, .{
            .method = .GET,
            .path = "/echo",
            .headers = try .fromSlice(a, &.{.{ .name = "authorization", .value = bearer }}),
        }, .{});
        var response = outcome.response;
        defer response.deinit();
        const body = try response.body.allocRemaining(a, .unlimited);
        try testing.expect(std.mem.startsWith(u8, body, "auth=Bearer minted-token;"));
        try testing.expectEqualStrings(bearer, response.headers.get("x-echo").?);
    }
    try testing.expectEqual(@as(u32, 1), fake.exchanges.load(.seq_cst));
}
