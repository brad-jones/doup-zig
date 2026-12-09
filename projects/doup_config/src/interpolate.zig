//! Resolves `${env:NAME}` references in a config's string values against environment variables.
//!
//! - `${env:NAME}` is replaced by the value of `NAME`. It is an error for `NAME` to be unset.
//! - `${env:NAME:-default}` falls back to `default` when `NAME` is unset or empty, as in a POSIX shell.
//!   The default is taken literally & ends at the first `}`.
//! - `$${env:` gives a literal `${env:`, for a value that must contain that text.
//!
//! `NAME` must match `[A-Za-z_][A-Za-z0-9_]*`. Anything else starting with `${` (eg: `${{ x }}` or `${FOO}`) is left
//! as it is, so other templating passes through untouched. A reference may appear anywhere in a string, any number of
//! times. Only values are resolved, never object keys.
//!
//! Resolution is a single pass, so a variable's value is never itself scanned for references.
//!
//! Which vars may be referenced can be restricted, see `EnvPolicy`. A reference to a var that is not allowed is
//! treated as unset when it has a default, & is otherwise an error, so the var is never read.
//!
//! The repo config's `with` may also reference the bot config's secrets as `${secret:NAME}`, see `replaceSecretRefs`.
//! These are never resolved here, & `${secret:` in the value of an env var is escaped as it's inserted (to
//! `$${secret:`), so an env var can never smuggle in a secret reference. `$${secret:` gives a literal `${secret:`.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;
const Error = errors.Error;

/// Decides which env vars a config may reference, eg: a repo config may only reference the vars its bot config's
/// `repo_env` allows. A var that is not allowed is never read.
pub const EnvPolicy = struct {
    context: ?*const anyopaque = null,
    allowsFn: ?*const fn (context: ?*const anyopaque, name: []const u8) bool = null,

    /// Every var may be referenced.
    pub const allow_any: EnvPolicy = .{};

    pub fn allows(self: EnvPolicy, name: []const u8) bool {
        const f = self.allowsFn orelse return true;
        return f(self.context, name);
    }
};

/// Where `${env:...}` references are resolved from.
pub const Vars = struct {
    env: *const std.process.Environ.Map,
    policy: EnvPolicy = .allow_any,
};

const open = "${env:";
const escaped_open = "$${env:";
const secret_open = "${secret:";
const escaped_secret_open = "$${secret:";

/// Whether `text` uses the interpolation syntax at all, escaped or not.
pub fn hasRefs(text: []const u8) bool {
    return std.mem.indexOf(u8, text, open) != null;
}

/// Replaces every reference in every string value of `value`, looking vars up in `vars`. With `escape_secret_refs`,
/// `${secret:` in a var's value is escaped, see the module docs.
///
/// Fails with `UnsetEnvVar` for a reference to an unset var that has no default, `EnvVarNotAllowed` for one to a var
/// that may not be referenced & has no default, or `InvalidInterpolation` for a malformed reference.
pub fn resolve(arena: Allocator, value: *json.Value, vars: Vars, escape_secret_refs: bool, diag: ?*Diagnostics) Error!void {
    var walker: Walker(EnvRenderer) = .{
        .arena = arena,
        .diag = diag,
        .renderer = .{ .vars = vars, .escape_secret_refs = escape_secret_refs },
    };
    try walker.walk(value);
}

/// Checks every reference in `value` is well formed, without resolving any of them.
pub fn check(arena: Allocator, value: json.Value, diag: ?*Diagnostics) Error!void {
    var copy = value;
    var walker: Walker(EnvRenderer) = .{ .arena = arena, .diag = diag, .renderer = .{ .vars = null }, .dry_run = true };
    try walker.walk(&copy);
}

/// Replaces every `${secret:NAME}` reference in every string value of `value` with what `replacer.replace(name,
/// pointer)` returns, `pointer` being the JSON pointer of the string holding it. `$${secret:` gives a literal
/// `${secret:`. `pointer` is the JSON pointer of `value` itself, prefixed to that of each string in it.
///
/// Fails with `InvalidInterpolation` for a malformed reference, or whatever `replacer` fails with.
pub fn replaceSecretRefs(arena: Allocator, value: *json.Value, pointer: []const u8, replacer: anytype, diag: ?*Diagnostics) Error!void {
    var walker: Walker(SecretRenderer(@TypeOf(replacer))) = .{
        .arena = arena,
        .diag = diag,
        .renderer = .{ .replacer = replacer },
    };
    try walker.pointer.appendSlice(arena, pointer);
    try walker.walk(value);
}

/// Checks every `${secret:NAME}` reference in `value` is well formed, without replacing any of them.
pub fn checkSecretRefs(arena: Allocator, value: json.Value, pointer: []const u8, diag: ?*Diagnostics) Error!void {
    var copy = value;
    var walker: Walker(SecretRenderer(NoReplacer)) = .{
        .arena = arena,
        .diag = diag,
        .renderer = .{ .replacer = .{} },
        .dry_run = true,
    };
    try walker.pointer.appendSlice(arena, pointer);
    try walker.walk(&copy);
}

const NoReplacer = struct {
    fn replace(_: NoReplacer, _: []const u8, _: []const u8) Error![]const u8 {
        return "";
    }
};

/// Whether `name` may name a secret: snake_case, like every other key.
pub fn isValidSecretName(name: []const u8) bool {
    if (name.len == 0 or !std.ascii.isLower(name[0])) return false;
    for (name[1..]) |b| if (!std.ascii.isLower(b) and !std.ascii.isDigit(b) and b != '_') return false;
    return true;
}

fn isValidName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |b| if (!std.ascii.isAlphanumeric(b) and b != '_') return false;
    return true;
}

/// Visits every string in a value, replacing it with what `Renderer.render` returns, if anything.
fn Walker(comptime Renderer: type) type {
    return struct {
        const Self = @This();

        arena: Allocator,
        diag: ?*Diagnostics,
        renderer: Renderer,
        /// Leaves the strings as they are, only checking them.
        dry_run: bool = false,
        /// The JSON pointer of the value being visited.
        pointer: std.ArrayList(u8) = .empty,

        fn walk(self: *Self, value: *json.Value) Error!void {
            switch (value.*) {
                .string => |text| {
                    if (try self.renderer.render(self, text)) |rendered| {
                        if (!self.dry_run) value.* = .{ .string = rendered };
                    }
                },
                .array => |items| for (items.items, 0..) |*item, index| {
                    const len = self.pointer.items.len;
                    try self.pointer.print(self.arena, "/{d}", .{index});
                    try self.walk(item);
                    self.pointer.shrinkRetainingCapacity(len);
                },
                .object => |entries| {
                    var it = entries.iterator();
                    while (it.next()) |entry| {
                        const len = self.pointer.items.len;
                        try self.pointer.append(self.arena, '/');
                        try appendEscaped(self.arena, &self.pointer, entry.key_ptr.*);
                        try self.walk(entry.value_ptr);
                        self.pointer.shrinkRetainingCapacity(len);
                    }
                },
                else => {},
            }
        }

        fn fail(self: *Self, err: Error, detail: errors.Detail) Error {
            return errors.fail(self.diag, err, detail);
        }

        fn invalid(self: *Self, reason: []const u8) Error {
            return self.fail(error.InvalidInterpolation, .{ .interpolation = .{ .pointer = self.pointer.items, .reason = reason } });
        }
    };
}

/// Appends `segment` escaped as per RFC 6901.
fn appendEscaped(arena: Allocator, out: *std.ArrayList(u8), segment: []const u8) Allocator.Error!void {
    for (segment) |b| switch (b) {
        '~' => try out.appendSlice(arena, "~0"),
        '/' => try out.appendSlice(arena, "~1"),
        else => try out.append(arena, b),
    };
}

/// Renders `${env:...}` references. Without `vars` every var counts as set to "", which checks the syntax only.
const EnvRenderer = struct {
    vars: ?Vars,
    escape_secret_refs: bool = false,

    /// The rendered text, `null` when it has no references & so is unchanged.
    fn render(self: EnvRenderer, walker: anytype, text: []const u8) Error!?[]const u8 {
        if (!hasRefs(text)) return null;

        var out: std.ArrayList(u8) = .empty;
        var rest = text;
        while (std.mem.indexOfScalar(u8, rest, '$')) |start| {
            try out.appendSlice(walker.arena, rest[0..start]);
            rest = rest[start..];
            if (std.mem.startsWith(u8, rest, escaped_open)) {
                try out.appendSlice(walker.arena, open);
                rest = rest[escaped_open.len..];
            } else if (std.mem.startsWith(u8, rest, open)) {
                const after = rest[open.len..];
                const end = std.mem.indexOfScalar(u8, after, '}') orelse
                    return walker.invalid("a `${env:` reference is missing its closing `}`");
                const body = after[0..end];
                const name, const default: ?[]const u8 = if (std.mem.indexOf(u8, body, ":-")) |sep|
                    .{ body[0..sep], body[sep + 2 ..] }
                else
                    .{ body, null };
                if (!isValidName(name)) return walker.invalid("a `${env:NAME}` reference needs a NAME matching `[A-Za-z_][A-Za-z0-9_]*`");

                const allowed = if (self.vars) |vars| vars.policy.allows(name) else true;
                const found: ?[]const u8 = if (self.vars) |vars| (if (allowed) vars.env.get(name) else null) else "";
                if (found != null and (default == null or found.?.len > 0)) {
                    if (self.escape_secret_refs) {
                        try out.appendSlice(walker.arena, try std.mem.replaceOwned(u8, walker.arena, found.?, secret_open, escaped_secret_open));
                    } else {
                        try out.appendSlice(walker.arena, found.?);
                    }
                } else if (default) |d| {
                    try out.appendSlice(walker.arena, d);
                } else {
                    const err: Error = if (allowed) error.UnsetEnvVar else error.EnvVarNotAllowed;
                    return walker.fail(err, .{ .env_ref = .{ .name = name, .pointer = walker.pointer.items } });
                }
                rest = after[end + 1 ..];
            } else {
                try out.append(walker.arena, '$');
                rest = rest[1..];
            }
        }
        try out.appendSlice(walker.arena, rest);
        return out.items;
    }
};

fn SecretRenderer(comptime Replacer: type) type {
    return struct {
        replacer: Replacer,

        /// The rendered text, `null` when it has no references & so is unchanged.
        fn render(self: @This(), walker: anytype, text: []const u8) Error!?[]const u8 {
            if (std.mem.indexOf(u8, text, secret_open) == null) return null;

            var out: std.ArrayList(u8) = .empty;
            var rest = text;
            while (std.mem.indexOfScalar(u8, rest, '$')) |start| {
                try out.appendSlice(walker.arena, rest[0..start]);
                rest = rest[start..];
                if (std.mem.startsWith(u8, rest, escaped_secret_open)) {
                    try out.appendSlice(walker.arena, secret_open);
                    rest = rest[escaped_secret_open.len..];
                } else if (std.mem.startsWith(u8, rest, secret_open)) {
                    const after = rest[secret_open.len..];
                    const end = std.mem.indexOfScalar(u8, after, '}') orelse
                        return walker.invalid("a `${secret:` reference is missing its closing `}`");
                    const name = after[0..end];
                    if (!isValidSecretName(name)) return walker.invalid("a `${secret:NAME}` reference needs a NAME matching `[a-z][a-z0-9_]*`");
                    try out.appendSlice(walker.arena, try self.replacer.replace(name, walker.pointer.items));
                    rest = after[end + 1 ..];
                } else {
                    try out.append(walker.arena, '$');
                    rest = rest[1..];
                }
            }
            try out.appendSlice(walker.arena, rest);
            return out.items;
        }
    };
}

const testing = std.testing;
const expectJson = @import("env.zig").expectJson;

const TestEnv = struct {
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,

    fn init() !*TestEnv {
        const self = try testing.allocator.create(TestEnv);
        self.* = .{ .arena = .init(testing.allocator), .env = .init(testing.allocator) };
        try self.env.put("TOKEN", "abc");
        try self.env.put("EMPTY", "");
        try self.env.put("SELF_REF", "${env:TOKEN}");
        try self.env.put("SECRET_REF", "x${secret:token}");
        return self;
    }

    fn deinit(self: *TestEnv) void {
        self.env.deinit();
        self.arena.deinit();
        testing.allocator.destroy(self);
    }

    fn parse(self: *TestEnv, text: []const u8) !json.Value {
        return json.parseFromSliceLeaky(json.Value, self.arena.allocator(), text, .{});
    }

    fn resolved(self: *TestEnv, text: []const u8, diag: ?*Diagnostics) !json.Value {
        var value = try self.parse(text);
        try resolve(self.arena.allocator(), &value, .{ .env = &self.env }, false, diag);
        return value;
    }
};

test "resolves references anywhere in any string value" {
    const t = try TestEnv.init();
    defer t.deinit();
    try expectJson(
        \\{"a":"abc","b":["x-abc-y",{"c":"abcabc"}],"${env:TOKEN}":1,"d":true}
    , try t.resolved(
        \\{"a":"${env:TOKEN}","b":["x-${env:TOKEN}-y",{"c":"${env:TOKEN}${env:TOKEN}"}],"${env:TOKEN}":1,"d":true}
    , null));
}

test "defaults apply when unset or empty" {
    const t = try TestEnv.init();
    defer t.deinit();
    for ([_][2][]const u8{
        .{ "\"${env:NOPE:-fallback}\"", "\"fallback\"" },
        .{ "\"${env:EMPTY:-fallback}\"", "\"fallback\"" },
        .{ "\"${env:TOKEN:-fallback}\"", "\"abc\"" },
        .{ "\"${env:NOPE:-}\"", "\"\"" },
        .{ "\"${env:NOPE:-a:-b}\"", "\"a:-b\"" },
        .{ "\"${env:EMPTY}\"", "\"\"" },
    }) |case| try expectJson(case[1], try t.resolved(case[0], null));
}

test "other dollar syntax is left alone" {
    const t = try TestEnv.init();
    defer t.deinit();
    for ([_][]const u8{ "${{ secrets.X }}", "${FOO}", "$env:FOO", "a$b", "$", "$$", "${ env:TOKEN}", "${ENV:TOKEN}" }) |text| {
        const quoted = try std.fmt.allocPrint(t.arena.allocator(), "\"{s}\"", .{text});
        try expectJson(quoted, try t.resolved(quoted, null));
    }
}

test "escaped references are literal" {
    const t = try TestEnv.init();
    defer t.deinit();
    try expectJson("\"${env:TOKEN} abc\"", try t.resolved("\"$${env:TOKEN} ${env:TOKEN}\"", null));
}

test "values are not rescanned" {
    const t = try TestEnv.init();
    defer t.deinit();
    try expectJson("\"${env:TOKEN}\"", try t.resolved("\"${env:SELF_REF}\"", null));
}

test "unset vars are an error naming where" {
    const t = try TestEnv.init();
    defer t.deinit();
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.UnsetEnvVar, t.resolved("{\"repos\":[{\"a/b~c\":\"${env:NOPE}\"}]}", &diag));
    try testing.expectEqualStrings("NOPE", diag.detail.env_ref.name);
    try testing.expectEqualStrings("/repos/0/a~1b~0c", diag.detail.env_ref.pointer);
}

test "malformed references are an error" {
    const t = try TestEnv.init();
    defer t.deinit();
    for ([_][]const u8{ "${env:TOKEN", "${env:}", "${env:1X}", "${env:A-B}", "${env::-x}", "${env:A B}" }) |text| {
        var diag: Diagnostics = .init(testing.allocator);
        defer diag.deinit();
        const doc = try std.fmt.allocPrint(t.arena.allocator(), "{{\"a\":\"{s}\"}}", .{text});
        try testing.expectError(error.InvalidInterpolation, t.resolved(doc, &diag));
        try testing.expectEqualStrings("/a", diag.detail.interpolation.pointer);
    }
}

test "vars that are not allowed are never read" {
    const t = try TestEnv.init();
    defer t.deinit();
    const only_empty: EnvPolicy = .{ .allowsFn = struct {
        fn allows(_: ?*const anyopaque, name: []const u8) bool {
            return std.mem.eql(u8, name, "EMPTY");
        }
    }.allows };
    const vars: Vars = .{ .env = &t.env, .policy = only_empty };

    var value = try t.parse("[\"${env:EMPTY}\",\"${env:TOKEN:-fallback}\"]");
    try resolve(t.arena.allocator(), &value, vars, false, null);
    try expectJson("[\"\",\"fallback\"]", value);

    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var denied = try t.parse("{\"a\":\"${env:TOKEN}\"}");
    try testing.expectError(error.EnvVarNotAllowed, resolve(t.arena.allocator(), &denied, vars, false, &diag));
    try testing.expectEqualStrings("TOKEN", diag.detail.env_ref.name);
    try testing.expectEqualStrings("/a", diag.detail.env_ref.pointer);
}

test "check validates syntax without resolving" {
    const t = try TestEnv.init();
    defer t.deinit();
    const value = try t.parse("{\"a\":\"${env:NOPE}\",\"b\":\"$${env:X}\"}");
    try check(t.arena.allocator(), value, null);
    try expectJson("{\"a\":\"${env:NOPE}\",\"b\":\"$${env:X}\"}", value);
    try testing.expectError(error.InvalidInterpolation, check(t.arena.allocator(), try t.parse("{\"a\":\"${env:\"}"), null));
}

test "secret refs in env values are escaped when asked" {
    const t = try TestEnv.init();
    defer t.deinit();
    var value = try t.parse("\"${env:SECRET_REF}\"");
    try resolve(t.arena.allocator(), &value, .{ .env = &t.env }, true, null);
    try expectJson("\"x$${secret:token}\"", value);
    try expectJson("\"x${secret:token} ${secret:a}\"", try t.resolved("\"${env:SECRET_REF} ${secret:a}\"", null));
}

test "secret refs are replaced by name and pointer" {
    const t = try TestEnv.init();
    defer t.deinit();
    const Recorder = struct {
        arena: Allocator,
        seen: *std.ArrayList([]const u8),

        pub fn replace(self: @This(), name: []const u8, pointer: []const u8) Error![]const u8 {
            try self.seen.append(self.arena, try std.fmt.allocPrint(self.arena, "{s}@{s}", .{ name, pointer }));
            return std.ascii.allocUpperString(self.arena, name);
        }
    };
    var seen: std.ArrayList([]const u8) = .empty;
    var value = try t.parse(
        \\{"a":"Bearer ${secret:token}","b":["$${secret:literal}","${secret:x_1}${secret:token}"]}
    );
    try replaceSecretRefs(t.arena.allocator(), &value, "/with", Recorder{ .arena = t.arena.allocator(), .seen = &seen }, null);
    try expectJson(
        \\{"a":"Bearer TOKEN","b":["${secret:literal}","X_1TOKEN"]}
    , value);
    try testing.expectEqual(3, seen.items.len);
    try testing.expectEqualStrings("token@/with/a", seen.items[0]);
    try testing.expectEqualStrings("x_1@/with/b/1", seen.items[1]);
    try testing.expectEqualStrings("token@/with/b/1", seen.items[2]);
}

test "malformed secret refs are an error" {
    const t = try TestEnv.init();
    defer t.deinit();
    for ([_][]const u8{ "${secret:token", "${secret:}", "${secret:Token}", "${secret:1x}", "${secret:a-b}" }) |text| {
        var diag: Diagnostics = .init(testing.allocator);
        defer diag.deinit();
        const doc = try std.fmt.allocPrint(t.arena.allocator(), "{{\"a\":\"{s}\"}}", .{text});
        try testing.expectError(error.InvalidInterpolation, checkSecretRefs(t.arena.allocator(), try t.parse(doc), "/with", &diag));
        try testing.expectEqualStrings("/with/a", diag.detail.interpolation.pointer);
    }
    try checkSecretRefs(t.arena.allocator(), try t.parse("{\"a\":\"${secret:ok} $${secret:Not-Checked\"}"), "", null);
}
