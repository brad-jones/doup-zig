//! How plugins reach the network: through doup's proxy (see `doup_proxy`), unless the bot config disables it.
//!
//! - A plugin's own `wasi:http` requests go through an in process `doup_proxy.Session`, see `http`.
//! - The containers it runs reach the network only through a sidecar proxy, run beside each of them on a network of
//!   their own, see `sidecar` & `container_runner`.
//!
//! Both get the same `doup_proxy.spec.SessionSpec`, so the plugin sees the same placeholders, rules & cache either way.
//! The secrets a plugin's config references are only ever known to the proxy. With the proxy disabled
//! (`NetworkAccess.direct`) there's neither: requests & containers reach the network directly & plugins have the real
//! secrets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_config = @import("doup_config");
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;
const errors = @import("errors.zig");
const HttpPolicy = @import("http.zig").HttpPolicy;
const container_runner = @import("container_runner.zig");
const ContainerNetwork = container_runner.ContainerNetwork;
const Sidecar = container_runner.Sidecar;

const log = std.log.scoped(.doup_plugin_host);

/// The proxy's image, matching this version of doup.
pub const default_proxy_image = doup_proxy.image_repository ++ ":" ++ doup_proxy.version;

/// What every plugin's proxy shares: the upstream connections, DNS, the sidecar's image, the response cache & where
/// OIDC ID tokens come from. Make one for the whole run & `destroy` it after every `PluginNetwork`. Safe to use from many
/// threads at once.
pub const ProxySettings = struct {
    gpa: Allocator,
    io: Io,
    arena: std.heap.ArenaAllocator,
    image: []const u8,
    cache_options: ?spec.CacheOptions,
    cache_dir: ?[]const u8,
    id_token: ?spec.GithubIdToken,
    upstream: *doup_proxy.Upstream,
    system_resolver: doup_proxy.policy.SystemResolver = .{},
    caching_resolver: doup_proxy.policy.CachingResolver,
    // SAFETY: set by `create`, once `upstream` & `caching_resolver` are.
    direct_fetch: doup_proxy.fetch.DirectFetch = undefined,
    github_actions: ?doup_proxy.oidc.GithubActions = null,

    mutex: Io.Mutex = .init,
    /// Opened on first use, so nothing is made on disk until a plugin needs it.
    cache: union(enum) { unopened, open: *doup_proxy.ResponseCache, off } = .unopened,

    pub const Options = struct {
        /// `null` for `default_proxy_image`, eg: the bot config's `proxy.image`.
        image: ?[]const u8 = null,
        /// `null` turns the response cache off, eg: the bot config's `proxy.cache`.
        cache: ?spec.CacheOptions = .{},
        /// `null` for `doup_proxy.cache.defaultDir`.
        cache_dir: ?[]const u8 = null,
    };

    /// OIDC ID tokens come from GitHub Actions when `env` says it can give them. Everything given is copied.
    pub fn create(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options) !*ProxySettings {
        const self = try gpa.create(ProxySettings);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .arena = .init(gpa),
            // SAFETY: set below, before anything reads it.
            .image = undefined,
            .cache_options = options.cache,
            .cache_dir = null,
            .id_token = null,
            // SAFETY: as above.
            .upstream = undefined,
            // SAFETY: as above.
            .caching_resolver = undefined,
        };
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.image = try a.dupe(u8, options.image orelse default_proxy_image);
        self.cache_dir = if (options.cache_dir) |dir| try a.dupe(u8, dir) else try doup_proxy.cache.defaultDir(a, io, env);
        if (spec.GithubIdToken.fromEnv(env)) |token| self.id_token = .{ .request_url = try a.dupe(u8, token.request_url), .request_token = try a.dupe(u8, token.request_token) };
        self.upstream = try .init(gpa, io, &.{});
        errdefer self.upstream.deinit();
        self.caching_resolver = .init(gpa, self.system_resolver.resolver(), doup_proxy.policy.dns_cache_ttl);
        self.direct_fetch = .{ .upstream = self.upstream, .resolver = self.caching_resolver.resolver() };
        if (self.id_token) |token| self.github_actions = .{ .config = token, .fetch = self.direct_fetch.fetcher() };
        return self;
    }

    pub fn destroy(self: *ProxySettings) void {
        const gpa = self.gpa;
        if (self.cache == .open) self.cache.open.close();
        self.caching_resolver.deinit();
        self.upstream.deinit();
        self.arena.deinit();
        gpa.destroy(self);
    }

    /// The shared response cache, `null` when it's off or can't be used (which is logged).
    pub fn responseCache(self: *ProxySettings) ?*doup_proxy.ResponseCache {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        switch (self.cache) {
            .open => |cache| return cache,
            .off => return null,
            .unopened => {},
        }
        const options = self.cache_options orelse {
            self.cache = .off;
            return null;
        };
        const dir = self.cache_dir orelse {
            self.cache = .off;
            return null;
        };
        const cache = doup_proxy.ResponseCache.open(self.gpa, self.io, Io.Dir.cwd(), dir, options) catch |err| {
            log.warn("the response cache at '{s}' can't be used, it's off: {t}", .{ dir, err });
            self.cache = .off;
            return null;
        };
        self.cache = .{ .open = cache };
        return cache;
    }
};

/// A plugin's view of the network, see the module docs. `deinit` it before its `ProxySettings` are destroyed.
pub const PluginNetwork = struct {
    http: HttpPolicy = .denied,
    containers: ContainerNetwork = .none,
    /// The in process session & the sidecar's spec, when proxied.
    session: ?*doup_proxy.Session = null,
    sidecar: ?*Sidecar = null,
    arena: ?*std.heap.ArenaAllocator = null,

    /// No network at all: requests are denied & containers have no network.
    pub const none: PluginNetwork = .{};

    /// The network of `resolved`, called `name` in logs (see `DoupRepoPlugin.name`), as its config resolved to. Fails
    /// with `Network` when a rule or secret is invalid.
    pub fn init(gpa: Allocator, io: Io, name: []const u8, resolved: doup_config.resolve.ResolvedPlugin, settings: *ProxySettings, diag: ?*errors.Diagnostics) errors.Error!PluginNetwork {
        const network = switch (resolved.network) {
            .none => return .none,
            .direct => return .{ .http = .direct, .containers = .direct },
            .proxied => |network| network,
        };
        const arena = try gpa.create(std.heap.ArenaAllocator);
        arena.* = .init(gpa);
        errdefer {
            arena.deinit();
            gpa.destroy(arena);
        }
        const a = arena.allocator();
        const placeholder = doup_config.resolve.newPlaceholder(io);
        const session_spec: spec.SessionSpec = .{
            .id = try std.fmt.allocPrint(a, "{s}-{s}", .{ name, placeholder[doup_proxy.placeholder_prefix.len..][0..12] }),
            .allow = network.allow,
            .deny = network.deny,
            .bot_allow = network.bot_allow,
            .cache = network.cache,
            .secrets = resolved.secrets,
        };
        const plugin_name = try a.dupe(u8, name);
        // What the session logs with, so every request is attributed to the plugin.
        const log_name = try a.create([]const u8);
        log_name.* = plugin_name;

        var session_diag: doup_proxy.session.Diagnostic = .{};
        const session = doup_proxy.Session.create(gpa, io, session_spec, .{
            .cache = settings.responseCache(),
            .resolver = settings.caching_resolver.resolver(),
            .upstream = settings.upstream,
            .id_tokens = if (settings.github_actions) |*github| github.source() else null,
            .fetch = settings.direct_fetch.fetcher(),
            .log = .{ .ptr = @ptrCast(log_name), .logFn = traceAs },
        }, &session_diag) catch |err| return errors.wrap(diag, err, error.Network, .{ .plugin = resolved.plugin.use, .message = session_diag.message });
        errdefer session.destroy();

        var uses_oidc = false;
        for (resolved.secrets) |secret| uses_oidc = uses_oidc or secret.isOidc();
        const sidecar = try a.create(Sidecar);
        sidecar.* = .{
            .plugin = plugin_name,
            .image = settings.image,
            .session = try dupeSpec(a, session_spec),
            .cache = if (settings.responseCache() != null) .{ .dir = settings.cache_dir.?, .options = settings.cache_options.? } else null,
            .id_token = if (uses_oidc) settings.id_token else null,
        };
        return .{ .http = .{ .proxied = session }, .containers = .{ .proxied = sidecar }, .session = session, .sidecar = sidecar, .arena = arena };
    }

    pub fn deinit(self: *PluginNetwork) void {
        if (self.session) |session| session.destroy();
        if (self.arena) |arena| {
            const gpa = arena.child_allocator;
            arena.deinit();
            gpa.destroy(arena);
        }
        self.* = .none;
    }
};

/// Logs `entry` as the plugin whose name `ptr` points at.
fn traceAs(ptr: ?*anyopaque, entry: spec.LogEntry) void {
    const name: *const []const u8 = @ptrCast(@alignCast(ptr.?));
    doup_proxy.session.trace(name.*, entry);
}

/// Deep copies `s` into `a`, as the sidecar outlives the resolved config it came from.
fn dupeSpec(a: Allocator, s: spec.SessionSpec) Allocator.Error!spec.SessionSpec {
    const json = std.json.Stringify.valueAlloc(a, s, .{}) catch return error.OutOfMemory;
    return std.json.parseFromSliceLeaky(spec.SessionSpec, a, json, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        // It was just serialized from a valid spec.
        else => unreachable,
    };
}

const testing = std.testing;

fn resolvedPlugin(network: doup_config.resolve.NetworkAccess, secrets: []const spec.SessionSecret) doup_config.resolve.ResolvedPlugin {
    return .{ .plugin = .{ .use = "./test.wasm" }, .secrets = secrets, .network = network };
}

test "networks follow how the plugin resolved" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache_dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    const settings = try ProxySettings.create(testing.allocator, testing.io, &env, .{ .cache_dir = cache_dir });
    defer settings.destroy();
    try testing.expectEqualStrings(default_proxy_image, settings.image);

    var none = try PluginNetwork.init(testing.allocator, testing.io, "test", resolvedPlugin(.none, &.{}), settings, null);
    defer none.deinit();
    try testing.expect(none.http == .denied and none.containers == .none);

    var direct = try PluginNetwork.init(testing.allocator, testing.io, "test", resolvedPlugin(.direct, &.{}), settings, null);
    defer direct.deinit();
    try testing.expect(direct.http == .direct and direct.containers == .direct);

    const secrets = [_]spec.SessionSecret{.{ .name = "token", .placeholder = "doup_0123456789abcdef0123456789abcdef01234567", .hosts = &.{"api.github.com"}, .source = .{ .value = "real" } }};
    var proxied = try PluginNetwork.init(testing.allocator, testing.io, "test", resolvedPlugin(.{ .proxied = .{ .allow = &.{"*.github.com"}, .bot_allow = &.{}, .deny = &.{"10.0.0.0/8"}, .cache = true } }, &secrets), settings, null);
    defer proxied.deinit();
    try testing.expect(proxied.http == .proxied);
    const sidecar = proxied.containers.proxied;
    try testing.expect(std.mem.startsWith(u8, sidecar.session.id, "test-"));
    try testing.expectEqualStrings("*.github.com", sidecar.session.allow[0]);
    try testing.expectEqualStrings("real", sidecar.session.secrets[0].source.value);
    try testing.expectEqualStrings(cache_dir, sidecar.cache.?.dir);
    try testing.expectEqual(null, sidecar.id_token);

    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.Network, PluginNetwork.init(testing.allocator, testing.io, "test", resolvedPlugin(.{ .proxied = .{ .allow = &.{"a b"}, .bot_allow = &.{}, .deny = &.{}, .cache = false } }, &.{}), settings, &diag));
    try testing.expect(diag.detail.message.?.len > 0);
}

test "the cache can be turned off" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const settings = try ProxySettings.create(testing.allocator, testing.io, &env, .{ .cache = null, .image = "example.com/proxy:1" });
    defer settings.destroy();
    try testing.expectEqual(null, settings.responseCache());
    try testing.expectEqualStrings("example.com/proxy:1", settings.image);
}
