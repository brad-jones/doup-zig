//! Which registry a package comes from, & how to reach it: the parts of wkg's config (`wasm-pkg-common`) doup needs.
//!
//! ```toml
//! default_registry = "ghcr.io"
//!
//! [namespace_registries]
//! wasi = "wasi.dev"   # a registry, whose metadata is fetched from https://wasi.dev/.well-known/wasm-pkg/registry.json
//! doup = { registry = "doup", metadata = { preferredProtocol = "oci", oci = { registry = "ghcr.io", namespacePrefix = "brad-jones/" } } }
//!
//! [registry."ghcr.io".oci]
//! auth = { username = "me", password = "token" }   # or a base64 "user:pass" string
//!
//! [registry."local.test"]
//! default = "local"
//! [registry."local.test".local]
//! root = "/path/to/registry"   # packages at <root>/<namespace>/<name>/<version>.wasm
//! ```

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const toml = @import("toml");
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;

/// Names a wkg config file that is merged over every other, the same env var `wkg` itself reads.
pub const config_file_env = "WKG_CONFIG_FILE";

/// Where doup's own plugins are published, the same mapping as `wasm-pkg.toml` at the root of the repo. Built in so
/// that `doup:*` packages work without any wkg config.
pub const builtin_toml =
    \\[namespace_registries]
    \\doup = { registry = "doup", metadata = { preferredProtocol = "oci", oci = { registry = "ghcr.io", namespacePrefix = "brad-jones/" } } }
;

/// wasm-pkg's own defaults, used when nothing else maps the namespace.
const fallback_namespaces = [_][2][]const u8{ .{ "wasi", "wasi.dev" }, .{ "ba", "bytecodealliance.org" } };

/// How a registry says it's reached, see https://github.com/bytecodealliance/wasm-pkg-tools (`RegistryMetadata`).
pub const Metadata = struct {
    preferred_protocol: ?[]const u8 = null,
    oci_registry: ?[]const u8 = null,
    oci_namespace_prefix: ?[]const u8 = null,
    /// Every protocol it configures, eg: `oci` or `warg`.
    protocols: []const []const u8 = &.{},

    /// The protocol to use: the preferred one, else the only one configured.
    pub fn protocol(self: Metadata) ?[]const u8 {
        if (self.preferred_protocol) |p| return p;
        if (self.protocols.len == 1) return self.protocols[0];
        if (self.protocols.len == 0 and self.oci_registry != null) return "oci";
        return null;
    }

    /// Parses a registry's `.well-known/wasm-pkg/registry.json`, allocated with `arena`.
    pub fn parseJson(arena: Allocator, bytes: []const u8) error{ OutOfMemory, InvalidConfig }!Metadata {
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidConfig,
        };
        if (value != .object) return error.InvalidConfig;
        var meta: Metadata = .{};
        var protocols: std.ArrayList([]const u8) = .empty;
        var it = value.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "preferredProtocol")) {
                meta.preferred_protocol = if (v == .string) v.string else return error.InvalidConfig;
            } else if (std.mem.eql(u8, key, "ociRegistry")) {
                meta.oci_registry = if (v == .string) v.string else return error.InvalidConfig;
            } else if (std.mem.eql(u8, key, "ociNamespacePrefix")) {
                meta.oci_namespace_prefix = if (v == .string) v.string else return error.InvalidConfig;
            } else if (v == .object) {
                try protocols.append(arena, key);
                if (std.mem.eql(u8, key, "oci")) {
                    if (v.object.get("registry")) |r| meta.oci_registry = if (r == .string) r.string else return error.InvalidConfig;
                    if (v.object.get("namespacePrefix")) |p| meta.oci_namespace_prefix = if (p == .string) p.string else return error.InvalidConfig;
                }
            }
        }
        meta.protocols = protocols.items;
        return meta;
    }
};

/// Where a namespace's packages come from.
pub const Mapping = struct {
    /// The registry's name, eg: `wasi.dev` or `doup`. Its config is found by this name.
    registry: []const u8,
    /// How it's reached. `null` means it's fetched from the registry, see `Metadata`.
    metadata: ?Metadata = null,
};

pub const Basic = struct { username: []const u8, password: []const u8 };

/// The settings of one registry.
pub const RegistryConfig = struct {
    /// `oci` or `local`, overriding the registry's metadata.
    default_backend: ?[]const u8 = null,
    /// `[registry.<name>.oci]`: credentials & `http` or `https` (the default).
    oci_auth: ?Basic = null,
    oci_protocol: ?[]const u8 = null,
    /// `[registry.<name>.local]`: the dir of a local registry.
    local_root: ?[]const u8 = null,

    /// The backend it names, else the only one it configures.
    pub fn backend(self: RegistryConfig) ?[]const u8 {
        if (self.default_backend) |b| return b;
        const oci = self.oci_auth != null or self.oci_protocol != null;
        const local = self.local_root != null;
        if (oci and !local) return "oci";
        if (local and !oci) return "local";
        return null;
    }

    fn merge(self: *RegistryConfig, other: RegistryConfig) void {
        inline for (@typeInfo(RegistryConfig).@"struct".field_names) |name| {
            if (@field(other, name)) |value| @field(self, name) = value;
        }
    }
};

/// A wkg config, owning all of its memory. Later configs merge over earlier ones, like wkg's.
pub const Config = struct {
    arena: std.heap.ArenaAllocator,
    default_registry: ?[]const u8 = null,
    namespace_registries: std.array_hash_map.String(Mapping) = .empty,
    fallback_namespaces: std.array_hash_map.String([]const u8) = .empty,
    registries: std.array_hash_map.String(RegistryConfig) = .empty,

    /// An empty config, without even wasm-pkg's defaults.
    pub fn empty(gpa: Allocator) Config {
        return .{ .arena = .init(gpa) };
    }

    /// wasm-pkg's defaults (`wasi` → `wasi.dev`, `ba` → `bytecodealliance.org`).
    pub fn init(gpa: Allocator) Allocator.Error!Config {
        var self: Config = .empty(gpa);
        errdefer self.deinit();
        for (fallback_namespaces) |entry| try self.fallback_namespaces.put(self.arena.allocator(), entry[0], entry[1]);
        return self;
    }

    pub fn deinit(self: *Config) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Merges a wkg config file's contents over this one. `path` is only used in errors.
    pub fn mergeToml(self: *Config, source: []const u8, path: []const u8, diag: ?*Diagnostics) Error!void {
        const a = self.arena.allocator();
        var parser = toml.Parser(toml.Table).init(a);
        defer parser.deinit();
        var parsed = parser.parseString(source) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                var buf: [64]u8 = undefined;
                const where = if (parser.error_info) |info| if (info == .parse) std.fmt.bufPrint(&buf, "on line {d}", .{info.parse.line}) catch null else null else null;
                return errors.fail(diag, error.InvalidConfig, .{ .path = path, .message = where, .cause = err });
            },
        };
        // The values are copied into `self.arena`, so the parsed tables can go.
        defer parsed.deinit();
        var p: Parse = .{ .a = a };
        p.mergeTable(self, &parsed.value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return errors.fail(diag, error.InvalidConfig, .{ .path = path, .message = p.reason }),
        };
    }

    /// Merges the wkg config file at `path`, doing nothing when it doesn't exist & `optional`.
    pub fn mergeFile(self: *Config, io: Io, path: []const u8, optional: bool, diag: ?*Diagnostics) Error!void {
        const a = self.arena.allocator();
        const source = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
            error.FileNotFound => if (optional) return else return errors.fail(diag, error.InvalidConfig, .{ .path = path, .message = "it does not exist" }),
            else => return errors.wrap(diag, err, error.InvalidConfig, .{ .path = path }),
        };
        return self.mergeToml(source, path, diag);
    }

    /// Where `namespace`'s packages come from: its own mapping, else the default registry, else wasm-pkg's defaults.
    pub fn resolve(self: *const Config, namespace: []const u8) ?Mapping {
        if (self.namespace_registries.get(namespace)) |mapping| return mapping;
        if (self.default_registry) |registry| return .{ .registry = registry };
        if (self.fallback_namespaces.get(namespace)) |registry| return .{ .registry = registry };
        return null;
    }

    /// The settings of `registry`, empty when it has none.
    pub fn registryConfig(self: *const Config, registry: []const u8) RegistryConfig {
        return self.registries.get(registry) orelse .{};
    }

    /// A config that maps only `namespace`, to `registry` (see `DoupRepoPlugin.registry`), keeping just `base`'s
    /// settings for that registry, eg: its credentials, so that none of `base`'s mappings can leak in:
    ///
    /// - `host/prefix`: an OCI registry at `host`, with packages at `prefix/<namespace>/<name>`.
    /// - `host`: a registry whose metadata is fetched from `host`, falling back to OCI at `host`.
    pub fn explicit(gpa: Allocator, base: *const Config, namespace: []const u8, registry: []const u8) error{ OutOfMemory, InvalidReference }!Config {
        var self: Config = .empty(gpa);
        errdefer self.deinit();
        const a = self.arena.allocator();
        const host, const prefix = if (std.mem.findScalar(u8, registry, '/')) |slash|
            .{ registry[0..slash], registry[slash + 1 ..] }
        else
            .{ registry, null };
        if (!isValidRegistry(host) or (prefix != null and !isValidPrefix(prefix.?))) return error.InvalidReference;

        const mapping: Mapping = if (prefix) |p| .{
            .registry = try a.dupe(u8, host),
            .metadata = .{
                .preferred_protocol = "oci",
                .oci_registry = try a.dupe(u8, host),
                .oci_namespace_prefix = try std.fmt.allocPrint(a, "{s}/", .{std.mem.trimEnd(u8, p, "/")}),
            },
        } else .{ .registry = try a.dupe(u8, host) };
        try self.namespace_registries.put(a, try a.dupe(u8, namespace), mapping);
        if (base.registries.get(host)) |config| try self.registries.put(a, mapping.registry, try dupeRegistryConfig(a, config));
        return self;
    }
};

fn dupeRegistryConfig(a: Allocator, config: RegistryConfig) Allocator.Error!RegistryConfig {
    var copy = config;
    inline for (.{ "default_backend", "oci_protocol", "local_root" }) |field| {
        if (@field(config, field)) |v| @field(copy, field) = try a.dupe(u8, v);
    }
    if (config.oci_auth) |auth| copy.oci_auth = .{ .username = try a.dupe(u8, auth.username), .password = try a.dupe(u8, auth.password) };
    return copy;
}

/// One config file being merged, with why it's invalid if it is.
const Parse = struct {
    a: Allocator,
    reason: []const u8 = "",

    fn invalid(p: *Parse, reason: []const u8) error{Invalid} {
        p.reason = reason;
        return error.Invalid;
    }

    fn mergeTable(p: *Parse, self: *Config, root: *toml.Table) (Allocator.Error || error{Invalid})!void {
        const a = p.a;
        var it = root.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "default_registry")) {
                self.default_registry = try a.dupe(u8, try p.string(value, "default_registry must be a string"));
            } else if (std.mem.eql(u8, key, "namespace_registries")) {
                var namespaces = (try p.table(value, "namespace_registries must be a table")).iterator();
                while (namespaces.next()) |ns| {
                    try self.namespace_registries.put(a, try a.dupe(u8, ns.key_ptr.*), try p.parseMapping(ns.value_ptr.*));
                }
            } else if (std.mem.eql(u8, key, "registry")) {
                var registries = (try p.table(value, "registry must be a table")).iterator();
                while (registries.next()) |reg| {
                    const config = try p.parseRegistryConfig(reg.value_ptr.*);
                    const slot = try self.registries.getOrPut(a, try a.dupe(u8, reg.key_ptr.*));
                    if (slot.found_existing) slot.value_ptr.merge(config) else slot.value_ptr.* = config;
                }
            } else if (std.mem.eql(u8, key, "package_registry_overrides")) {
                // Not supported, as doup has `DoupRepoPlugin.registry` for that.
            } else {
                return p.invalid("it has an unknown key");
            }
        }
    }

    fn string(p: *Parse, value: toml.Value, reason: []const u8) error{Invalid}![]const u8 {
        return if (value == .string) value.string else p.invalid(reason);
    }

    fn table(p: *Parse, value: toml.Value, reason: []const u8) error{Invalid}!*toml.Table {
        return if (value == .table) value.table else p.invalid(reason);
    }

    fn parseMapping(p: *Parse, value: toml.Value) (Allocator.Error || error{Invalid})!Mapping {
        const a = p.a;
        if (value == .string) return .{ .registry = try a.dupe(u8, value.string) };
        const t = try p.table(value, "a namespace must map to a registry name or a table");
        const registry = try p.string(t.get("registry") orelse return p.invalid("a namespace's table needs a registry"), "a namespace's registry must be a string");
        var mapping: Mapping = .{ .registry = try a.dupe(u8, registry) };
        if (t.get("metadata")) |meta_value| {
            // Converted to JSON, so it's read the same way as fetched metadata.
            var json: std.Io.Writer.Allocating = .init(a);
            Parse.tomlToJson(&json.writer, meta_value) catch return error.OutOfMemory;
            mapping.metadata = Metadata.parseJson(a, json.written()) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidConfig => return p.invalid("a namespace's metadata is invalid"),
            };
        }
        return mapping;
    }

    pub fn tomlToJson(w: *std.Io.Writer, value: toml.Value) std.Io.Writer.Error!void {
        switch (value) {
            .string => |s| try std.json.Stringify.encodeJsonString(s, .{}, w),
            .integer => |i| try w.print("{d}", .{i}),
            .float => |f| try w.print("{d}", .{f}),
            .boolean => |b| try w.writeAll(if (b) "true" else "false"),
            .array => |items| {
                try w.writeByte('[');
                for (items.items, 0..) |item, i| {
                    if (i > 0) try w.writeByte(',');
                    try tomlToJson(w, item);
                }
                try w.writeByte(']');
            },
            .table => |t| {
                try w.writeByte('{');
                var it = t.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!first) try w.writeByte(',');
                    first = false;
                    try std.json.Stringify.encodeJsonString(entry.key_ptr.*, .{}, w);
                    try w.writeByte(':');
                    try tomlToJson(w, entry.value_ptr.*);
                }
                try w.writeByte('}');
            },
            else => try w.writeAll("null"),
        }
    }

    fn parseRegistryConfig(p: *Parse, value: toml.Value) (Allocator.Error || error{Invalid})!RegistryConfig {
        const a = p.a;
        const t = try p.table(value, "a registry's config must be a table");
        var config: RegistryConfig = .{};
        var it = t.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.eql(u8, key, "default") or std.mem.eql(u8, key, "type")) {
                config.default_backend = try a.dupe(u8, try p.string(entry.value_ptr.*, "a registry's default backend must be a string"));
            } else if (std.mem.eql(u8, key, "oci")) {
                const oci = try p.table(entry.value_ptr.*, "a registry's oci config must be a table");
                if (oci.get("protocol")) |protocol| config.oci_protocol = try a.dupe(u8, try p.string(protocol, "an oci protocol must be a string"));
                if (oci.get("auth")) |auth| config.oci_auth = try p.parseAuth(auth);
            } else if (std.mem.eql(u8, key, "local")) {
                const local = try p.table(entry.value_ptr.*, "a registry's local config must be a table");
                const root = local.get("root") orelse return p.invalid("a local registry needs a root");
                config.local_root = try a.dupe(u8, try p.string(root, "a local registry's root must be a string"));
            }
            // Other backends' settings (eg: warg) are of no use to doup.
        }
        return config;
    }

    fn parseAuth(p: *Parse, value: toml.Value) (Allocator.Error || error{Invalid})!Basic {
        const a = p.a;
        if (value == .string) {
            const decoder = std.base64.standard.Decoder;
            const len = decoder.calcSizeForSlice(value.string) catch return p.invalid("an oci auth string must be base64");
            const decoded = try a.alloc(u8, len);
            decoder.decode(decoded, value.string) catch return p.invalid("an oci auth string must be base64");
            const colon = std.mem.findScalar(u8, decoded, ':') orelse return p.invalid("an oci auth string must be base64 of user:password");
            return .{ .username = decoded[0..colon], .password = decoded[colon + 1 ..] };
        }
        const t = try p.table(value, "an oci auth must be a string or a table");
        return .{
            .username = try a.dupe(u8, try p.string(t.get("username") orelse return p.invalid("an oci auth needs a username"), "an oci username must be a string")),
            .password = try a.dupe(u8, try p.string(t.get("password") orelse return p.invalid("an oci auth needs a password"), "an oci password must be a string")),
        };
    }
};

/// `host` or `host:port`.
pub fn isValidRegistry(host: []const u8) bool {
    if (host.len == 0) return false;
    for (host) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == ':' or c == '_')) return false;
    return host[0] != ':' and host[host.len - 1] != ':';
}

fn isValidPrefix(prefix: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, prefix, "/");
    if (trimmed.len == 0) return false;
    for (trimmed) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.' or c == '-' or c == '_' or c == '/')) return false;
    return true;
}

/// wkg's global config: `<the OS's config dir>/wasm-pkg/config.toml`, eg: `~/.config/wasm-pkg/config.toml`.
pub fn globalConfigPath(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    const config_dir = if (builtin.os.tag == .windows)
        env.get("APPDATA") orelse return null
    else if (nonEmpty(env.get("XDG_CONFIG_HOME"))) |dir|
        dir
    else
        try std.fs.path.join(arena, &.{ nonEmpty(env.get("HOME")) orelse return null, ".config" });
    return try std.fs.path.join(arena, &.{ config_dir, "wasm-pkg", "config.toml" });
}

/// The config for packages without a `registry` of their own. In order, later sources winning: wasm-pkg's defaults,
/// doup's built-in namespace (`builtin_toml`), the user's global wkg config & the file named by `WKG_CONFIG_FILE`, so
/// users can still redirect (eg: mirror) any namespace.
pub fn loadDefault(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, diag: ?*Diagnostics) Error!Config {
    var config: Config = try .init(gpa);
    errdefer config.deinit();
    try config.mergeToml(builtin_toml, "<built in>", diag);
    if (try globalConfigPath(config.arena.allocator(), env)) |path| try config.mergeFile(io, path, true, diag);
    if (nonEmpty(env.get(config_file_env))) |path| try config.mergeFile(io, path, false, diag);
    return config;
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

const testing = std.testing;

test "the built in config maps the doup namespace to ghcr.io" {
    var config: Config = try .init(testing.allocator);
    defer config.deinit();
    try config.mergeToml(builtin_toml, "<built in>", null);
    const mapping = config.resolve("doup").?;
    try testing.expectEqualStrings("doup", mapping.registry);
    try testing.expectEqualStrings("oci", mapping.metadata.?.protocol().?);
    try testing.expectEqualStrings("ghcr.io", mapping.metadata.?.oci_registry.?);
    try testing.expectEqualStrings("brad-jones/", mapping.metadata.?.oci_namespace_prefix.?);
    try testing.expectEqualStrings("wasi.dev", config.resolve("wasi").?.registry);
    try testing.expectEqual(null, config.resolve("acme"));
}

test "later configs win, & registry settings merge" {
    var config: Config = try .init(testing.allocator);
    defer config.deinit();
    try config.mergeToml(
        \\default_registry = "example.com"
        \\[namespace_registries]
        \\acme = "acme.dev"
        \\[registry."ghcr.io".oci]
        \\auth = { username = "me", password = "secret" }
        \\[registry."local.test"]
        \\default = "local"
        \\[registry."local.test".local]
        \\root = "/tmp/registry"
    , "a.toml", null);
    try config.mergeToml(
        \\[namespace_registries]
        \\acme = "mirror.acme.dev"
        \\[registry."ghcr.io".oci]
        \\protocol = "http"
        \\[registry."ghcr.io".warg]
        \\anything = 1
    , "b.toml", null);
    try testing.expectEqualStrings("mirror.acme.dev", config.resolve("acme").?.registry);
    try testing.expectEqualStrings("example.com", config.resolve("other").?.registry);
    const ghcr = config.registryConfig("ghcr.io");
    try testing.expectEqualStrings("me", ghcr.oci_auth.?.username);
    try testing.expectEqualStrings("http", ghcr.oci_protocol.?);
    try testing.expectEqualStrings("oci", ghcr.backend().?);
    try testing.expectEqualStrings("/tmp/registry", config.registryConfig("local.test").local_root.?);
    try testing.expectEqualStrings("local", config.registryConfig("local.test").backend().?);

    // base64 user:pass, as wkg also takes.
    try config.mergeToml(
        \\[registry."x.io".oci]
        \\auth = "dXNlcjpwYXNz"
    , "c.toml", null);
    try testing.expectEqualStrings("pass", config.registryConfig("x.io").oci_auth.?.password);
}

test "invalid configs say where" {
    var config: Config = try .init(testing.allocator);
    defer config.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidConfig, config.mergeToml("[namespace_registries\n", "bad.toml", &diag));
    try testing.expectEqualStrings("bad.toml", diag.detail.path.?);
    try testing.expectError(error.InvalidConfig, config.mergeToml("unknown = 1", "bad.toml", &diag));
    try testing.expectError(error.InvalidConfig, config.mergeToml("[namespace_registries]\nx = { other = \"y\" }", "bad.toml", &diag));
    try testing.expectEqualStrings("a namespace's table needs a registry", diag.detail.message.?);
}

test "explicit registries map only the package's namespace" {
    var base: Config = try .init(testing.allocator);
    defer base.deinit();
    try base.mergeToml(builtin_toml ++ "\n[registry.\"ghcr.io\".oci]\nauth = { username = \"u\", password = \"p\" }", "base", null);

    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "ghcr.io/acme", "ghcr.io", "acme/" },
        .{ "localhost:5000/a/b", "localhost:5000", "a/b/" },
        .{ "wa.dev", "wa.dev", null },
    };
    for (cases) |case| {
        var config = try Config.explicit(testing.allocator, &base, "doup", case[0]);
        defer config.deinit();
        const mapping = config.resolve("doup").?;
        try testing.expectEqualStrings(case[1], mapping.registry);
        if (case[2]) |prefix| {
            try testing.expectEqualStrings(prefix, mapping.metadata.?.oci_namespace_prefix.?);
            try testing.expectEqualStrings(case[1], mapping.metadata.?.oci_registry.?);
        } else try testing.expectEqual(null, mapping.metadata);
        try testing.expectEqual(null, config.resolve("other"));
    }
    var ghcr = try Config.explicit(testing.allocator, &base, "doup", "ghcr.io/acme");
    defer ghcr.deinit();
    try testing.expectEqualStrings("u", ghcr.registryConfig("ghcr.io").oci_auth.?.username);

    try testing.expectError(error.InvalidReference, Config.explicit(testing.allocator, &base, "doup", "not a host"));
    try testing.expectError(error.InvalidReference, Config.explicit(testing.allocator, &base, "doup", "ghcr.io/"));
}

test "registry metadata is read in both its forms" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const current = try Metadata.parseJson(a, "{\"preferredProtocol\":\"oci\",\"oci\":{\"registry\":\"ghcr.io\",\"namespacePrefix\":\"webassembly/\"},\"warg\":{\"url\":\"x\"}}");
    try testing.expectEqualStrings("oci", current.protocol().?);
    try testing.expectEqualStrings("webassembly/", current.oci_namespace_prefix.?);
    const legacy = try Metadata.parseJson(a, "{\"ociRegistry\":\"ghcr.io\",\"ociNamespacePrefix\":\"bytecodealliance/\"}");
    try testing.expectEqualStrings("oci", legacy.protocol().?);
    const warg = try Metadata.parseJson(a, "{\"warg\":{\"url\":\"https://x\"}}");
    try testing.expectEqualStrings("warg", warg.protocol().?);
    try testing.expectError(error.InvalidConfig, Metadata.parseJson(a, "[]"));
}

test "the global config is in the OS's config dir" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    try env.put("HOME", "/home/me");
    try testing.expectEqualStrings("/home/me/.config/wasm-pkg/config.toml", (try globalConfigPath(arena.allocator(), &env)).?);
    try env.put("XDG_CONFIG_HOME", "/xdg");
    try testing.expectEqualStrings("/xdg/wasm-pkg/config.toml", (try globalConfigPath(arena.allocator(), &env)).?);
}
