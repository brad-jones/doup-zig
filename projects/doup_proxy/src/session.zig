//! A plugin's view of the network: where it may go, its secrets & whether it may use the cache. Every request it makes
//! goes through `Session.send`, whether it came from a WASM plugin or a container through the sidecar proxy.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const spec = @import("spec.zig");
const rules = @import("rules.zig");
const Ip = rules.Ip;
const headers_mod = @import("headers.zig");
const Headers = headers_mod.Headers;
const policy_mod = @import("policy.zig");
const Policy = policy_mod.Policy;
const Resolver = policy_mod.Resolver;
const secrets = @import("secrets.zig");
const cache_mod = @import("cache.zig");
const ResponseCache = cache_mod.ResponseCache;
const CacheWriter = cache_mod.CacheWriter;
const upstream_mod = @import("upstream.zig");
const Upstream = upstream_mod.Upstream;
const Target = upstream_mod.Target;
const Timeouts = upstream_mod.Timeouts;
const fetch_mod = @import("fetch.zig");
const oidc = @import("oidc.zig");
const dates = @import("dates.zig");

const log = std.log.scoped(.doup_proxy);

/// Called with every request a session's plugin made, once its response's headers are known. The entry's strings only
/// live until it returns.
pub const LogSink = struct {
    ptr: ?*anyopaque = null,
    logFn: *const fn (ptr: ?*anyopaque, entry: spec.LogEntry) void,

    pub fn log(self: LogSink, entry: spec.LogEntry) void {
        self.logFn(self.ptr, entry);
    }

    /// Logs every entry with `trace`, for no plugin in particular.
    pub const std_log: LogSink = .{ .logFn = struct {
        fn logFn(_: ?*anyopaque, entry: spec.LogEntry) void {
            trace("", entry);
        }
    }.logFn };
};

/// Logs `entry` with `std.log` (scope `doup_proxy`), `debug` when allowed, `warn` otherwise.
pub fn trace(plugin: []const u8, entry: spec.LogEntry) void {
    var status_buf: [8]u8 = undefined;
    const status = if (entry.status) |s| std.fmt.bufPrint(&status_buf, "{d}", .{s}) catch "" else "";
    var secrets_buf: [256]u8 = undefined;
    var secrets_writer: Io.Writer = .fixed(&secrets_buf);
    for (entry.secrets_used, 0..) |name, i| secrets_writer.print("{s}{s}", .{ if (i > 0) "," else "", name }) catch break;
    const fmt = "plugin={s} method={s} url={s} status={s} cache={t} duration_ms={d} secrets_used={s} reason={s}";
    const args = .{ plugin, entry.method, entry.url, status, entry.cache, entry.duration_ms, secrets_writer.buffered(), entry.reason orelse "" };
    switch (entry.decision) {
        .allowed => log.debug("request " ++ fmt, args),
        .denied => log.warn("request denied " ++ fmt, args),
        .@"error" => log.warn("request failed " ++ fmt, args),
    }
}

/// What a `Session` needs besides its `SessionSpec`, all borrowed. Whatever's `null` the session makes (& owns) a
/// default of: the OS's resolver behind a `CachingResolver`, an `Upstream` trusting Mozilla's roots, a `DirectFetch`
/// & `LogSink.std_log`.
pub const Options = struct {
    /// The shared response cache, `null` turns it off.
    cache: ?*ResponseCache = null,
    resolver: ?Resolver = null,
    upstream: ?*Upstream = null,
    /// Where ID tokens for OIDC secrets come from, `null` when there's nowhere.
    id_tokens: ?oidc.IdTokenSource = null,
    /// Sends the proxy's own requests, eg: to exchange OIDC tokens.
    fetch: ?fetch_mod.Fetch = null,
    log: ?LogSink = null,
};

/// Why `Session.create` failed, beyond its error. Never holds a secret.
pub const Diagnostic = struct {
    // SAFETY: only ever read through `message`, which covers what was written.
    buf: [512]u8 = undefined,
    message: []const u8 = "",

    fn set(self: *Diagnostic, comptime fmt: []const u8, args: anytype) void {
        self.message = std.fmt.bufPrint(&self.buf, fmt, args) catch &self.buf;
    }
};

pub const CreateError = error{
    /// A network rule (or a secret's host) is invalid.
    InvalidRule,
    /// A secret has no hosts, it would never be sent anywhere.
    NoHosts,
    /// A secret's placeholder isn't at least 16 of `A-Z a-z 0-9 _ -`.
    InvalidPlaceholder,
    OutOfMemory,
    /// The default upstream could not be made, see `Upstream.init`.
    UpstreamFailed,
};

/// A request for `Session.send`.
pub const Request = struct {
    method: std.http.Method,
    /// Origin-form, eg: `/a?b`.
    path: []const u8,
    /// Every header the plugin sent, hop-by-hop ones included.
    headers: Headers,
    body: upstream_mod.Body = .none,
};

/// What `Session.send` did with a request.
pub const Outcome = union(enum) {
    /// The response, to pass on to the plugin.
    response: Response,
    /// The request is not allowed, the plugin should get `status`, see `errorResponse`.
    denied: struct { status: std.http.Status, reason: []const u8 },
    /// Sending the request failed, the plugin should get a `502`, see `errorResponse`.
    failed: []const u8,
};

/// A response for the plugin, end to end headers only. `deinit` it once its body has been read (or not).
pub const Response = struct {
    status: u16,
    headers: Headers,
    body: *Io.Reader,
    source: Source,

    const Source = union(enum) {
        upstream: struct { response: upstream_mod.Response, tee: ?*Tee },
        cached: *Cached,
    };

    /// Why reading `body` failed.
    pub fn bodyError(self: *const Response) ?anyerror {
        return switch (self.source) {
            .upstream => |upstream| upstream.response.bodyError(),
            .cached => |cached| cached.reader.err,
        };
    }

    pub fn deinit(self: *Response) void {
        switch (self.source) {
            .upstream => |*upstream| {
                if (upstream.tee) |tee| tee.writer.abort();
                upstream.response.deinit();
            },
            .cached => |cached| cached.file.close(cached.io),
        }
    }
};

/// A cached response's body.
const Cached = struct {
    io: Io,
    file: Io.File,
    reader: Io.File.Reader,
};

/// Passes a body through, writing it to the cache on the way.
const Tee = struct {
    inner: *Io.Reader,
    writer: CacheWriter,
    interface: Io.Reader,

    fn stream(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *Tee = @alignCast(@fieldParentPtr("interface", r));
        const data = self.inner.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => {
                self.writer.finish();
                return error.EndOfStream;
            },
            error.ReadFailed => {
                self.writer.abort();
                return error.ReadFailed;
            },
        };
        const dest = limit.slice(try w.writableSliceGreedy(1));
        const n = @min(dest.len, data.len);
        @memcpy(dest[0..n], data[0..n]);
        self.writer.write(data[0..n]);
        self.inner.toss(n);
        w.advance(n);
        return n;
    }
};

/// A `text/plain` response from the proxy itself, see `errorResponse`.
pub const ErrorResponse = struct {
    status: std.http.Status,
    /// `content-type`, & `x-doup-reason` when the reason can be a header.
    headers: []const Header,
    body: []const u8,
};

/// What the plugin gets instead of a response when its request is denied or fails: `reason` in a `text/plain` body &
/// the `X-Doup-Reason` header.
pub fn errorResponse(arena: Allocator, status: std.http.Status, reason: []const u8) Allocator.Error!ErrorResponse {
    var headers: std.ArrayList(Header) = .empty;
    try headers.append(arena, .{ .name = "content-type", .value = "text/plain; charset=utf-8" });
    if (headers_mod.isValidValue(reason)) try headers.append(arena, .{ .name = "x-doup-reason", .value = reason });
    return .{ .status = status, .headers = headers.items, .body = try std.fmt.allocPrint(arena, "doup proxy: {s}\n", .{reason}) };
}

/// Where a secret's real value comes from.
const SecretSource = union(enum) {
    value: []const u8,
    oidc: *oidc.OidcToken,
};

/// One plugin's view of the network, see the module docs. Safe to use from many threads at once.
pub const Session = struct {
    gpa: Allocator,
    io: Io,
    /// Holds a copy of the spec & everything parsed from it.
    arena: std.heap.ArenaAllocator,
    id: []const u8,
    policy: Policy,
    secrets: []const secrets.Secret,
    sources: []const SecretSource,
    cache: ?*ResponseCache,
    resolver: Resolver,
    upstream: *Upstream,
    log: LogSink,
    /// Real values that have been resolved so far, with their placeholders, to scrub from responses. Owned by `gpa`.
    reals: std.ArrayList(secrets.Replacement) = .empty,
    reals_mutex: Io.Mutex = .init,

    /// Defaults made for `Options` left `null`.
    system_resolver: policy_mod.SystemResolver = .{},
    caching_resolver: ?policy_mod.CachingResolver = null,
    owned_upstream: ?*Upstream = null,
    // SAFETY: set by `create`, once `resolver` & `upstream` are.
    direct_fetch: fetch_mod.DirectFetch = undefined,

    /// Free it with `destroy`. `spec` is copied. On failure `diag`, when given, says why.
    pub fn create(gpa: Allocator, io: Io, session_spec: spec.SessionSpec, options: Options, diag: ?*Diagnostic) CreateError!*Session {
        var scratch: Diagnostic = .{};
        const d = diag orelse &scratch;
        const self = try gpa.create(Session);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            .id = "",
            .policy = .{},
            .secrets = &.{},
            .sources = &.{},
            .cache = if (session_spec.cache) options.cache else null,
            // SAFETY: both set below, from `options` or a default, before anything reads them.
            .resolver = undefined,
            // SAFETY: as above.
            .upstream = undefined,
            .log = options.log orelse LogSink.std_log,
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        // Rules borrow their text, so it's copied first.
        const copy = try copySpec(a, session_spec);
        self.id = copy.id;

        const secret_list = try a.alloc(secrets.Secret, copy.secrets.len);
        const sources = try a.alloc(SecretSource, copy.secrets.len);
        var trusted: std.ArrayList(rules.Rule) = .empty;
        for (copy.secrets, secret_list) |secret, *out| {
            if (secret.hosts.len == 0) {
                d.set("secret {s} has no hosts, it would never be sent anywhere", .{secret.name});
                return error.NoHosts;
            }
            if (!validPlaceholder(secret.placeholder)) {
                d.set("the placeholder of secret {s} must be at least 16 of `A-Z a-z 0-9 _ -`", .{secret.name});
                return error.InvalidPlaceholder;
            }
            out.* = .{ .name = secret.name, .placeholder = secret.placeholder, .hosts = try parseRules(a, secret.hosts, d) };
            // The bot config gives a secret's hosts, so they may be reached even on a private network, eg: GitHub
            // Enterprise.
            for (out.hosts) |rule| if (!rule.isWildcard()) try trusted.append(a, rule);
        }
        self.policy = .{
            .allow = try parseRules(a, copy.allow, d),
            .deny = try parseRules(a, copy.deny, d),
            .bot_allow = try parseRules(a, copy.bot_allow, d),
            .trusted = trusted.items,
        };

        if (options.resolver) |resolver| {
            self.resolver = resolver;
        } else {
            self.caching_resolver = .init(gpa, self.system_resolver.resolver(), policy_mod.dns_cache_ttl);
            self.resolver = self.caching_resolver.?.resolver();
        }
        errdefer if (self.caching_resolver) |*caching| caching.deinit();
        if (options.upstream) |upstream| {
            self.upstream = upstream;
        } else {
            self.owned_upstream = Upstream.init(gpa, io, &.{}) catch |err| {
                d.set("could not load the trusted root certificates: {t}", .{err});
                return if (err == error.OutOfMemory) error.OutOfMemory else error.UpstreamFailed;
            };
            self.upstream = self.owned_upstream.?;
        }
        errdefer if (self.owned_upstream) |upstream| upstream.deinit();
        self.direct_fetch = .{ .upstream = self.upstream, .resolver = self.resolver };
        const fetcher = options.fetch orelse self.direct_fetch.fetcher();

        var made: usize = 0;
        errdefer for (sources[0..made]) |source| if (source == .oidc) {
            source.oidc.deinit();
            gpa.destroy(source.oidc);
        };
        for (copy.secrets, sources) |secret, *source| {
            source.* = switch (secret.source) {
                .value => |value| .{ .value = value },
                .oidc => |credential| blk: {
                    const token = try gpa.create(oidc.OidcToken);
                    token.* = .init(gpa, credential, options.id_tokens, fetcher);
                    break :blk .{ .oidc = token };
                },
            };
            made += 1;
        }
        self.secrets = secret_list;
        self.sources = sources;
        return self;
    }

    pub fn destroy(self: *Session) void {
        for (self.sources) |source| if (source == .oidc) {
            source.oidc.deinit();
            self.gpa.destroy(source.oidc);
        };
        for (self.reals.items) |real| {
            std.crypto.secureZero(u8, @constCast(real.from));
            self.gpa.free(real.from);
        }
        self.reals.deinit(self.gpa);
        if (self.caching_resolver) |*caching| caching.deinit();
        if (self.owned_upstream) |upstream| upstream.deinit();
        self.arena.deinit();
        self.gpa.destroy(self);
    }

    /// Checks what can be checked before resolving `target`'s host, see `Policy.precheck`, returning why it's denied.
    /// A denial is logged.
    pub fn precheck(self: *Session, arena: Allocator, target: Target) Allocator.Error!?[]const u8 {
        const reason = try self.policy.precheck(arena, target.host, target.port) orelse return null;
        var denied = try self.entry(arena, "CONNECT", try target.url(arena, ""));
        denied.decision = .denied;
        denied.status = 403;
        denied.reason = reason;
        self.log.log(denied);
        return reason;
    }

    fn entry(self: *Session, arena: Allocator, method: []const u8, url: []const u8) Allocator.Error!spec.LogEntry {
        return .{
            .session_id = self.id,
            .request_id = try cache_mod.randomHex(arena, self.io, 8),
            .time = try dates.formatRfc3339(arena, dates.nowMs(self.io)),
            .method = method,
            .url = url,
        };
    }

    /// Sends `request` to `target`, if the session allows it. Placeholders in its headers are swapped for their
    /// secrets & secrets in the response's headers back for their placeholders. Every request is logged.
    ///
    /// Everything is allocated with `arena`, which must outlive the response.
    pub fn send(self: *Session, arena: Allocator, target: Target, request: Request, timeouts: Timeouts) (Allocator.Error || Io.Cancelable)!Outcome {
        const started = Io.Clock.awake.now(self.io);
        var log_entry = try self.entry(arena, @tagName(request.method), try target.url(arena, request.path));
        const outcome = try self.forward(arena, target, request, timeouts, &log_entry);
        const elapsed_ns: f64 = @floatFromInt(started.durationTo(Io.Clock.awake.now(self.io)).nanoseconds);
        log_entry.duration_ms = @round(elapsed_ns / 1000) / 1000;
        switch (outcome) {
            .response => |response| log_entry.status = response.status,
            .denied => |denied| {
                log_entry.decision = .denied;
                log_entry.status = @backingInt(denied.status);
                log_entry.reason = denied.reason;
            },
            .failed => |reason| {
                log_entry.decision = .@"error";
                log_entry.reason = reason;
            },
        }
        self.log.log(log_entry);
        return outcome;
    }

    fn forward(self: *Session, arena: Allocator, target: Target, request: Request, timeouts: Timeouts, log_entry: *spec.LogEntry) (Allocator.Error || Io.Cancelable)!Outcome {
        if (request.headers.contains("upgrade")) return deny(.not_implemented, "upgrading connections is not supported");
        // Only one Host may reach the upstream & it must be the one the request was checked against.
        if (request.headers.count("host") > 1) return deny(.bad_request, "more than one Host header");

        const ip = switch (try self.policy.resolve(self.io, arena, target.host, target.port, self.resolver)) {
            .ip => |ip| ip,
            .denied => |reason| return deny(.forbidden, reason),
        };
        const dest: rules.Destination = .{ .host = target.host, .port = target.port, .ip = ip };

        var headers = try request.headers.endToEnd(arena);
        try headers.put(arena, "host", try target.authority(arena));

        const used = try secrets.used(arena, headers, self.secrets);
        if (try secrets.checkHosts(arena, self.secrets, used, dest)) |reason| return deny(.forbidden, reason);
        // Over plain HTTP anyone on the way could read the secret, which only stays within a private network.
        if (used.len > 0 and target.scheme == .http and !rules.isNonPublicIp(ip)) {
            return deny(.forbidden, try std.fmt.allocPrint(arena, "secrets are only sent to {s} over https", .{try target.authority(arena)}));
        }
        const names = try arena.alloc([]const u8, used.len);
        for (used, names) |index, *name| name.* = self.secrets[index].name;
        log_entry.secrets_used = names;

        var upstream_headers = try headers.clone(arena);
        if (used.len > 0) {
            const replacements = try arena.alloc(secrets.Replacement, used.len);
            for (used, replacements) |index, *replacement| {
                const secret = self.secrets[index];
                const value = switch (self.sources[index]) {
                    .value => |value| value,
                    .oidc => |token| blk: {
                        var diag: oidc.Diagnostic = .{};
                        break :blk token.get(self.io, arena, &diag) catch |err| switch (err) {
                            error.OidcFailed => return .{ .failed = try std.fmt.allocPrint(arena, "could not resolve secret {s}: {s}", .{ secret.name, diag.message }) },
                            else => |e| return e,
                        };
                    },
                };
                try self.remember(value, secret.placeholder);
                replacement.* = .{ .from = secret.placeholder, .to = value };
            }
            var invalid_header: []const u8 = "";
            secrets.inject(arena, &upstream_headers, replacements, &invalid_header) catch |err| switch (err) {
                error.InvalidHeader => return .{ .failed = try std.fmt.allocPrint(arena, "the value of a secret can't be used in the '{s}' header, it holds characters a header can't", .{invalid_header}) },
                error.OutOfMemory => |e| return e,
            };
        }

        // What the plugin asked for, for when a revalidation's answer can't be used, see below.
        const plugin_headers = try upstream_headers.clone(arena);

        // The cache only ever sees the placeholders. Secrets may be in any header, so a request carrying one is
        // treated as authorized by the shared cache rules.
        var cache_request: ?@import("cache_policy.zig").Request = null;
        var stale: ?cache_mod.Stale = null;
        if (self.cache) |store| if (request.method == .GET) {
            var cache_headers = try headers.clone(arena);
            if (used.len > 0 and !cache_headers.contains("authorization")) try cache_headers.append(arena, "authorization", "doup-secret");
            cache_request = .{ .url = try target.url(arena, request.path), .headers = cache_headers.items() };
            log_entry.cache = .miss;
            if (try store.lookup(arena, cache_request.?)) |found| switch (found) {
                .fresh => |cached| {
                    log_entry.cache = .hit;
                    return .{ .response = try self.cachedResponse(arena, cached) };
                },
                .stale => |found_stale| {
                    upstream_headers.remove("if-none-match");
                    upstream_headers.remove("if-modified-since");
                    if (found_stale.conditional.if_none_match) |value| try upstream_headers.append(arena, "if-none-match", value);
                    if (found_stale.conditional.if_modified_since) |value| try upstream_headers.append(arena, "if-modified-since", value);
                    stale = found_stale;
                },
            };
        };

        var response = switch (try self.sendUpstream(arena, target, ip, request.method, request.path, upstream_headers, request.body, timeouts)) {
            .response => |response| response,
            .failed => |reason| return .{ .failed = reason },
        };
        if (stale) |found| if (response.status == 304) {
            const store = self.cache.?;
            response.deinit();
            if (try store.revalidated(arena, found, cache_request.?, 304, response.headers.items())) |cached| {
                log_entry.cache = .revalidated;
                return .{ .response = try self.cachedResponse(arena, cached) };
            }
            // The 304 answers the cache's validators, not the plugin's request, & the cached response is gone or can't
            // be used (the cache forgot it), so ask again as the plugin did. Only GETs are cached, so there's no body
            // to resend.
            response = switch (try self.sendUpstream(arena, target, ip, request.method, request.path, plugin_headers, .none, timeouts)) {
                .response => |again| again,
                .failed => |reason| return .{ .failed = reason },
            };
        };

        const writer = if (cache_request) |cached_request| try self.cache.?.store(arena, cached_request, response.status, response.headers.items()) else null;
        const tee: ?*Tee = if (writer) |w| blk: {
            const tee = try arena.create(Tee);
            tee.* = .{
                .inner = response.body,
                .writer = w,
                .interface = .{ .vtable = &.{ .stream = Tee.stream }, .buffer = try arena.alloc(u8, 4096), .seek = 0, .end = 0 },
            };
            break :blk tee;
        } else null;
        return .{ .response = .{
            .status = response.status,
            .headers = response.headers,
            .body = if (tee) |t| &t.interface else response.body,
            .source = .{ .upstream = .{ .response = response, .tee = tee } },
        } };
    }

    const Sent = union(enum) { response: upstream_mod.Response, failed: []const u8 };

    /// Sends a request upstream, returning the response with end to end headers only, real secrets swapped back for
    /// their placeholders.
    fn sendUpstream(self: *Session, arena: Allocator, target: Target, ip: Ip, method: std.http.Method, path: []const u8, headers: Headers, body: upstream_mod.Body, timeouts: Timeouts) (Allocator.Error || Io.Cancelable)!Sent {
        var failure: upstream_mod.Failure = .{};
        var response = self.upstream.send(arena, target, ip, .{ .method = method, .path = path, .headers = headers.items(), .body = body }, timeouts, &failure) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return .{ .failed = try failure.describe(arena, e) },
        };
        response.headers = try response.headers.endToEnd(arena);
        const reals = try self.snapshotReals(arena);
        try secrets.scrub(arena, &response.headers, reals);
        return .{ .response = response };
    }

    fn cachedResponse(self: *Session, arena: Allocator, cached: cache_mod.Cached) Allocator.Error!Response {
        const body = try arena.create(Cached);
        body.* = .{ .io = self.io, .file = cached.body, .reader = cached.body.readerStreaming(self.io, try arena.alloc(u8, 16 * 1024)) };
        return .{ .status = cached.status, .headers = try .fromSlice(arena, cached.headers), .body = &body.reader.interface, .source = .{ .cached = body } };
    }

    fn remember(self: *Session, real: []const u8, placeholder: []const u8) Allocator.Error!void {
        self.reals_mutex.lockUncancelable(self.io);
        defer self.reals_mutex.unlock(self.io);
        for (self.reals.items) |known| {
            if (std.mem.eql(u8, known.from, real)) return;
        }
        const owned = try self.gpa.dupe(u8, real);
        errdefer self.gpa.free(owned);
        // The placeholder lives in the session's arena.
        try self.reals.append(self.gpa, .{ .from = owned, .to = placeholder });
    }

    fn snapshotReals(self: *Session, arena: Allocator) Allocator.Error![]const secrets.Replacement {
        self.reals_mutex.lockUncancelable(self.io);
        defer self.reals_mutex.unlock(self.io);
        const snapshot = try arena.alloc(secrets.Replacement, self.reals.items.len);
        for (self.reals.items, snapshot) |real, *copy| copy.* = .{ .from = try arena.dupe(u8, real.from), .to = real.to };
        return snapshot;
    }
};

fn deny(status: std.http.Status, reason: []const u8) Outcome {
    return .{ .denied = .{ .status = status, .reason = reason } };
}

fn validPlaceholder(placeholder: []const u8) bool {
    if (placeholder.len < 16) return false;
    for (placeholder) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return false;
    }
    return true;
}

fn parseRules(arena: Allocator, entries: []const []const u8, diag: *Diagnostic) CreateError![]const rules.Rule {
    var parse_diag: rules.ParseDiagnostic = .{};
    return rules.parseAll(arena, entries, &parse_diag) catch |err| switch (err) {
        error.InvalidRule => {
            diag.set("invalid network rule \"{s}\": {s}", .{ parse_diag.entry, parse_diag.reason });
            return error.InvalidRule;
        },
        error.OutOfMemory => |e| return e,
    };
}

/// A deep copy of `session_spec`.
fn copySpec(arena: Allocator, session_spec: spec.SessionSpec) Allocator.Error!spec.SessionSpec {
    const text = try std.json.Stringify.valueAlloc(arena, session_spec, .{});
    return std.json.parseFromSliceLeaky(spec.SessionSpec, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // It was just written from a valid spec.
        else => unreachable,
    };
}

const testing = std.testing;

const test_placeholder = "doup_0123456789abcdef0123456789abcdef01234567";

/// Collects every log entry's decision & reason.
const TestLog = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    entries: std.ArrayList(spec.LogEntry) = .empty,

    fn sink(self: *TestLog) LogSink {
        return .{ .ptr = self, .logFn = logFn };
    }

    fn logFn(ptr: ?*anyopaque, entry: spec.LogEntry) void {
        const self: *TestLog = @ptrCast(@alignCast(ptr.?));
        const a = self.arena.allocator();
        var copy = entry;
        copy.reason = if (entry.reason) |reason| a.dupe(u8, reason) catch @panic("out of memory") else null;
        copy.url = a.dupe(u8, entry.url) catch @panic("out of memory");
        self.entries.append(a, copy) catch @panic("out of memory");
    }

    fn deinit(self: *TestLog) void {
        self.arena.deinit();
    }
};

/// Resolves every host to one address.
const OneAddress = struct {
    ip: []const u8,

    fn resolver(self: *OneAddress) Resolver {
        return .{ .ptr = self, .resolveFn = resolve };
    }

    fn resolve(ptr: *anyopaque, _: Io, allocator: Allocator, _: []const u8) policy_mod.ResolveError![]Ip {
        const self: *OneAddress = @ptrCast(@alignCast(ptr));
        const ips = try allocator.alloc(Ip, 1);
        ips[0] = Ip.parse(self.ip).?;
        return ips;
    }
};

test "invalid specs say why" {
    var diag: Diagnostic = .{};
    try testing.expectError(error.InvalidRule, Session.create(testing.allocator, testing.io, .{ .id = "s", .allow = &.{"a b"} }, .{}, &diag));
    try testing.expectEqualStrings("invalid network rule \"a b\": is not a host, IP address or CIDR range", diag.message);
    try testing.expectError(error.NoHosts, Session.create(testing.allocator, testing.io, .{ .id = "s", .secrets = &.{
        .{ .name = "t", .placeholder = test_placeholder, .hosts = &.{}, .source = .{ .value = "v" } },
    } }, .{}, &diag));
    try testing.expectEqualStrings("secret t has no hosts, it would never be sent anywhere", diag.message);
    try testing.expectError(error.InvalidPlaceholder, Session.create(testing.allocator, testing.io, .{ .id = "s", .secrets = &.{
        .{ .name = "t", .placeholder = "doup_short", .hosts = &.{"a.com"}, .source = .{ .value = "v" } },
    } }, .{}, &diag));
}

test "secrets never cross the internet in plain text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var logs: TestLog = .{};
    defer logs.deinit();
    var public: OneAddress = .{ .ip = "93.184.216.34" };
    const session: *Session = try .create(testing.allocator, testing.io, .{ .id = "s", .secrets = &.{
        .{ .name = "token", .placeholder = test_placeholder, .hosts = &.{"example.com"}, .source = .{ .value = "hunter2-real" } },
    } }, .{ .resolver = public.resolver(), .log = logs.sink() }, null);
    defer session.destroy();
    const outcome = try session.send(a, try .init(a, .http, "example.com", 80), .{
        .method = .GET,
        .path = "/",
        .headers = try .fromSlice(a, &.{.{ .name = "authorization", .value = "Bearer " ++ test_placeholder }}),
    }, .{});
    try testing.expectEqualStrings("secrets are only sent to example.com over https", outcome.denied.reason);
    try testing.expectEqual(spec.Decision.denied, logs.entries.items[0].decision);
    try testing.expectEqualStrings("http://example.com/", logs.entries.items[0].url);
}

test "upgrades & smuggled hosts are refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var public: OneAddress = .{ .ip = "93.184.216.34" };
    var logs: TestLog = .{};
    defer logs.deinit();
    const session: *Session = try .create(testing.allocator, testing.io, .{ .id = "s" }, .{ .resolver = public.resolver(), .log = logs.sink() }, null);
    defer session.destroy();
    const target: Target = try .init(a, .https, "example.com", 443);
    const upgrade = try session.send(a, target, .{ .method = .GET, .path = "/", .headers = try .fromSlice(a, &.{.{ .name = "upgrade", .value = "websocket" }}) }, .{});
    try testing.expectEqual(std.http.Status.not_implemented, upgrade.denied.status);
    const hosts = try session.send(a, target, .{ .method = .GET, .path = "/", .headers = try .fromSlice(a, &.{ .{ .name = "host", .value = "a" }, .{ .name = "Host", .value = "b" } }) }, .{});
    try testing.expectEqual(std.http.Status.bad_request, hosts.denied.status);
}

test "prechecks log what they deny" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var logs: TestLog = .{};
    defer logs.deinit();
    const session: *Session = try .create(testing.allocator, testing.io, .{ .id = "s", .deny = &.{"evil.com"} }, .{ .log = logs.sink() }, null);
    defer session.destroy();
    try testing.expect(try session.precheck(a, try .init(a, .https, "example.com", 443)) == null);
    try testing.expectEqual(@as(usize, 0), logs.entries.items.len);
    try testing.expectEqualStrings("evil.com:443 is denied by \"evil.com\"", (try session.precheck(a, try .init(a, .https, "Evil.com", 443))).?);
    try testing.expectEqualStrings("CONNECT", logs.entries.items[0].method);
    try testing.expectEqual(@as(?u16, 403), logs.entries.items[0].status);
}

test "error responses explain themselves" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const response = try errorResponse(arena.allocator(), .forbidden, "no");
    try testing.expectEqualStrings("doup proxy: no\n", response.body);
    try testing.expectEqualStrings("no", response.headers[1].value);
    try testing.expectEqual(@as(usize, 1), (try errorResponse(arena.allocator(), .bad_gateway, "a\nb")).headers.len);
}
