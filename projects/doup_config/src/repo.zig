//! The repo config, `doup.{json,yaml,yml}`, at the root of each repo being updated: which platform plugin opens pull
//! requests, & which ecosystem plugins update dependencies.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const semver = @import("semver");
const errors = @import("errors.zig");
const file = @import("file.zig");
const interpolate = @import("interpolate.zig");
const network = @import("network.zig");
const Error = errors.Error;

/// The name of the lock file, which lives next to the repo's doup config file, see `lock.zig`.
pub const lock_file_name = "doup.lock";

/// An untyped property bag, handed to a plugin as JSON.
pub const With = json.ArrayHashMap(json.Value);

/// Configuration found at the root of a git repo that is to be updated by the doup dependency updater bot, see
/// `schemas/repo.schema.json`.
pub const DoupRepoConfigFile = struct {
    const Self = @This();

    /// The JSON schema the file says it conforms to, kept so it round trips.
    @"$schema": ?[]const u8 = null,

    /// Shared by every plugin. In the resolved view it has been merged into the `with` of the platform & every
    /// ecosystem, whose own keys win, eg: a `github_token` needed by several plugins can be given once here.
    /// Plugins ignore keys they don't know.
    with: ?With = null,

    /// The platform that doup will operate against, submitting pull requests with its dependency updates. Think
    /// github, gitlab, bitbucket, etc.
    platform: DoupRepoPlugin,

    /// The ecosystems of dependencies that doup will work to keep up to date. Think npm, nuget, go modules, rust
    /// crates, etc. At least one.
    ecosystems: []DoupRepoPlugin,

    pub const default_names: []const []const u8 = &.{ "doup.json", "doup.yaml", "doup.yml" };
    pub const env_prefix = "DOUP_REPO";
    pub const stop_at_git_root = true;
    pub const secret_refs = true;
    pub const schema = @embedFile("schemas/repo.schema.json");

    pub const File = file.ConfigFile(Self);
    pub const Owned = file.Owned(Self);
    pub const Loaded = file.Loaded(Self);
    pub const locateFile = File.locateFile;
    pub const load = File.load;
    pub const fromFile = File.fromFile;
    pub const toFile = File.toFile;
    pub const fromJson = File.fromJson;
    pub const toJson = File.toJson;
    pub const fromYaml = File.fromYaml;
    pub const toYaml = File.toYaml;
    pub const fromEnv = File.fromEnv;

    /// The env scope of overrides for the bot's repo at `index`, eg: `DOUP_REPO_0`, see `file.LoadOptions.env_scope`.
    pub fn repoEnvScope(allocator: Allocator, index: usize) Allocator.Error![]u8 {
        return std.fmt.allocPrint(allocator, "{s}_{d}", .{ env_prefix, index });
    }

    /// Where the lock file of the config read from `source` lives: next to it. `null` when it wasn't read from a file.
    pub fn lockPath(allocator: Allocator, source: ?[]const u8) Allocator.Error!?[]u8 {
        const dir = std.fs.path.dirname(source orelse return null) orelse ".";
        return try std.fs.path.join(allocator, &.{ dir, lock_file_name });
    }

    /// The platform followed by every ecosystem, in config order.
    pub fn plugins(self: *const Self) PluginIterator {
        return .{ .config = self };
    }

    pub const PluginIterator = struct {
        config: *const Self,
        index: usize = 0,

        pub fn next(self: *PluginIterator) ?*const DoupRepoPlugin {
            defer self.index += 1;
            if (self.index == 0) return &self.config.platform;
            if (self.index > self.config.ecosystems.len) return null;
            return &self.config.ecosystems[self.index - 1];
        }
    };

    /// Checks every `${secret:...}` reference is well formed & every network rule is valid.
    pub fn hydrate(self: *Self, h: file.Hydrate) Error!void {
        if (self.with) |with| try interpolate.checkSecretRefs(h.arena, .{ .object = with.map }, "/with", h.diagnostics);
        try self.platform.hydrate(h, "/platform");
        for (self.ecosystems, 0..) |*plugin, index| {
            try plugin.hydrate(h, try std.fmt.allocPrint(h.arena, "/ecosystems/{d}", .{index}));
        }
    }

    /// Merges the top-level `with` into every plugin's `with`, shallowly: a plugin's own key replaces the shared one
    /// whole, even when both are objects.
    pub fn applyDefaults(self: *Self, arena: Allocator) Error!void {
        const shared = self.with orelse return;
        if (shared.map.count() == 0) return;
        try mergeWith(arena, shared, &self.platform);
        for (self.ecosystems) |*plugin| try mergeWith(arena, shared, plugin);
    }

    fn mergeWith(arena: Allocator, shared: With, plugin: *DoupRepoPlugin) Allocator.Error!void {
        var with: With = .{ .map = try shared.map.clone(arena) };
        if (plugin.with) |own| {
            for (own.map.keys(), own.map.values()) |key, value| try with.map.put(arena, key, value);
        }
        plugin.with = with;
    }

    pub fn jsonStringify(self: Self, jws: anytype) !void {
        try jws.beginObject();
        if (self.@"$schema") |uri| {
            try jws.objectField("$schema");
            try jws.write(uri);
        }
        if (self.with) |with| {
            try jws.objectField("with");
            try jws.write(with);
        }
        try jws.objectField("platform");
        try jws.write(self.platform);
        try jws.objectField("ecosystems");
        try jws.write(self.ecosystems);
        try jws.endObject();
    }
};

/// A plugin to run, with optional plugin specific configuration.
pub const DoupRepoPlugin = struct {
    /// Either a plugin package reference in wkg format (`namespace:package@version`) or a path to a wasm module (eg:
    /// `./plugin.wasm`), see `reference`.
    use: []const u8,

    /// Where a package reference is downloaded from, overriding the registry its namespace maps to. Either
    /// `host/prefix` (an OCI registry, eg: `ghcr.io/brad-jones` → `ghcr.io/brad-jones/<ns>/<pkg>`) or a bare `host` (a
    /// wasm-pkg registry, its metadata is discovered). Only valid with package references.
    registry: ?[]const u8 = null,

    /// Handed to the plugin as JSON, which is free to validate & use it as it wishes. Its strings may reference the
    /// bot config's secrets as `${secret:NAME}`, which the plugin only ever sees as a placeholder, see `resolve.zig`.
    with: ?With = null,

    /// Where the plugin may reach on the network, `null` being the default: every public destination.
    network: ?network.PluginNetwork = null,

    /// Parses `use`: anything ending in `.wasm` is a module path, anything else a package reference whose version
    /// is a semver range (npm semantics: `@1.2.3` is exactly 1.2.3, `@^1.2.3` any compatible version, & no version
    /// any version at all). Fails with `InvalidVersionRequirement` if the range is invalid.
    pub fn reference(self: DoupRepoPlugin, gpa: Allocator, diag: ?*errors.Diagnostics) Error!PluginRef {
        if (std.mem.endsWith(u8, self.use, ".wasm")) return .{ .module = self.use };
        const at = std.mem.indexOfScalar(u8, self.use, '@');
        const spec: PackageSpec = .{
            .name = if (at) |i| self.use[0..i] else self.use,
            .requirement = if (at) |i| self.use[i + 1 ..] else "*",
            .registry = self.registry,
        };
        var range = semver.Range.parse(gpa, spec.requirement, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return errors.fail(diag, error.InvalidVersionRequirement, .{ .plugin = .{ .plugin = self.use } }),
        };
        range.deinit();
        return .{ .package = spec };
    }

    /// A short, version independent name for the plugin, derived from `use`:
    ///
    /// - A wasm module path gives its file name minus the extension, eg: `./a/b.wasm` → `b`.
    /// - A wkg package reference drops the version, eg: `namespace:package@1.2.3` → `namespace:package`.
    ///
    /// Either way `_` & `:` become `-`, so a local build of a plugin (`doup_ecosystem_plugin_cargo.wasm`) & its
    /// published package (`doup:ecosystem-plugin-cargo`) share a name. Official plugins then lose their
    /// `doup-ecosystem-plugin-` or `doup-platform-plugin-` prefix, leaving just the ecosystem or platform, eg: `cargo`.
    /// Third party plugins keep their full name. Allocated with `allocator`.
    pub fn name(self: DoupRepoPlugin, allocator: Allocator) Allocator.Error![]u8 {
        const raw = if (std.mem.endsWith(u8, self.use, ".wasm")) blk: {
            const path = self.use[0 .. self.use.len - ".wasm".len];
            // Split on both separators so Windows style paths work regardless of the host OS.
            const start = if (std.mem.lastIndexOfAny(u8, path, "/\\")) |i| i + 1 else 0;
            break :blk path[start..];
        } else if (std.mem.indexOfScalar(u8, self.use, '@')) |at| self.use[0..at] else self.use;

        const normalized = try allocator.dupe(u8, raw);
        std.mem.replaceScalar(u8, normalized, '_', '-');
        std.mem.replaceScalar(u8, normalized, ':', '-');
        for ([_][]const u8{ "doup-ecosystem-plugin-", "doup-platform-plugin-" }) |prefix| {
            if (std.mem.startsWith(u8, normalized, prefix) and normalized.len > prefix.len) {
                const short = try allocator.dupe(u8, normalized[prefix.len..]);
                allocator.free(normalized);
                return short;
            }
        }
        return normalized;
    }

    fn hydrate(self: *DoupRepoPlugin, h: file.Hydrate, pointer: []const u8) Error!void {
        if (self.with) |with| {
            const with_pointer = try std.fmt.allocPrint(h.arena, "{s}/with", .{pointer});
            try interpolate.checkSecretRefs(h.arena, .{ .object = with.map }, with_pointer, h.diagnostics);
        }
        if (self.network) |net| switch (net) {
            .off => {},
            .on => |rules| {
                try network.checkRules(h.arena, rules.allow, try std.fmt.allocPrint(h.arena, "{s}/network/allow", .{pointer}), h.view, h.diagnostics);
                try network.checkRules(h.arena, rules.deny, try std.fmt.allocPrint(h.arena, "{s}/network/deny", .{pointer}), h.view, h.diagnostics);
            },
        };
    }
};

/// What `DoupRepoPlugin.use` refers to, see `DoupRepoPlugin.reference`.
pub const PluginRef = union(enum) {
    /// A path to a wasm module, relative paths are resolved by the plugin host.
    module: []const u8,

    /// A package to download from a registry.
    package: PackageSpec,
};

/// A package reference parsed from `namespace:package[@requirement]`, with the plugin's registry.
pub const PackageSpec = struct {
    /// The package without its version, eg: `doup:ecosystem-plugin-cargo`.
    name: []const u8,

    /// The versions that may be used, a semver range as written (npm semantics), `*` when no version was given.
    requirement: []const u8,

    /// See `DoupRepoPlugin.registry`.
    registry: ?[]const u8 = null,

    /// The requirement parsed, to test versions against. Free with `deinit`.
    pub fn range(self: PackageSpec, gpa: Allocator) semver.RangeError!semver.Range {
        return semver.Range.parse(gpa, self.requirement, .{});
    }

    pub fn format(self: PackageSpec, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        try writer.print("{s}@{s}", .{ self.name, self.requirement });
        if (self.registry) |registry| try writer.print(" (from {s})", .{registry});
    }
};

const testing = std.testing;
const test_util = @import("test_util.zig");
const schema_validate = @import("schema.zig").validate;
const expectJson = @import("env.zig").expectJson;
const Repo = DoupRepoConfigFile;

const yaml_text =
    \\$schema: ./path/to/repo.schema.json
    \\platform:
    \\  use: doup:github@^1
    \\  with:
    \\    optional: values
    \\ecosystems:
    \\  - use: doup:doup@^0.1.0
    \\  - use: doup:npm@1.2.3
    \\    with:
    \\      optional: values
    \\
;

fn testPlugin(use: []const u8) DoupRepoPlugin {
    return .{ .use = use };
}

fn schemaValid(arena: Allocator, instance: []const u8) !bool {
    const value = try json.parseFromSliceLeaky(json.Value, arena, instance, .{});
    schema_validate(arena, Repo.schema, value, null) catch |err| switch (err) {
        error.SchemaViolation => return false,
        else => return err,
    };
    return true;
}

/// `with` as JSON, `null` when there is none.
fn withJson(arena: Allocator, with: ?With) !?[]const u8 {
    const w = with orelse return null;
    return try json.Stringify.valueAlloc(arena, w, .{});
}

fn expectWith(expected: ?[]const u8, arena: Allocator, with: ?With) !void {
    const actual = try withJson(arena, with);
    if (expected == null or actual == null) return testing.expectEqual(expected == null, actual == null);
    try testing.expectEqualStrings(expected.?, actual.?);
}

test "reference parses modules and packages" {
    var registered = testPlugin("doup:cargo@=1.2.3");
    registered.registry = "ghcr.io/acme";
    try testing.expectEqualStrings("./a/b.wasm", (try testPlugin("./a/b.wasm").reference(testing.allocator, null)).module);
    try testing.expectEqualStrings("C:\\a\\b.wasm", (try testPlugin("C:\\a\\b.wasm").reference(testing.allocator, null)).module);

    const exact = (try testPlugin("doup:cargo@0.1.0").reference(testing.allocator, null)).package;
    try testing.expectEqualStrings("doup:cargo", exact.name);
    try testing.expectEqualStrings("0.1.0", exact.requirement);
    try testing.expectEqual(null, exact.registry);
    const any = (try testPlugin("doup:cargo").reference(testing.allocator, null)).package;
    try testing.expectEqualStrings("*", any.requirement);
    const from = (try registered.reference(testing.allocator, null)).package;
    try testing.expectEqualStrings("=1.2.3", from.requirement);
    try testing.expectEqualStrings("ghcr.io/acme", from.registry.?);

    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("doup:cargo@=1.2.3 (from ghcr.io/acme)", try std.fmt.bufPrint(&buf, "{f}", .{from}));
}

test "requirements have npm semantics" {
    const Case = struct { use: []const u8, version: []const u8, matches: bool };
    for ([_]Case{
        .{ .use = "doup:cargo@0.1.0", .version = "0.1.0", .matches = true },
        .{ .use = "doup:cargo@0.1.0", .version = "0.1.1", .matches = false },
        .{ .use = "doup:cargo@^0.1.0", .version = "0.1.9", .matches = true },
        .{ .use = "doup:cargo@^0.1.0", .version = "0.2.0", .matches = false },
        .{ .use = "doup:cargo@~1.2", .version = "1.2.7", .matches = true },
        .{ .use = "doup:cargo", .version = "9.9.9", .matches = true },
    }) |case| {
        var range = try (try testPlugin(case.use).reference(testing.allocator, null)).package.range(testing.allocator);
        defer range.deinit();
        try testing.expectEqual(case.matches, range.testVersion(try semver.Version.parse(case.version, .{})));
    }
}

test "reference rejects invalid requirements" {
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidVersionRequirement, testPlugin("doup:cargo@not-semver").reference(testing.allocator, &diag));
    try testing.expectEqualStrings("doup:cargo@not-semver", diag.detail.plugin.plugin);
}

test "schema accepts registries for packages only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "ghcr.io", "ghcr.io/brad-jones", "localhost:5000/a/b" }) |registry| {
        const package = try std.fmt.allocPrint(a, "{{\"use\":\"doup:github@1\",\"registry\":\"{s}\"}}", .{registry});
        try testing.expect(try schemaValid(a, try std.fmt.allocPrint(a, "{{\"platform\":{s},\"ecosystems\":[{s}]}}", .{ package, package })));
    }
    for ([_][]const u8{
        "{\"use\":\"./a.wasm\",\"registry\":\"ghcr.io\"}",
        "{\"use\":\"doup:github\",\"registry\":\"https://ghcr.io\"}",
        "{\"use\":\"doup:github\",\"registry\":\"\"}",
    }) |platform| {
        const instance = try std.fmt.allocPrint(a, "{{\"platform\":{s},\"ecosystems\":[{{\"use\":\"doup:doup\"}}]}}", .{platform});
        testing.expect(!try schemaValid(a, instance)) catch |err| {
            std.debug.print("{s} should be invalid\n", .{instance});
            return err;
        };
    }
}

test "lockPath is next to the config file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup.yaml", "platform: { use: doup:github }\necosystems: [{ use: doup:cargo }]\n");
    const config = try Repo.fromFile(e.ctx(), try dir.join(e.arena(), "doup.yaml"));
    defer config.deinit();
    try testing.expectEqualStrings(try dir.join(e.arena(), "doup.lock"), (try Repo.lockPath(e.arena(), config.source)).?);
    const literal = try Repo.fromYaml(e.ctx(), yaml_text);
    defer literal.deinit();
    try testing.expectEqual(null, try Repo.lockPath(e.arena(), literal.source));
}

test "parses use and with" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Repo.fromYaml(e.ctx(), yaml_text);
    defer config.deinit();
    try testing.expectEqualStrings("doup:github@^1", config.value.platform.use);
    try expectWith("{\"optional\":\"values\"}", e.arena(), config.value.platform.with);
    try testing.expectEqual(2, config.value.ecosystems.len);
    try testing.expectEqualStrings("doup:doup@^0.1.0", config.value.ecosystems[0].use);
    try expectWith(null, e.arena(), config.value.ecosystems[0].with);
    try testing.expectEqualStrings("doup:npm@1.2.3", config.value.ecosystems[1].use);
    try expectWith("{\"optional\":\"values\"}", e.arena(), config.value.ecosystems[1].with);

    var it = config.value.plugins();
    try testing.expectEqualStrings("doup:github@^1", it.next().?.use);
    try testing.expectEqualStrings("doup:doup@^0.1.0", it.next().?.use);
    try testing.expectEqualStrings("doup:npm@1.2.3", it.next().?.use);
    try testing.expectEqual(null, it.next());
}

test "round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Repo.fromYaml(e.ctx(), yaml_text);
    defer config.deinit();
    const want = try Repo.toJson(e.arena(), config.value);
    const via_yaml = try Repo.fromYaml(e.ctx(), try Repo.toYaml(e.arena(), config.value));
    defer via_yaml.deinit();
    try testing.expectEqualStrings(want, try Repo.toJson(e.arena(), via_yaml.value));
    const via_json = try Repo.fromJson(e.ctx(), want);
    defer via_json.deinit();
    try testing.expectEqualStrings(want, try Repo.toJson(e.arena(), via_json.value));
}

test "schema rejects invalid plugins" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "\"doup:github\"",
        "{\"doup:github\":{\"a\":\"b\"}}",
        "{\"with\":{\"a\":\"b\"}}",
        "{\"use\":\"doup:github\",\"uses\":\"typo\"}",
        "{\"use\":\"not a ref\"}",
        "{\"use\":\"doup:github\",\"with\":\"nope\"}",
    }) |platform| {
        const instance = try std.fmt.allocPrint(a, "{{\"platform\":{s},\"ecosystems\":[{{\"use\":\"doup:doup\"}}]}}", .{platform});
        testing.expect(!try schemaValid(a, instance)) catch |err| {
            std.debug.print("{s} should be invalid\n", .{instance});
            return err;
        };
    }
}

test "schema requires at least one ecosystem" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try schemaValid(arena.allocator(), "{\"platform\":{\"use\":\"doup:github\"},\"ecosystems\":[]}"));
}

test "schema rejects unknown keys outside with" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = "{\"use\":\"doup:github\",\"with\":{\"anything\":\"goes\"}}";
    try testing.expect(try schemaValid(a, "{\"$schema\":\"./s.json\",\"platform\":" ++ p ++ ",\"ecosystems\":[" ++ p ++ "]}"));
    try testing.expect(!try schemaValid(a, "{\"log\":\"x\",\"platform\":" ++ p ++ ",\"ecosystems\":[" ++ p ++ "]}"));
}

test "schema accepts wasm paths" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "./a.wasm", "../b/c.wasm", "/abs/d.wasm", "target/e.wasm" }) |use| {
        try testing.expect(try schemaValid(a, try std.fmt.allocPrint(a, "{{\"platform\":{{\"use\":\"{s}\"}},\"ecosystems\":[{{\"use\":\"{s}\"}}]}}", .{ use, use })));
    }
}

test "name is the wasm file stem or the unversioned package" {
    for ([_][2][]const u8{
        .{ "./target/wasm32-wasip3/release/doup_ecosystem_plugin_cargo.wasm", "cargo" },
        .{ "doup:ecosystem-plugin-cargo@0.1.0", "cargo" },
        .{ "doup:platform-plugin-github@1", "github" },
        .{ "acme:ecosystem-plugin-cargo", "acme-ecosystem-plugin-cargo" },
        .{ "C:\\plugins\\npm.wasm", "npm" },
        .{ "cargo.wasm", "cargo" },
        .{ "doup:cargo@^1.2.3", "doup-cargo" },
        .{ "doup:cargo", "doup-cargo" },
    }) |case| {
        const name = try testPlugin(case[0]).name(testing.allocator);
        defer testing.allocator.free(name);
        try testing.expectEqualStrings(case[1], name);
    }
}

test "repoEnvScope includes the index" {
    const scope = try Repo.repoEnvScope(testing.allocator, 3);
    defer testing.allocator.free(scope);
    try testing.expectEqualStrings("DOUP_REPO_3", scope);
}

/// Writes a config file, then loads it with the env vars of `e` applied under an optional scope.
fn loadWith(dir: *test_util.TmpDir, e: *test_util.Env, scope: ?[]const u8) !Repo.Loaded {
    try dir.write("doup.json", "{\"platform\":{\"use\":\"doup:github@^1\"},\"ecosystems\":[{\"use\":\"doup:doup@^0.1.0\"}]}");
    return Repo.load(e.ctx(), .{ .start_dir = dir.path, .env_scope = scope });
}

const shared_with_yaml =
    \\with:
    \\  github_token: ${env:TOKEN}
    \\  nested: { a: shared }
    \\platform:
    \\  use: doup:github@^1
    \\  with:
    \\    nested: { b: own }
    \\ecosystems:
    \\  - use: doup:cargo@^1
    \\  - use: doup:npm@^1
    \\    with:
    \\      github_token: own
    \\
;

test "the shared with is merged shallowly into every plugin once resolved" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "TOKEN", "abc" }});
    defer e.deinit();
    try dir.write("doup.yaml", shared_with_yaml);
    const loaded = try Repo.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();

    const merged = loaded.merged.value;
    try expectJson("{\"github_token\":\"abc\",\"nested\":{\"b\":\"own\"}}", .{ .object = merged.platform.with.?.map });
    try expectJson("{\"github_token\":\"abc\",\"nested\":{\"a\":\"shared\"}}", .{ .object = merged.ecosystems[0].with.?.map });
    try expectJson("{\"github_token\":\"own\",\"nested\":{\"a\":\"shared\"}}", .{ .object = merged.ecosystems[1].with.?.map });

    // The literal view is left exactly as written, so it can be saved.
    const literal = loaded.file.?.value;
    try testing.expectEqualStrings("${env:TOKEN}", literal.with.?.map.get("github_token").?.string);
    try testing.expectEqual(null, literal.ecosystems[0].with);
    const again = try Repo.fromYaml(e.ctx(), try Repo.toYaml(e.arena(), literal));
    defer again.deinit();
    try expectWith((try withJson(e.arena(), literal.with)).?, e.arena(), again.value.with);
}

test "env can supply the shared with" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_REPO_WITH__GITHUB_TOKEN", "abc" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e, null);
    defer loaded.deinit();
    try expectWith("{\"github_token\":\"abc\"}", e.arena(), loaded.merged.value.platform.with);
    try expectWith("{\"github_token\":\"abc\"}", e.arena(), loaded.merged.value.ecosystems[0].with);
}

test "schema only accepts an object as the shared with" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = "{\"use\":\"doup:github\"}";
    try testing.expect(try schemaValid(a, "{\"with\":{\"a\":\"b\"},\"platform\":" ++ p ++ ",\"ecosystems\":[" ++ p ++ "]}"));
    try testing.expect(!try schemaValid(a, "{\"with\":\"nope\",\"platform\":" ++ p ++ ",\"ecosystems\":[" ++ p ++ "]}"));
}

test "locateFile stops at the git root" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup.json", "");
    try dir.mkdir("repo/.git");
    try dir.mkdir("repo/sub");
    const sub = try dir.join(e.arena(), "repo/sub");
    try testing.expectEqual(null, try Repo.locateFile(e.ctx(), sub));

    try dir.write("repo/doup.yaml", "");
    const found = (try Repo.locateFile(e.ctx(), sub)).?;
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(try dir.join(e.arena(), "repo/doup.yaml"), found);
}

test "a repo scoped env overrides the global env" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{
        .{ "DOUP_REPO_PLATFORM__USE", "doup:gitlab@^2" },
        .{ "DOUP_REPO_0_PLATFORM__USE", "doup:bitbucket@^3" },
        .{ "DOUP_REPO_0_ECOSYSTEMS__0__WITH__SOME_KEY", "baz" },
    });
    defer e.deinit();
    const loaded = try loadWith(dir, e, try Repo.repoEnvScope(e.arena(), 0));
    defer loaded.deinit();
    try testing.expectEqualStrings("doup:bitbucket@^3", loaded.merged.value.platform.use);
    try expectWith("{\"some_key\":\"baz\"}", e.arena(), loaded.merged.value.ecosystems[0].with);
}

test "another repo's scoped env does not apply" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_REPO_PLATFORM__USE", "doup:gitlab@^2" }, .{ "DOUP_REPO_0_PLATFORM__USE", "doup:bitbucket@^3" } });
    defer e.deinit();
    const loaded = try loadWith(dir, e, try Repo.repoEnvScope(e.arena(), 1));
    defer loaded.deinit();
    try testing.expectEqualStrings("doup:gitlab@^2", loaded.merged.value.platform.use);
}

test "another repo's scoped env alone leaves the file intact" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_REPO_0_PLATFORM__USE", "doup:bitbucket@^3" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e, try Repo.repoEnvScope(e.arena(), 1));
    defer loaded.deinit();
    try testing.expectEqualStrings(try Repo.toJson(e.arena(), loaded.file.?.value), try Repo.toJson(e.arena(), loaded.merged.value));
}

test "loads from a scoped env alone when no file exists" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_REPO_0_PLATFORM__USE", "doup:github@^1" }, .{ "DOUP_REPO_0_ECOSYSTEMS__0__USE", "doup:npm@1.2.3" } });
    defer e.deinit();
    const loaded = try Repo.load(e.ctx(), .{ .start_dir = dir.path, .env_scope = try Repo.repoEnvScope(e.arena(), 0) });
    defer loaded.deinit();
    try testing.expectEqual(null, loaded.file);
    try testing.expectEqualStrings("doup:github@^1", loaded.merged.value.platform.use);
    try testing.expectEqualStrings("doup:npm@1.2.3", loaded.merged.value.ecosystems[0].use);
}

test "env overrides a plugin's use" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_REPO_PLATFORM__USE", "doup:gitlab@^2" }, .{ "DOUP_REPO_ECOSYSTEMS__0__USE", "doup:npm@1.2.3" } });
    defer e.deinit();
    const loaded = try loadWith(dir, e, null);
    defer loaded.deinit();
    try testing.expectEqualStrings("doup:gitlab@^2", loaded.merged.value.platform.use);
    try testing.expectEqualStrings("doup:npm@1.2.3", loaded.merged.value.ecosystems[0].use);
    try testing.expectEqualStrings("doup:github@^1", loaded.file.?.value.platform.use);
}

test "env supplies a plugin's with" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_REPO_PLATFORM__WITH__FOO", "bar" }, .{ "DOUP_REPO_ECOSYSTEMS__0__WITH__SOME_KEY", "baz" } });
    defer e.deinit();
    const loaded = try loadWith(dir, e, null);
    defer loaded.deinit();
    try expectWith("{\"foo\":\"bar\"}", e.arena(), loaded.merged.value.platform.with);
    try expectWith("{\"some_key\":\"baz\"}", e.arena(), loaded.merged.value.ecosystems[0].with);
    try expectWith(null, e.arena(), loaded.file.?.value.platform.with);
}

test "loads from the env alone when no file exists" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_REPO_PLATFORM__USE", "doup:github@^1" }, .{ "DOUP_REPO_ECOSYSTEMS__0__USE", "doup:npm@1.2.3" } });
    defer e.deinit();
    const loaded = try Repo.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    try testing.expectEqual(null, loaded.file);
    try testing.expectEqualStrings("doup:github@^1", loaded.merged.value.platform.use);
}

test "no file and an incomplete env is rejected" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try testing.expectError(error.SchemaViolation, Repo.load(e.ctx(), .{ .start_dir = dir.path }));
}

test "invalid file errors name the file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    for ([_]struct { []const u8, []const u8, anyerror }{
        .{ "doup.yaml", "platform: [unclosed", error.ParseYaml },
        .{ "doup.json", "{ \"platform\": {} }", error.SchemaViolation },
    }) |case| {
        const e = try test_util.Env.init(&.{});
        defer e.deinit();
        try dir.write(case[0], case[1]);
        const path = try dir.join(e.arena(), case[0]);
        try testing.expectError(case[2], Repo.fromFile(e.ctx(), path));
        try testing.expectEqualStrings(path, e.diagnostics.file.?);
    }
}

test "an unsupported extension is rejected" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup.toml", "");
    const path = try dir.join(e.arena(), "doup.toml");
    try testing.expectError(error.UnsupportedExtension, Repo.fromFile(e.ctx(), path));
    try testing.expectEqualStrings(path, e.diagnostics.detail.path.path);
}

test "secret refs and networks load, but env vars cannot add secret refs" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "SNEAKY", "${secret:other}" }});
    defer e.deinit();
    try dir.write("doup.json",
        \\{
        \\  "with": { "github_token": "${secret:github_token}", "sneaky": "${env:SNEAKY}" },
        \\  "platform": { "use": "doup:github@1", "network": { "allow": ["api.github.com"], "cache": false } },
        \\  "ecosystems": [{ "use": "doup:cargo@1", "network": false }]
        \\}
    );
    const loaded = try Repo.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();

    const platform = loaded.merged.value.platform;
    try testing.expectEqualStrings("${secret:github_token}", platform.with.?.map.get("github_token").?.string);
    try testing.expectEqualStrings("$${secret:other}", platform.with.?.map.get("sneaky").?.string);
    const rules = platform.network.?.on;
    try testing.expectEqualStrings("api.github.com", rules.allow[0]);
    try testing.expectEqual(0, rules.deny.len);
    try testing.expectEqual(false, rules.cache.?);
    try testing.expect(loaded.merged.value.ecosystems[0].network.? == .off);
}

test "malformed secret refs and rules are rejected" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try testing.expectError(error.InvalidInterpolation, Repo.fromJson(e.ctx(),
        \\{"platform":{"use":"doup:github","with":{"t":"${secret:Bad}"}},"ecosystems":[{"use":"doup:cargo"}]}
    ));
    try testing.expectEqualStrings("/platform/with/t", e.diagnostics.detail.interpolation.pointer);
    try testing.expectError(error.InvalidNetworkRule, Repo.fromJson(e.ctx(),
        \\{"platform":{"use":"doup:github","network":{"allow":["a b"]}},"ecosystems":[{"use":"doup:cargo"}]}
    ));
    try testing.expectEqualStrings("/platform/network/allow/0", e.diagnostics.detail.network_rule.pointer);
}
