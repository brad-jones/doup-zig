//! Every way loading, validating or saving a doup config can fail: an `Error` code, plus the details, in an optional
//! `Diagnostics` (in the spirit of `std.json.Diagnostics`).
//!
//! Neither ever holds a config value, which may be a (resolved) secret: details name where something is (a file path,
//! a JSON pointer, an env var name) & why, but never what was there.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The current dir could not be determined.
    CurrentDir,
    /// A config file could not be read.
    ReadConfig,
    /// A config file could not be written.
    WriteConfig,
    /// A config file's extension is none of `.json`, `.yaml` or `.yml`.
    UnsupportedExtension,
    /// `save` was called on a config that was not read from a file.
    NoSource,
    /// The text is not JSON.
    ParseJson,
    /// The text is not YAML.
    ParseYaml,
    /// The config does not match its JSON schema, see `SchemaViolation`.
    SchemaViolation,
    /// The config matched its schema but could not be turned into its Zig type. A bug, as the schema should rule
    /// out everything that can't be.
    Deserialize,
    /// An SSH key file could not be read.
    ReadSshKey,
    /// An env var named like a config override is not a valid config path.
    InvalidEnvVar,
    /// A `${env:NAME}` reference names a var that is not set & has no default.
    UnsetEnvVar,
    /// A `${env:...}` or `${secret:...}` reference is malformed.
    InvalidInterpolation,
    /// A `${env:NAME}` reference names a var that may not be referenced & has no default.
    EnvVarNotAllowed,
    /// A `key_path` was found in none of the places it was looked for.
    SshKeyNotFound,
    /// An SSH key is not an OpenSSH private key.
    InvalidSshKey,
    /// An SSH key is protected by a passphrase.
    EncryptedSshKey,
    /// A plugin's version is not a valid semver range.
    InvalidVersionRequirement,
    /// A lock file could not be read.
    ReadLock,
    /// A lock file could not be written.
    WriteLock,
    /// A lock file is not valid TOML, or not shaped like a lock file.
    ParseLock,
    /// A lock file was written by a newer doup.
    UnsupportedLockVersion,
    /// A plugin references a secret the bot config doesn't have.
    UnknownSecret,
    /// A plugin with `network: false` references secrets.
    SecretsNeedNetwork,
    /// A plugin references a secret minted with OIDC, but the proxy is disabled.
    OidcNeedsProxy,
    /// A network rule is invalid.
    InvalidNetworkRule,
    OutOfMemory,
};

/// Where a config does not match its schema. Says where (a JSON pointer) but never the offending value.
pub const SchemaViolation = struct {
    /// The JSON pointer of the value that violates the schema, eg: `/repos/0/auth`. Empty for the whole config.
    pointer: []const u8,
    message: []const u8,
};

/// The details of the most recent failure, owned by the `Diagnostics`.
pub const Detail = union(enum) {
    none,
    /// The file involved (`ReadConfig`, `WriteConfig`, `UnsupportedExtension`, `ReadSshKey`, `ReadLock`,
    /// `WriteLock`) & the underlying error, if any.
    path: struct { path: []const u8, cause: ?anyerror = null },
    /// Why parsing failed (`ParseJson`, `ParseYaml`, `ParseLock`, `Deserialize`), eg: `2:4: bad indentation`.
    parse: struct { cause: []const u8 },
    schema: SchemaViolation,
    /// `InvalidEnvVar`.
    env_var: struct { name: []const u8 },
    /// `UnsetEnvVar` & `EnvVarNotAllowed`: the var & the JSON pointer of the value referencing it.
    env_ref: struct { name: []const u8, pointer: []const u8 },
    /// `InvalidInterpolation`.
    interpolation: struct { pointer: []const u8, reason: []const u8 },
    /// `SshKeyNotFound`: the `key_path` as written & every place it was looked for, in order.
    ssh_key_not_found: struct { path: []const u8, searched: []const []const u8 },
    /// `InvalidSshKey` & `EncryptedSshKey`: where the key was read from, `null` for an inline key.
    ssh_key: struct { path: ?[]const u8, reason: ?[]const u8 = null },
    /// `InvalidVersionRequirement` & `SecretsNeedNetwork`: the plugin's `use`.
    plugin: struct { plugin: []const u8 },
    /// `UnsupportedLockVersion`.
    lock_version: struct { version: i64 },
    /// `UnknownSecret` (with the pointer of the reference) & `OidcNeedsProxy`.
    secret: struct { name: []const u8, plugin: []const u8, pointer: ?[]const u8 = null },
    /// `InvalidNetworkRule`: the rule's JSON pointer, the rule as written (never a secret) & why it is invalid.
    network_rule: struct { pointer: []const u8, rule: []const u8, reason: []const u8 },
};

/// Pass one to any function taking `?*Diagnostics` to learn why it failed. Render it with `{f}`.
///
/// ```zig
/// var diag: Diagnostics = .init(gpa);
/// defer diag.deinit();
/// const loaded = DoupBotConfigFile.load(ctx, .{ .diagnostics = &diag }) catch |err| {
///     std.log.err("{f}", .{diag});
///     return err;
/// };
/// ```
pub const Diagnostics = struct {
    arena: std.heap.ArenaAllocator,

    /// The error the details are about.
    err: ?anyerror = null,

    /// The config or lock file being read when the error happened, if any.
    file: ?[]const u8 = null,

    detail: Detail = .none,

    pub fn init(gpa: Allocator) Diagnostics {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(self: *Diagnostics) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Forgets the details of any previous failure.
    pub fn reset(self: *Diagnostics) void {
        _ = self.arena.reset(.retain_capacity);
        self.err = null;
        self.file = null;
        self.detail = .none;
    }

    pub fn format(self: Diagnostics, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        const err = self.err orelse return writer.writeAll("no error");
        if (self.file) |file| {
            if (err != error.ReadConfig and err != error.ReadLock) try writer.print("invalid file '{s}': ", .{file});
        }
        try writeMessage(writer, err, self.detail);
    }
};

fn writeMessage(w: *std.Io.Writer, err: anyerror, detail: Detail) std.Io.Writer.Error!void {
    switch (err) {
        error.CurrentDir => try w.writeAll("failed to determine the current directory"),
        error.ReadConfig => try w.print("failed to read config file '{s}'", .{pathOf(detail)}),
        error.WriteConfig => try w.print("failed to write config file '{s}'", .{pathOf(detail)}),
        error.UnsupportedExtension => try w.print("unsupported config file extension: '{s}'", .{pathOf(detail)}),
        error.NoSource => try w.writeAll("config has no source path; use toFile instead"),
        error.ParseJson => try w.writeAll("failed to parse config as JSON"),
        error.ParseYaml => try w.writeAll("failed to parse config as YAML"),
        error.SchemaViolation => {
            try w.writeAll("config does not match its schema");
            if (detail == .schema) {
                try w.print(": {s}", .{detail.schema.message});
                if (detail.schema.pointer.len > 0) try w.print(" (at '{s}')", .{detail.schema.pointer});
            }
            return;
        },
        error.Deserialize => try w.writeAll("config matched its schema but could not be deserialized"),
        error.ReadSshKey => try w.print("failed to read key '{s}'", .{pathOf(detail)}),
        error.InvalidEnvVar => try w.print(
            "env var '{s}' is not a valid config path: segments are separated by `__` and must not be empty, or start or end with `_`",
            .{if (detail == .env_var) detail.env_var.name else "?"},
        ),
        error.UnsetEnvVar => if (detail == .env_ref) try w.print(
            "env var '{s}' is not set, it is referenced by the config at '{s}' (use `${{env:{s}:-default}}` to make it optional)",
            .{ detail.env_ref.name, detail.env_ref.pointer, detail.env_ref.name },
        ) else try w.writeAll("an env var referenced by the config is not set"),
        error.InvalidInterpolation => if (detail == .interpolation) try w.print(
            "invalid env var reference in the config at '{s}': {s}",
            .{ detail.interpolation.pointer, detail.interpolation.reason },
        ) else try w.writeAll("invalid env var reference in the config"),
        error.EnvVarNotAllowed => if (detail == .env_ref) try w.print(
            "env var '{s}' may not be referenced by the config at '{s}' (for a repo config, the bot config's `repo_env` must allow it)",
            .{ detail.env_ref.name, detail.env_ref.pointer },
        ) else try w.writeAll("an env var referenced by the config may not be referenced"),
        error.SshKeyNotFound => if (detail == .ssh_key_not_found) {
            try w.print("key file '{s}' not found, looked for ", .{detail.ssh_key_not_found.path});
            for (detail.ssh_key_not_found.searched, 0..) |path, i| {
                if (i > 0) try w.writeAll(" and ");
                try w.print("'{s}'", .{path});
            }
            return;
        } else try w.writeAll("key file not found"),
        error.InvalidSshKey, error.EncryptedSshKey => {
            const key = if (detail == .ssh_key) detail.ssh_key else @as(@FieldType(Detail, "ssh_key"), .{ .path = null });
            if (key.path) |path| try w.print("key file '{s}'", .{path}) else try w.writeAll("key");
            if (err == error.EncryptedSshKey) return w.writeAll(" must not be protected by a passphrase");
            try w.writeAll(" is not a valid OpenSSH private key");
            if (key.reason) |reason| try w.print(": {s}", .{reason});
            return;
        },
        error.InvalidVersionRequirement => try w.print(
            "plugin '{s}' does not have a valid semver version requirement",
            .{if (detail == .plugin) detail.plugin.plugin else "?"},
        ),
        error.ReadLock => try w.print("failed to read lock file '{s}'", .{pathOf(detail)}),
        error.WriteLock => try w.print("failed to write lock file '{s}'", .{pathOf(detail)}),
        error.ParseLock => try w.writeAll("failed to parse lock file"),
        error.UnsupportedLockVersion => try w.print(
            "lock file version {d} is not supported, it was probably written by a newer doup",
            .{if (detail == .lock_version) detail.lock_version.version else 0},
        ),
        error.UnknownSecret => if (detail == .secret) try w.print(
            "secret '{s}', referenced by plugin '{s}' at '{s}', is not one of the bot config's `secrets`",
            .{ detail.secret.name, detail.secret.plugin, detail.secret.pointer orelse "" },
        ) else try w.writeAll("a referenced secret is not one of the bot config's `secrets`"),
        error.SecretsNeedNetwork => try w.print(
            "plugin '{s}' references secrets, so it needs network access, but its `network` is false",
            .{if (detail == .plugin) detail.plugin.plugin else "?"},
        ),
        error.OidcNeedsProxy => if (detail == .secret) try w.print(
            "plugin '{s}' references secret '{s}', which is minted by doup's proxy with OIDC, but the proxy is disabled",
            .{ detail.secret.plugin, detail.secret.name },
        ) else try w.writeAll("an OIDC secret needs doup's proxy, but the proxy is disabled"),
        error.InvalidNetworkRule => if (detail == .network_rule) try w.print(
            "invalid network rule in the config at '{s}': {s}: {s}",
            .{ detail.network_rule.pointer, detail.network_rule.rule, detail.network_rule.reason },
        ) else try w.writeAll("invalid network rule in the config"),
        else => try w.writeAll(@errorName(err)),
    }
    switch (detail) {
        .path => |path| if (path.cause) |cause| try w.print(": {s}", .{@errorName(cause)}),
        .parse => |parse| try w.print(": {s}", .{parse.cause}),
        else => {},
    }
}

fn pathOf(detail: Detail) []const u8 {
    return if (detail == .path) detail.path.path else "?";
}

/// Records `detail` in `diag`, if given, & returns `err` for the caller to return.
/// Every string in `detail` is copied, so it may point at memory about to be freed.
pub fn fail(diag: ?*Diagnostics, err: anytype, detail: Detail) @TypeOf(err) {
    const d = diag orelse return err;
    d.err = err;
    d.detail = dupe(d.arena.allocator(), detail) catch .none;
    return err;
}

/// Records that the failure in `diag` happened while reading `file`, unless one is already recorded.
pub fn inFile(diag: ?*Diagnostics, file: []const u8) void {
    const d = diag orelse return;
    if (d.file == null) d.file = d.arena.allocator().dupe(u8, file) catch null;
}

/// Deep copies every string in `value`.
fn dupe(allocator: Allocator, value: anytype) Allocator.Error!@TypeOf(value) {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional and @typeInfo(@typeInfo(T).optional.child) == .error_set) return value;
    switch (@typeInfo(T)) {
        .pointer => |info| {
            if (info.size != .slice) return value;
            if (info.child == u8) return allocator.dupe(u8, value);
            const out = try allocator.alloc(info.child, value.len);
            for (value, out) |item, *slot| slot.* = try dupe(allocator, item);
            return out;
        },
        .optional => return if (value) |inner| try dupe(allocator, inner) else null,
        .@"struct" => |info| {
            var out = value;
            inline for (info.field_names) |name| @field(out, name) = try dupe(allocator, @field(value, name));
            return out;
        },
        .@"union" => switch (value) {
            inline else => |payload, tag| return @unionInit(T, @tagName(tag), try dupe(allocator, payload)),
        },
        else => return value,
    }
}

const testing = std.testing;

fn expectMessage(expected: []const u8, diag: Diagnostics) !void {
    var buf: [512]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{diag}));
}

test "details are copied and rendered" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    var name = "TOKEN".*;
    const err = fail(&diag, error.UnsetEnvVar, .{ .env_ref = .{ .name = &name, .pointer = "/with/a" } });
    try testing.expectEqual(error.UnsetEnvVar, err);
    name[0] = 'X';
    try expectMessage(
        "env var 'TOKEN' is not set, it is referenced by the config at '/with/a' (use `${env:TOKEN:-default}` to make it optional)",
        diag,
    );

    inFile(&diag, "doup.yaml");
    try expectMessage("invalid file 'doup.yaml': env var 'TOKEN' is not set, it is referenced by the config at '/with/a' (use `${env:TOKEN:-default}` to make it optional)", diag);
}

test "messages include their cause and where" {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();

    try testing.expectEqual(error.SchemaViolation, fail(&diag, error.SchemaViolation, .{ .schema = .{ .pointer = "/repos/0/auth", .message = "value must match exactly one schema in oneOf" } }));
    try expectMessage("config does not match its schema: value must match exactly one schema in oneOf (at '/repos/0/auth')", diag);

    diag.reset();
    try testing.expectEqual(error.SshKeyNotFound, fail(&diag, error.SshKeyNotFound, .{ .ssh_key_not_found = .{ .path = "k", .searched = &.{ "/a/k", "k" } } }));
    try expectMessage("key file 'k' not found, looked for '/a/k' and 'k'", diag);

    diag.reset();
    try testing.expectEqual(error.ReadConfig, fail(&diag, error.ReadConfig, .{ .path = .{ .path = "doup.yaml", .cause = error.AccessDenied } }));
    inFile(&diag, "doup.yaml");
    try expectMessage("failed to read config file 'doup.yaml': AccessDenied", diag);

    diag.reset();
    try testing.expectEqual(error.EncryptedSshKey, fail(&diag, error.EncryptedSshKey, .{ .ssh_key = .{ .path = null } }));
    try expectMessage("key must not be protected by a passphrase", diag);
}

test "no diagnostics is fine" {
    try testing.expectEqual(error.NoSource, fail(null, error.NoSource, .none));
}
