//! Turns a plugin of a repo's config into what's needed to run it behind doup's proxy, see `resolvePlugin`.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const doup_proxy = @import("doup_proxy");
const errors = @import("errors.zig");
const interpolate = @import("interpolate.zig");
const network = @import("network.zig");
const DoupBotConfigFile = @import("bot.zig").DoupBotConfigFile;
const repo = @import("repo.zig");
const DoupRepoPlugin = repo.DoupRepoPlugin;
const SessionSecret = doup_proxy.spec.SessionSecret;
const Error = errors.Error;

/// What `resolvePlugin` needs from the bot config: its `secrets`, `network` & whether its `proxy` is `disabled`.
pub const ResolveContext = struct {
    secrets: std.array_hash_map.String(network.BotSecret) = .empty,
    allow: []const []const u8 = &.{},
    deny: []const []const u8 = &.{},
    /// When set there's no proxy: plugins get the real values of secrets & reach the network directly.
    proxy_disabled: bool = false,

    /// From (the resolved view of) the bot config, which it borrows from.
    pub fn fromBot(bot: DoupBotConfigFile) ResolveContext {
        return .{
            .secrets = bot.secrets.map,
            .allow = bot.network.allow,
            .deny = bot.network.deny,
            .proxy_disabled = bot.proxy.disabled,
        };
    }
};

/// A plugin's network access, as the proxy takes it.
pub const ResolvedNetwork = struct {
    /// Empty allows every public destination.
    allow: []const []const u8,
    /// The bot config's `network.allow`, when not empty a destination must match it as well as `allow`.
    bot_allow: []const []const u8,
    /// Always wins over `allow`, includes the bot config's `network.deny`.
    deny: []const []const u8,
    /// Whether the plugin's requests may use the response cache.
    cache: bool,
};

/// How a plugin reaches the network.
pub const NetworkAccess = union(enum) {
    /// Not at all.
    none,

    /// Directly, as the bot config's `proxy` is `disabled`: no rules are enforced & the plugin has the real secrets.
    direct,

    /// Through doup's proxy, under these rules.
    proxied: ResolvedNetwork,
};

/// Everything needed to run a plugin, see `resolvePlugin`.
pub const ResolvedPlugin = struct {
    /// The plugin, its `with` holding placeholders where it referenced secrets.
    plugin: DoupRepoPlugin,
    /// The secrets its `with` references, for the proxy to swap their placeholders for the real values. Empty when
    /// the proxy is disabled, as `with` then holds the real values.
    secrets: []const SessionSecret,
    network: NetworkAccess,
};

/// The length of a placeholder: `doup_` & 40 hex chars.
pub const placeholder_len = doup_proxy.placeholder_prefix.len + 40;

/// What a plugin sees instead of a secret: `doup_` & 40 random hex chars.
pub fn newPlaceholder(io: std.Io) [placeholder_len]u8 {
    var bytes: [20]u8 = undefined;
    io.random(&bytes);
    return (doup_proxy.placeholder_prefix ++ "").* ++ std.fmt.bytesToHex(bytes, .lower);
}

/// Resolves a plugin of the resolved view of a repo config, everything allocated with `arena`:
///
/// - Each `${secret:NAME}` in its `with` is replaced by a placeholder, fresh for every call & shared by every
///   reference to the same secret. `$${secret:` gives a literal `${secret:`.
/// - Its network defaults to every public destination with the cache on. The bot config's `network.deny` is always
///   added to its `deny`, & its `network.allow` is kept apart as a ceiling the plugin's `allow` can't widen.
/// - When the bot config's `proxy` is disabled the secrets are replaced by their real values instead, & the network
///   rules are dropped, as nothing enforces them. A plugin's `network: false` still means no network.
///
/// Fails with `UnknownSecret` for a reference to a secret the bot config doesn't have, `SecretsNeedNetwork` when a
/// plugin with `network: false` references any, `OidcNeedsProxy` when the proxy is disabled & a plugin references a
/// secret that's minted with OIDC, or `InvalidInterpolation` for a malformed reference.
pub fn resolvePlugin(
    arena: Allocator,
    io: std.Io,
    plugin: DoupRepoPlugin,
    context: ResolveContext,
    diag: ?*errors.Diagnostics,
) Error!ResolvedPlugin {
    var replacer: Replacer = .{ .arena = arena, .io = io, .plugin = plugin.use, .context = context, .diag = diag };
    var with: json.Value = .{ .object = if (plugin.with) |w| try w.map.clone(arena) else .empty };
    try interpolate.replaceSecretRefs(arena, &with, "/with", &replacer, diag);

    const net = plugin.network orelse network.PluginNetwork.default;
    const access: NetworkAccess = switch (net) {
        .off => if (replacer.referenced or replacer.order.items.len > 0)
            return errors.fail(diag, error.SecretsNeedNetwork, .{ .plugin = .{ .plugin = plugin.use } })
        else
            .none,
        .on => |rules| if (context.proxy_disabled) .direct else blk: {
            var deny: std.ArrayList([]const u8) = .empty;
            try deny.appendSlice(arena, rules.deny);
            for (context.deny) |rule| {
                for (deny.items) |existing| {
                    if (std.mem.eql(u8, existing, rule)) break;
                } else try deny.append(arena, rule);
            }
            break :blk .{ .proxied = .{
                .allow = rules.allow,
                .bot_allow = context.allow,
                .deny = deny.items,
                .cache = rules.cache orelse true,
            } };
        },
    };

    const secrets = try arena.alloc(SessionSecret, replacer.order.items.len);
    for (replacer.order.items, secrets) |name, *secret| {
        const bot_secret = context.secrets.get(name).?;
        secret.* = .{
            .name = name,
            .placeholder = replacer.placeholders.get(name).?,
            .hosts = bot_secret.hosts,
            .source = bot_secret.source,
        };
    }

    var resolved = plugin;
    resolved.with = if (plugin.with != null) .{ .map = with.object } else null;
    return .{ .plugin = resolved, .secrets = secrets, .network = access };
}

const Replacer = struct {
    arena: Allocator,
    io: std.Io,
    plugin: []const u8,
    context: ResolveContext,
    diag: ?*errors.Diagnostics,
    placeholders: std.array_hash_map.String([]const u8) = .empty,
    /// The secrets referenced, in the order they are first referenced.
    order: std.ArrayList([]const u8) = .empty,
    /// Whether a secret was replaced by its real value, as the proxy is disabled.
    referenced: bool = false,

    pub fn replace(self: *Replacer, name: []const u8, pointer: []const u8) Error![]const u8 {
        const secret = self.context.secrets.get(name) orelse return errors.fail(self.diag, error.UnknownSecret, .{
            .secret = .{ .name = name, .plugin = self.plugin, .pointer = pointer },
        });
        if (self.context.proxy_disabled) return switch (secret.source) {
            .value => |value| blk: {
                self.referenced = true;
                break :blk value;
            },
            .oidc => errors.fail(self.diag, error.OidcNeedsProxy, .{ .secret = .{ .name = name, .plugin = self.plugin } }),
        };
        const entry = try self.placeholders.getOrPut(self.arena, name);
        if (!entry.found_existing) {
            const owned_name = try self.arena.dupe(u8, name);
            entry.key_ptr.* = owned_name;
            entry.value_ptr.* = try self.arena.dupe(u8, &newPlaceholder(self.io));
            try self.order.append(self.arena, owned_name);
        }
        return entry.value_ptr.*;
    }
};

const testing = std.testing;
const expectJson = @import("env.zig").expectJson;

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,

    fn init() Fixture {
        return .{ .arena_state = .init(testing.allocator) };
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
    }

    fn arena(self: *Fixture) Allocator {
        return self.arena_state.allocator();
    }

    fn context(self: *Fixture) !ResolveContext {
        var secrets: std.array_hash_map.String(network.BotSecret) = .empty;
        try secrets.put(self.arena(), "github_token", .{ .source = .{ .value = "ghp_real" }, .hosts = &.{"api.github.com"} });
        return .{ .secrets = secrets, .allow = &.{"*.example.com"}, .deny = &.{"169.254.169.254"} };
    }

    fn plugin(self: *Fixture, with: ?[]const u8, net: ?network.PluginNetwork) !DoupRepoPlugin {
        const parsed: ?repo.With = if (with) |text| try json.parseFromSliceLeaky(repo.With, self.arena(), text, .{}) else null;
        return .{ .use = "./p.wasm", .with = parsed, .network = net };
    }
};

test "secret refs become placeholders" {
    var f: Fixture = .init();
    defer f.deinit();
    const plugin = try f.plugin(
        \\{"a":"${secret:github_token}","b":["Bearer ${secret:github_token}"],"c":"$${secret:x}"}
    , null);
    const resolved = try resolvePlugin(f.arena(), testing.io, plugin, try f.context(), null);
    const with = resolved.plugin.with.?.map;
    const placeholder = with.get("a").?.string;
    try testing.expect(std.mem.startsWith(u8, placeholder, "doup_") and placeholder.len == 45);
    try testing.expectEqualStrings(try std.fmt.allocPrint(f.arena(), "Bearer {s}", .{placeholder}), with.get("b").?.array.items[0].string);
    try testing.expectEqualStrings("${secret:x}", with.get("c").?.string);
    try testing.expectEqual(1, resolved.secrets.len);
    try testing.expectEqualStrings("github_token", resolved.secrets[0].name);
    try testing.expectEqualStrings(placeholder, resolved.secrets[0].placeholder);
    try testing.expectEqualStrings("ghp_real", resolved.secrets[0].source.value);
    // The plugin as written is left as it was.
    try testing.expectEqualStrings("${secret:github_token}", plugin.with.?.map.get("a").?.string);

    const again = try resolvePlugin(f.arena(), testing.io, try f.plugin("{\"a\":\"${secret:github_token}\"}", null), try f.context(), null);
    try testing.expect(!std.mem.eql(u8, placeholder, again.secrets[0].placeholder));
}

test "networks default to open and always get the bot's rules" {
    var f: Fixture = .init();
    defer f.deinit();
    const open = (try resolvePlugin(f.arena(), testing.io, try f.plugin("{}", null), try f.context(), null)).network.proxied;
    try testing.expectEqual(0, open.allow.len);
    try testing.expectEqualStrings("*.example.com", open.bot_allow[0]);
    try testing.expectEqualStrings("169.254.169.254", open.deny[0]);
    try testing.expect(open.cache);

    const rules: network.PluginNetwork = .{ .on = .{ .allow = &.{"a.com"}, .deny = &.{"b.com"}, .cache = false } };
    const net = (try resolvePlugin(f.arena(), testing.io, try f.plugin("{}", rules), try f.context(), null)).network.proxied;
    // The bot's allow is a ceiling of its own, never merged into the plugin's.
    try testing.expectEqual(1, net.allow.len);
    try testing.expectEqualStrings("a.com", net.allow[0]);
    try testing.expectEqualStrings("*.example.com", net.bot_allow[0]);
    try testing.expectEqual(2, net.deny.len);
    try testing.expectEqualStrings("b.com", net.deny[0]);
    try testing.expectEqualStrings("169.254.169.254", net.deny[1]);
    try testing.expect(!net.cache);

    try testing.expect((try resolvePlugin(f.arena(), testing.io, try f.plugin("{}", .off), try f.context(), null)).network == .none);
}

test "unknown secrets and secrets without network are errors" {
    var f: Fixture = .init();
    defer f.deinit();
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.UnknownSecret, resolvePlugin(f.arena(), testing.io, try f.plugin("{\"x\":{\"y\":\"${secret:nope}\"}}", null), try f.context(), &diag));
    try testing.expectEqualStrings("nope", diag.detail.secret.name);
    try testing.expectEqualStrings("/with/x/y", diag.detail.secret.pointer.?);

    try testing.expectError(error.SecretsNeedNetwork, resolvePlugin(f.arena(), testing.io, try f.plugin("{\"a\":\"${secret:github_token}\"}", .off), try f.context(), null));
}

test "a disabled proxy gives plugins the real secrets and no rules" {
    var f: Fixture = .init();
    defer f.deinit();
    var disabled = try f.context();
    disabled.proxy_disabled = true;
    const with = "{\"a\":\"${secret:github_token}\",\"b\":\"Bearer ${secret:github_token}\"}";
    const resolved = try resolvePlugin(f.arena(), testing.io, try f.plugin(with, null), disabled, null);
    try expectJson("{\"a\":\"ghp_real\",\"b\":\"Bearer ghp_real\"}", .{ .object = resolved.plugin.with.?.map });
    try testing.expectEqual(0, resolved.secrets.len);
    try testing.expect(resolved.network == .direct);

    // A plugin that opted out of the network still has none.
    try testing.expectError(error.SecretsNeedNetwork, resolvePlugin(f.arena(), testing.io, try f.plugin(with, .off), disabled, null));
    try testing.expect((try resolvePlugin(f.arena(), testing.io, try f.plugin("{}", .off), disabled, null)).network == .none);
    try testing.expectError(error.UnknownSecret, resolvePlugin(f.arena(), testing.io, try f.plugin("{\"a\":\"${secret:nope}\"}", null), disabled, null));
}

test "oidc secrets need the proxy" {
    var f: Fixture = .init();
    defer f.deinit();
    var disabled = try f.context();
    disabled.proxy_disabled = true;
    try disabled.secrets.put(f.arena(), "azure", .{ .source = .{ .oidc = .{ .azure = .{ .tenant_id = "t", .client_id = "c" } } }, .hosts = &.{} });
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.OidcNeedsProxy, resolvePlugin(f.arena(), testing.io, try f.plugin("{\"a\":\"${secret:azure}\"}", null), disabled, &diag));
    try testing.expectEqualStrings("azure", diag.detail.secret.name);
}

test "a plugin without with keeps none" {
    var f: Fixture = .init();
    defer f.deinit();
    const resolved = try resolvePlugin(f.arena(), testing.io, try f.plugin(null, null), try f.context(), null);
    try testing.expectEqual(null, resolved.plugin.with);
}
