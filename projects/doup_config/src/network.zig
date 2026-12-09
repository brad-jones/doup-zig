//! How plugins reach the network: the bot config's `secrets`, `network` & `proxy`, & each plugin's `network`. Every
//! request a plugin makes goes through doup's proxy, see `doup_proxy` & `resolve.zig`.
//!
//! Booleans & numbers here also accept strings (`"true"`, `"2048"`), as env vars are always strings.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const doup_proxy = @import("doup_proxy");
const errors = @import("errors.zig");
const interpolate = @import("interpolate.zig");
const View = @import("file.zig").View;

pub const CacheOptions = doup_proxy.spec.CacheOptions;
pub const OidcCredential = doup_proxy.spec.OidcCredential;
pub const SecretSource = doup_proxy.spec.SecretSource;

/// A secret that plugins may use but never see. A repo's config references it in a plugin's `with` as
/// `${secret:NAME}`, the plugin only ever sees a placeholder that the proxy swaps for the real value in the headers of
/// requests to `hosts`. The bot config gives the hosts, so anyone who can commit to a repo can't send it anywhere else.
pub const BotSecret = struct {
    /// The secret itself, or how to mint it with OIDC. Flattened into the secret's object.
    source: SecretSource,

    /// The only destinations the secret is ever sent to, see `doup_proxy.rules`.
    hosts: []const []const u8,

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !BotSecret {
        if (source != .object) return error.UnexpectedToken;
        return .{
            .source = try SecretSource.fromObject(allocator, source.object, options),
            .hosts = try json.innerParseFromValue([]const []const u8, allocator, source.object.get("hosts") orelse return error.MissingField, options),
        };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !BotSecret {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: BotSecret, jws: anytype) !void {
        try jws.beginObject();
        try self.source.writeFields(jws);
        try jws.objectField("hosts");
        try jws.write(self.hosts);
        try jws.endObject();
    }
};

/// Network access shared by every plugin of every repo.
pub const BotNetwork = struct {
    /// The only destinations any plugin may reach, when not empty. On top of a plugin's own `allow`, which can't
    /// widen it: a destination must match both. Empty puts no limit on plugins beyond their own.
    allow: []const []const u8 = &.{},

    /// Destinations no plugin may ever reach, added to the `deny` of every plugin.
    deny: []const []const u8 = &.{},

    pub fn isDefault(self: BotNetwork) bool {
        return self.allow.len == 0 and self.deny.len == 0;
    }

    pub fn jsonStringify(self: BotNetwork, jws: anytype) !void {
        try jws.beginObject();
        try writeRules(jws, self.allow, self.deny);
        try jws.endObject();
    }
};

/// The proxy every plugin reaches the network through.
pub const ProxyConfig = struct {
    /// Turns the proxy off completely: plugins get the real values of secrets & none of the network rules are enforced.
    disabled: bool = false,

    /// The response cache shared by every plugin, on by default.
    cache: ProxyCache = .default,

    /// The image of the proxy run beside the containers plugins run, defaults to the one matching this doup.
    image: ?[]const u8 = null,

    pub fn isDefault(self: ProxyConfig) bool {
        return !self.disabled and self.cache.isDefault() and self.image == null;
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !ProxyConfig {
        if (source != .object) return error.UnexpectedToken;
        var config: ProxyConfig = .{};
        if (source.object.get("disabled")) |disabled| config.disabled = try boolLike(disabled);
        if (source.object.get("cache")) |cache| config.cache = try json.innerParseFromValue(ProxyCache, allocator, cache, options);
        if (source.object.get("image")) |image| config.image = try json.innerParseFromValue([]const u8, allocator, image, options);
        return config;
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !ProxyConfig {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: ProxyConfig, jws: anytype) !void {
        try jws.beginObject();
        if (self.disabled) {
            try jws.objectField("disabled");
            try jws.write(true);
        }
        if (!self.cache.isDefault()) {
            try jws.objectField("cache");
            try jws.write(self.cache);
        }
        if (self.image) |image| {
            try jws.objectField("image");
            try jws.write(image);
        }
        try jws.endObject();
    }
};

/// Whether the proxy keeps a response cache, & how big. Written as `false`, `true` or its limits.
pub const ProxyCache = union(enum) {
    off,
    on: CacheOptions,

    pub const default: ProxyCache = .{ .on = .{} };

    /// The cache's limits, `null` when it's off.
    pub fn options(self: ProxyCache) ?CacheOptions {
        return switch (self) {
            .off => null,
            .on => |o| o,
        };
    }

    pub fn isDefault(self: ProxyCache) bool {
        return std.meta.eql(self, default);
    }

    pub fn jsonParseFromValue(_: Allocator, source: json.Value, _: json.ParseOptions) !ProxyCache {
        if (source != .object) return if (try boolLike(source)) default else .off;
        var limits: CacheOptions = .{};
        if (source.object.get("max_size")) |max_size| limits.max_size = try positiveInteger(max_size);
        if (source.object.get("max_entry_size")) |max_entry_size| limits.max_entry_size = try positiveInteger(max_entry_size);
        return .{ .on = limits };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options_: json.ParseOptions) !ProxyCache {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options_), options_);
    }

    pub fn jsonStringify(self: ProxyCache, jws: anytype) !void {
        switch (self) {
            .off => try jws.write(false),
            .on => |limits| try jws.write(limits),
        }
    }
};

/// A plugin's network access, as its `network` in the repo config: `false` for none, or its rules (`true` being the
/// default rules: every public destination).
pub const PluginNetwork = union(enum) {
    off,
    on: NetworkRules,

    pub const default: PluginNetwork = .{ .on = .{} };

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !PluginNetwork {
        if (source != .object) return if (try boolLike(source)) default else .off;
        return .{ .on = try json.innerParseFromValue(NetworkRules, allocator, source, options) };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !PluginNetwork {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: PluginNetwork, jws: anytype) !void {
        switch (self) {
            .off => try jws.write(false),
            .on => |rules| try jws.write(rules),
        }
    }
};

/// Where a plugin may go, see `doup_proxy.rules`.
pub const NetworkRules = struct {
    /// Empty allows every public destination, as far as the bot config's `network.allow` lets.
    allow: []const []const u8 = &.{},

    /// Always wins over `allow`. The bot config's `network.deny` is always added to it.
    deny: []const []const u8 = &.{},

    /// Whether the plugin's requests may use the response cache, `null` meaning the default: true.
    cache: ?bool = null,

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !NetworkRules {
        if (source != .object) return error.UnexpectedToken;
        var rules: NetworkRules = .{};
        if (source.object.get("allow")) |allow| rules.allow = try json.innerParseFromValue([]const []const u8, allocator, allow, options);
        if (source.object.get("deny")) |deny| rules.deny = try json.innerParseFromValue([]const []const u8, allocator, deny, options);
        if (source.object.get("cache")) |cache| rules.cache = try boolLike(cache);
        return rules;
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !NetworkRules {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: NetworkRules, jws: anytype) !void {
        try jws.beginObject();
        try writeRules(jws, self.allow, self.deny);
        if (self.cache) |cache| {
            try jws.objectField("cache");
            try jws.write(cache);
        }
        try jws.endObject();
    }
};

fn writeRules(jws: anytype, allow: []const []const u8, deny: []const []const u8) !void {
    if (allow.len > 0) {
        try jws.objectField("allow");
        try jws.write(allow);
    }
    if (deny.len > 0) {
        try jws.objectField("deny");
        try jws.write(deny);
    }
}

/// A bool or, as env vars are always strings, `"true"` or `"false"`.
pub fn boolLike(value: json.Value) error{UnexpectedToken}!bool {
    return switch (value) {
        .bool => |b| b,
        .string => |s| if (std.mem.eql(u8, s, "true")) true else if (std.mem.eql(u8, s, "false")) false else error.UnexpectedToken,
        else => error.UnexpectedToken,
    };
}

/// A whole number of 1 or more or, as env vars are always strings, a string of digits.
pub fn positiveInteger(value: json.Value) error{ UnexpectedToken, InvalidNumber }!u64 {
    const number: u64 = switch (value) {
        .integer => |i| std.math.cast(u64, i) orelse return error.InvalidNumber,
        .string => |s| blk: {
            for (s) |b| if (!std.ascii.isDigit(b)) return error.InvalidNumber;
            break :blk std.fmt.parseInt(u64, s, 10) catch return error.InvalidNumber;
        },
        else => return error.UnexpectedToken,
    };
    return if (number == 0) error.InvalidNumber else number;
}

/// Checks every rule in `rules` is valid, `pointer` being their JSON pointer. In the literal view rules using
/// `${env:...}` are skipped, as they're only known once resolved.
pub fn checkRules(arena: Allocator, rules: []const []const u8, pointer: []const u8, view: View, diag: ?*errors.Diagnostics) errors.Error!void {
    for (rules, 0..) |rule, index| {
        if (view == .literal and interpolate.hasRefs(rule)) continue;
        var reason: []const u8 = "";
        _ = doup_proxy.rules.Rule.parse(rule, &reason) catch return errors.fail(diag, error.InvalidNetworkRule, .{ .network_rule = .{
            .pointer = try std.fmt.allocPrint(arena, "{s}/{d}", .{ pointer, index }),
            .rule = rule,
            .reason = reason,
        } });
    }
}

const testing = std.testing;

fn parseAs(comptime T: type, arena: Allocator, text: []const u8) !T {
    return json.parseFromSliceLeaky(T, arena, text, .{});
}

fn expectStringify(expected: []const u8, value: anytype) !void {
    const out = try json.Stringify.valueAlloc(testing.allocator, value, .{});
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(expected, out);
}

test "plugin networks take bools, strings and rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(PluginNetwork.off, try parseAs(PluginNetwork, a, "false"));
    try testing.expectEqual(PluginNetwork.off, try parseAs(PluginNetwork, a, "\"false\""));
    try testing.expect((try parseAs(PluginNetwork, a, "true")).on.allow.len == 0);
    const rules = try parseAs(PluginNetwork, a, "{\"allow\":[\"a.com\"],\"cache\":\"false\"}");
    try testing.expectEqualStrings("a.com", rules.on.allow[0]);
    try testing.expectEqual(false, rules.on.cache.?);
    try expectStringify("{\"allow\":[\"a.com\"],\"cache\":false}", rules);
    try expectStringify("false", @as(PluginNetwork, .off));
}

test "proxy caches take bools and limits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(ProxyCache.off, try parseAs(ProxyCache, a, "false"));
    try testing.expect((try parseAs(ProxyCache, a, "true")).isDefault());
    const limited = try parseAs(ProxyCache, a, "{\"max_size\":\"2048\"}");
    try testing.expectEqual(2048, limited.options().?.max_size);
    try testing.expectEqual((CacheOptions{}).max_entry_size, limited.options().?.max_entry_size);
    try testing.expectError(error.InvalidNumber, parseAs(ProxyCache, a, "{\"max_size\":0}"));
}

test "the proxy is enabled unless disabled" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!(try parseAs(ProxyConfig, a, "{}")).disabled);
    try testing.expect((try parseAs(ProxyConfig, a, "{\"disabled\":true}")).disabled);
    try testing.expect((try parseAs(ProxyConfig, a, "{\"disabled\":\"true\"}")).disabled);
    try testing.expect(!(try parseAs(ProxyConfig, a, "{\"disabled\":\"false\"}")).disabled);
    try testing.expectError(error.UnexpectedToken, parseAs(ProxyConfig, a, "{\"disabled\":\"yes\"}"));
    try expectStringify("{\"disabled\":true}", try parseAs(ProxyConfig, a, "{\"disabled\":\"true\"}"));
    try expectStringify("{}", try parseAs(ProxyConfig, a, "{\"disabled\":false}"));
}

test "secrets are a value or oidc, and hosts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secret = try parseAs(BotSecret, a, "{\"value\":\"x\",\"hosts\":[\"a.com\"]}");
    try testing.expectEqualStrings("x", secret.source.value);
    try expectStringify("{\"value\":\"x\",\"hosts\":[\"a.com\"]}", secret);
    const oidc = try parseAs(BotSecret, a,
        \\{"oidc":{"provider":"azure","tenant_id":"t","client_id":"c"},"hosts":["dev.azure.com"]}
    );
    try testing.expectEqualStrings("t", oidc.source.oidc.azure.tenant_id);
}

test "rules are checked unless they are env refs in the literal view" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const rules = [_][]const u8{ "ok.com", "${env:HOST}" };
    try checkRules(arena.allocator(), &rules, "/network/deny", .literal, null);
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidNetworkRule, checkRules(arena.allocator(), &rules, "/network/deny", .resolved, &diag));
    try testing.expectEqualStrings("/network/deny/1", diag.detail.network_rule.pointer);
    try testing.expectEqualStrings("${env:HOST}", diag.detail.network_rule.rule);
}
