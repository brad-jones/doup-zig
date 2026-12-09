//! Finding, reading, validating, merging & saving config files, generically: `ConfigFile(T)` gives a config type `T`
//! all of these, see `DoupBotConfigFile` & `DoupRepoConfigFile`.
//!
//! A config type `T` declares:
//!
//! | Decl                    | Is                                                                                       |
//! | ----------------------- | ---------------------------------------------------------------------------------------- |
//! | `default_names`         | The file names `locateFile` looks for, eg: `doup.json`. Earlier names win within a dir.  |
//! | `env_prefix`            | Env vars named `<env_prefix>_<PATH>` override the file, see `env.zig`.                   |
//! | `schema`                | Its JSON schema, eg: `@embedFile("schemas/repo.schema.json")`.                           |
//! | `stop_at_git_root`      | Optional, `false` by default: whether `locateFile` stops at the first dir with `.git`.  |
//! | `secret_refs`           | Optional, `false` by default: whether values may hold `${secret:...}` references.        |
//! | `hydrate(*T, Hydrate)`  | Optional, runs after deserializing, for checks the schema can't express, see `Hydrate`.  |
//! | `applyDefaults(*T, a)`  | Optional, runs on the resolved view only, to fill in config wide defaults.               |
//!
//! It is (de)serialized with `std.json`, so may customise either with `jsonParseFromValue` & `jsonStringify`.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const env = @import("env.zig");
const interpolate = @import("interpolate.zig");
const schema = @import("schema.zig");
const yaml = @import("yaml.zig");
const Diagnostics = errors.Diagnostics;
const Error = errors.Error;

/// Which view of a config a value belongs to, see `Hydrate`.
pub const View = enum {
    /// Exactly as written, `${env:...}` references and all. Can be saved without leaking secrets.
    literal,

    /// With env overrides merged, `${env:...}` references resolved & config wide defaults (eg: the repo config's
    /// top-level `with`) applied. The view to read config from.
    resolved,
};

/// What every function here needs from the outside world.
pub const Context = struct {
    /// Allocates the results (each in an arena of its own) & anything the caller is to free.
    gpa: Allocator,
    io: Io,
    /// The process environment (eg: `std.process.Init.environ_map`), which `<env_prefix>_*` overrides & `${env:...}`
    /// references come from.
    env: *const std.process.Environ.Map,
    /// Set to learn the details of a failure.
    diagnostics: ?*Diagnostics = null,
};

/// What `hydrate` is given.
pub const Hydrate = struct {
    /// Owns the config, use it for anything that should live as long as the config does.
    arena: Allocator,
    io: Io,
    /// The dir of the config file the values came from, if any, for resolving relative paths against.
    base_dir: ?[]const u8,
    /// In the `literal` view values may still hold `${env:...}` references, which are only resolved in the
    /// `resolved` view, so values using that syntax should be left alone.
    view: View,
    diagnostics: ?*Diagnostics,
};

/// A config & the arena that owns all of its memory, much like `std.json.Parsed`.
pub fn Owned(comptime T: type) type {
    return struct {
        const Self = @This();

        arena: *std.heap.ArenaAllocator,
        value: T,
        /// Where it was read from, so `save` can write it back. `null` when it wasn't read from a file, which is
        /// always the case for the `resolved` view.
        source: ?[]const u8 = null,

        pub fn deinit(self: Self) void {
            const gpa = self.arena.child_allocator;
            self.arena.deinit();
            gpa.destroy(self.arena);
        }

        /// Writes the config back to `source`, see `ConfigFile(T).save`.
        pub fn save(self: Self, ctx: Context) Error!void {
            return ConfigFile(T).save(ctx, self);
        }
    };
}

/// The result of `ConfigFile(T).load`. Free with `deinit`.
pub fn Loaded(comptime T: type) type {
    return struct {
        /// Exactly what is in the file (the `literal` view), env overrides excluded. Keeps its source so `save`
        /// works. `null` when no config file was found.
        file: ?Owned(T),

        /// The file with env overrides applied (the `resolved` view). Has no source, so it can never be saved.
        merged: Owned(T),

        pub fn deinit(self: @This()) void {
            if (self.file) |f| f.deinit();
            self.merged.deinit();
        }
    };
}

/// Options for `ConfigFile(T).load`.
pub const LoadOptions = struct {
    /// Where `locateFile` starts looking, by default the current dir.
    start_dir: ?[]const u8 = null,

    /// A further env prefix layered over `env_prefix`, eg: `DOUP_REPO_0` so that `DOUP_REPO_0_PLATFORM__USE` beats
    /// `DOUP_REPO_PLATFORM__USE`.
    env_scope: ?[]const u8 = null,

    /// Which env vars `${env:...}` references may name. Use it when the config is less trusted than the process, eg:
    /// a repo's config, written by anyone who can commit to it, shouldn't be able to read every secret the bot has.
    /// A reference to a var that is not allowed is never read: it is treated as unset when it has a default
    /// (`${env:NAME:-default}`), otherwise it fails with `EnvVarNotAllowed`.
    env_policy: interpolate.EnvPolicy = .allow_any,
};

/// Everything there is to do with a config of type `T`, see the module docs.
pub fn ConfigFile(comptime T: type) type {
    return struct {
        const stop_at_git_root = @hasDecl(T, "stop_at_git_root") and T.stop_at_git_root;
        const secret_refs = @hasDecl(T, "secret_refs") and T.secret_refs;

        /// Walks up from `start_dir` (by default the current dir) to the first dir holding one of `T.default_names`,
        /// returning its path (owned by `ctx.gpa`), or `null` when there is none. Earlier names win within a dir.
        /// With `stop_at_git_root` it searches no higher than the first dir containing `.git` (a repo's root), so it
        /// never picks up a config from outside the repo.
        pub fn locateFile(ctx: Context, start_dir: ?[]const u8) Error!?[]u8 {
            var arena_state: std.heap.ArenaAllocator = .init(ctx.gpa);
            defer arena_state.deinit();
            const arena = arena_state.allocator();

            var dir = try absolute(ctx, arena, start_dir);
            while (true) {
                for (T.default_names) |name| {
                    const candidate = try std.fs.path.join(arena, &.{ dir, name });
                    const stat = Io.Dir.cwd().statFile(ctx.io, candidate, .{}) catch continue;
                    if (stat.kind == .file) return try ctx.gpa.dupe(u8, candidate);
                }
                // `access` rather than a dir check, as `.git` is a file in a linked worktree.
                if (stop_at_git_root) {
                    const git = try std.fs.path.join(arena, &.{ dir, ".git" });
                    if (Io.Dir.cwd().access(ctx.io, git, .{})) |_| break else |_| {}
                }
                dir = std.fs.path.dirname(dir) orelse break;
            }
            return null;
        }

        /// The default case of loading a config file: `fromFile(locateFile(...))`, then `<env_prefix>_*` env vars
        /// merged over it. Without a file, the merged result is built from the env alone.
        ///
        /// The merged result must satisfy the schema as a whole, so an override that produces an invalid combination
        /// (eg: adding a `pass` to a repo whose file entry uses a `key`) is an error. Its `${env:...}` references
        /// (from the file or the env) are resolved against `ctx.env`, while the file keeps them as written.
        ///
        /// Read config from `merged`. Change & `save` `file` to persist changes.
        pub fn load(ctx: Context, options: LoadOptions) Error!Loaded(T) {
            var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
            defer scratch.deinit();
            const overrides = try env.layeredValue(scratch.allocator(), ctx.env, T.env_prefix, options.env_scope, ctx.diagnostics);
            return loadWithEnv(ctx, options, overrides);
        }

        /// `load`, with the env overrides already made into a value. A building block for loaders of their own.
        pub fn loadWithEnv(ctx: Context, options: LoadOptions, overrides: json.Value) Error!Loaded(T) {
            const path = try locateFile(ctx, options.start_dir);
            defer if (path) |p| ctx.gpa.free(p);
            const file = if (path) |p| try fromFile(ctx, p) else null;
            errdefer if (file) |f| f.deinit();

            const owned = try newOwned(ctx.gpa);
            errdefer owned.deinit();
            const arena = owned.arena.allocator();

            var merged: json.Value = if (file) |f| try toValue(arena, f.value) else .{ .object = .empty };
            try env.merge(arena, &merged, try clone(arena, overrides));
            // Relative paths in the merged config (from the file or the env) still resolve against the file's dir.
            const base_dir = if (file) |f| std.fs.path.dirname(f.source.?) else null;
            const vars: interpolate.Vars = .{ .env = ctx.env, .policy = options.env_policy };
            owned.value.* = try resolvedValue(ctx, arena, merged, base_dir, vars);
            return .{ .file = file, .merged = owned.finish() };
        }

        /// Saves the config back to the file it was read from.
        ///
        /// A YAML file is edited in place, only the values that changed are rewritten, so its comments & formatting
        /// are kept. Should that not be possible it's rewritten whole, like `toFile`, as is a JSON file.
        ///
        /// Fails with `NoSource` if the config was not read from a file.
        pub fn save(ctx: Context, config: Owned(T)) Error!void {
            const path = config.source orelse return errors.fail(ctx.diagnostics, error.NoSource, .none);
            if (format(path) == .yaml) {
                var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
                defer scratch.deinit();
                const arena = scratch.allocator();
                if (Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .unlimited)) |original| {
                    const new = try yaml.stringify(arena, try toValue(arena, config.value));
                    return write(ctx, path, yaml.patch(arena, original, new) orelse new);
                } else |_| {}
            }
            return toFile(ctx, config.value, path);
        }

        /// Reads a config from a JSON or YAML file, chosen by its extension, giving the `literal` view.
        ///
        /// Parse, validation & hydration failures record the file in the diagnostics.
        pub fn fromFile(ctx: Context, path: []const u8) Error!Owned(T) {
            const owned = try newOwned(ctx.gpa);
            errdefer owned.deinit();
            const arena = owned.arena.allocator();

            const data = Io.Dir.cwd().readFileAlloc(ctx.io, path, arena, .unlimited) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    errors.inFile(ctx.diagnostics, path);
                    return errors.fail(ctx.diagnostics, error.ReadConfig, .{ .path = .{ .path = path, .cause = err } });
                },
            };
            const kind = format(path) orelse return errors.fail(ctx.diagnostics, error.UnsupportedExtension, .{ .path = .{ .path = path } });
            errdefer errors.inFile(ctx.diagnostics, path);
            const instance = try parse(ctx, arena, data, kind);
            owned.value.* = try literalValue(ctx, arena, instance, std.fs.path.dirname(path));
            var result = owned.finish();
            result.source = try arena.dupe(u8, path);
            return result;
        }

        /// Writes the config to a JSON or YAML file, chosen by the extension of `path`.
        pub fn toFile(ctx: Context, config: T, path: []const u8) Error!void {
            const kind = format(path) orelse return errors.fail(ctx.diagnostics, error.UnsupportedExtension, .{ .path = .{ .path = path } });
            var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
            defer scratch.deinit();
            const data = switch (kind) {
                .json => try toJson(scratch.allocator(), config),
                .yaml => try toYaml(scratch.allocator(), config),
            };
            return write(ctx, path, data);
        }

        /// Reads a config from a JSON string, giving the `literal` view. Relative paths in it resolve against the
        /// current dir.
        pub fn fromJson(ctx: Context, text: []const u8) Error!Owned(T) {
            return fromText(ctx, text, .json);
        }

        /// Reads a config from a YAML string, giving the `literal` view. Relative paths in it resolve against the
        /// current dir.
        pub fn fromYaml(ctx: Context, text: []const u8) Error!Owned(T) {
            return fromText(ctx, text, .yaml);
        }

        /// The config as pretty printed JSON, allocated with `allocator`.
        pub fn toJson(allocator: Allocator, config: T) Allocator.Error![]u8 {
            return json.Stringify.valueAlloc(allocator, config, .{ .whitespace = .indent_2, .emit_null_optional_fields = false });
        }

        /// The config as YAML, allocated with `allocator`.
        pub fn toYaml(allocator: Allocator, config: T) Allocator.Error![]u8 {
            var scratch: std.heap.ArenaAllocator = .init(allocator);
            defer scratch.deinit();
            return allocator.dupe(u8, try yaml.stringify(scratch.allocator(), try toValue(scratch.allocator(), config)));
        }

        /// Builds a config from the env alone, giving the `resolved` view. Env values are always strings and keys
        /// are lowercased, see `env.zig`. `env_scope` is layered over `env_prefix` as per `load`.
        pub fn fromEnv(ctx: Context, env_scope: ?[]const u8) Error!Owned(T) {
            const owned = try newOwned(ctx.gpa);
            errdefer owned.deinit();
            const arena = owned.arena.allocator();
            const instance = try env.layeredValue(arena, ctx.env, T.env_prefix, env_scope, ctx.diagnostics);
            owned.value.* = try resolvedValue(ctx, arena, instance, null, .{ .env = ctx.env });
            return owned.finish();
        }

        /// Builds the `resolved` view of `instance`, which is consumed: resolves its `${env:...}` references with
        /// `vars`, then validates, deserializes & hydrates it, before applying config wide defaults.
        /// A building block for loaders of their own.
        pub fn resolved(ctx: Context, instance: json.Value, base_dir: ?[]const u8, vars: interpolate.Vars) Error!Owned(T) {
            const owned = try newOwned(ctx.gpa);
            errdefer owned.deinit();
            const arena = owned.arena.allocator();
            owned.value.* = try resolvedValue(ctx, arena, try clone(arena, instance), base_dir, vars);
            return owned.finish();
        }

        fn fromText(ctx: Context, text: []const u8, kind: Format) Error!Owned(T) {
            const owned = try newOwned(ctx.gpa);
            errdefer owned.deinit();
            const arena = owned.arena.allocator();
            const instance = try parse(ctx, arena, try arena.dupe(u8, text), kind);
            owned.value.* = try literalValue(ctx, arena, instance, null);
            return owned.finish();
        }

        fn resolvedValue(ctx: Context, arena: Allocator, instance: json.Value, base_dir: ?[]const u8, vars: interpolate.Vars) Error!T {
            var value = instance;
            try interpolate.resolve(arena, &value, vars, secret_refs, ctx.diagnostics);
            var config = try deserialize(ctx, arena, value, base_dir, .resolved);
            if (@hasDecl(T, "applyDefaults")) try config.applyDefaults(arena);
            return config;
        }

        /// The `literal` view: `${env:...}` references are checked to be well formed but kept as written.
        fn literalValue(ctx: Context, arena: Allocator, instance: json.Value, base_dir: ?[]const u8) Error!T {
            try interpolate.check(arena, instance, ctx.diagnostics);
            return deserialize(ctx, arena, instance, base_dir, .literal);
        }

        fn deserialize(ctx: Context, arena: Allocator, instance: json.Value, base_dir: ?[]const u8, view: View) Error!T {
            try schema.validate(arena, T.schema, instance, ctx.diagnostics);
            var config = json.parseFromValueLeaky(T, arena, instance, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return errors.fail(ctx.diagnostics, error.Deserialize, .{ .parse = .{ .cause = @errorName(err) } }),
            };
            if (@hasDecl(T, "hydrate")) try config.hydrate(.{
                .arena = arena,
                .io = ctx.io,
                .base_dir = base_dir,
                .view = view,
                .diagnostics = ctx.diagnostics,
            });
            return config;
        }

        /// An arena & a slot for the value, which `finish` turns into an `Owned(T)`.
        const Pending = struct {
            arena: *std.heap.ArenaAllocator,
            value: *T,

            fn deinit(self: Pending) void {
                (Owned(T){ .arena = self.arena, .value = undefined }).deinit();
            }

            fn finish(self: Pending) Owned(T) {
                return .{ .arena = self.arena, .value = self.value.* };
            }
        };

        fn newOwned(gpa: Allocator) Allocator.Error!Pending {
            const arena = try gpa.create(std.heap.ArenaAllocator);
            arena.* = .init(gpa);
            errdefer {
                arena.deinit();
                gpa.destroy(arena);
            }
            return .{ .arena = arena, .value = try arena.allocator().create(T) };
        }
    };
}

/// The config as a JSON value, as it would be written to a file.
pub fn toValue(arena: Allocator, config: anytype) Allocator.Error!json.Value {
    const text = try json.Stringify.valueAlloc(arena, config, .{ .emit_null_optional_fields = false });
    return json.parseFromSliceLeaky(json.Value, arena, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // std.json always writes valid JSON.
    };
}

/// A deep copy of `value`, strings included.
pub fn clone(arena: Allocator, value: json.Value) Allocator.Error!json.Value {
    return switch (value) {
        .string => |s| .{ .string = try arena.dupe(u8, s) },
        .number_string => |s| .{ .number_string = try arena.dupe(u8, s) },
        .array => |array| blk: {
            var out: json.Array = try .initCapacity(arena, array.items.len);
            for (array.items) |item| out.appendAssumeCapacity(try clone(arena, item));
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            var out: json.ObjectMap = .empty;
            for (object.keys(), object.values()) |key, item| try out.put(arena, try arena.dupe(u8, key), try clone(arena, item));
            break :blk .{ .object = out };
        },
        else => value,
    };
}

const Format = enum { json, yaml };

fn format(path: []const u8) ?Format {
    const ext = std.fs.path.extension(path);
    if (std.mem.eql(u8, ext, ".json")) return .json;
    if (std.mem.eql(u8, ext, ".yaml") or std.mem.eql(u8, ext, ".yml")) return .yaml;
    return null;
}

fn parse(ctx: Context, arena: Allocator, text: []const u8, kind: Format) Error!json.Value {
    return switch (kind) {
        .yaml => yaml.parse(arena, text, ctx.diagnostics),
        .json => {
            var scanner: json.Scanner = .initCompleteInput(arena, text);
            var diag: json.Diagnostics = .{};
            scanner.enableDiagnostics(&diag);
            return json.parseFromTokenSourceLeaky(json.Value, arena, &scanner, .{ .allocate = .alloc_always }) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => errors.fail(ctx.diagnostics, error.ParseJson, .{ .parse = .{
                    .cause = try std.fmt.allocPrint(arena, "{s} at line {d} column {d}", .{ @errorName(err), diag.getLine(), diag.getColumn() }),
                } }),
            };
        },
    };
}

fn write(ctx: Context, path: []const u8, data: []const u8) Error!void {
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = data }) catch |err|
        return errors.fail(ctx.diagnostics, error.WriteConfig, .{ .path = .{ .path = path, .cause = err } });
}

/// `start_dir` made absolute, by default the current dir.
fn absolute(ctx: Context, arena: Allocator, start_dir: ?[]const u8) Error![]const u8 {
    if (start_dir) |dir| if (std.fs.path.isAbsolute(dir)) return dir;
    const cwd = std.process.currentPathAlloc(ctx.io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errors.fail(ctx.diagnostics, error.CurrentDir, .none),
    };
    return std.fs.path.resolveAlloc(arena, &.{ cwd, start_dir orelse "." });
}

const testing = std.testing;
const test_util = @import("test_util.zig");

/// A minimal config, with names unlikely to exist above the temp dir.
const TestConfig = struct {
    name: []const u8,

    pub const default_names: []const []const u8 = &.{ "doup-config-test.json", "doup-config-test.yaml", "doup-config-test.yml" };
    pub const env_prefix = "DOUP_CONFIG_TEST";
    pub const schema =
        \\{ "type": "object", "required": ["name"], "additionalProperties": false, "properties": { "name": { "type": "string" } } }
    ;
    const File = ConfigFile(TestConfig);
};

fn locate(e: *test_util.Env, start: []const u8) !?[]const u8 {
    const found = try TestConfig.File.locateFile(e.ctx(), start) orelse return null;
    defer testing.allocator.free(found);
    return try e.arena().dupe(u8, found);
}

fn expectPath(expected: ?[]const u8, actual: ?[]const u8) !void {
    if (expected == null or actual == null) return testing.expectEqual(expected == null, actual == null);
    try testing.expectEqualStrings(expected.?, actual.?);
}

test "locateFile finds a file in a parent dir" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "");
    try dir.mkdir("a/b");
    try expectPath(try dir.join(e.arena(), "doup-config-test.json"), try locate(e, try dir.join(e.arena(), "a/b")));
}

test "locateFile prefers the nearest dir" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "");
    try dir.write("a/doup-config-test.yml", "");
    try dir.mkdir("a/b");
    try expectPath(try dir.join(e.arena(), "a/doup-config-test.yml"), try locate(e, try dir.join(e.arena(), "a/b")));
}

test "locateFile prefers earlier names within a dir" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    for (TestConfig.default_names) |name| try dir.write(name, "");
    try expectPath(try dir.join(e.arena(), "doup-config-test.json"), try locate(e, dir.path));
    try dir.delete("doup-config-test.json");
    try expectPath(try dir.join(e.arena(), "doup-config-test.yaml"), try locate(e, dir.path));
}

test "locateFile skips dirs with a config name" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "");
    try dir.mkdir("a/doup-config-test.json");
    try expectPath(try dir.join(e.arena(), "doup-config-test.json"), try locate(e, try dir.join(e.arena(), "a")));
}

test "locateFile searches past git roots by default" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "");
    try dir.mkdir("repo/.git");
    try expectPath(try dir.join(e.arena(), "doup-config-test.json"), try locate(e, try dir.join(e.arena(), "repo")));
}

test "save writes yaml back to a yaml file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.yaml", "name: a\n");

    var config = try TestConfig.File.fromFile(e.ctx(), try dir.join(e.arena(), "doup-config-test.yaml"));
    defer config.deinit();
    config.value.name = "b";
    try config.save(e.ctx());

    try testing.expectEqualStrings("name: b\n", try dir.read(e.arena(), "doup-config-test.yaml"));
    const again = try TestConfig.File.fromFile(e.ctx(), config.source.?);
    defer again.deinit();
    try testing.expectEqualStrings("b", again.value.name);
}

test "save keeps the comments of a yaml file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.yml", "# A comment.\nname: a # the name\n");

    var config = try TestConfig.File.fromFile(e.ctx(), try dir.join(e.arena(), "doup-config-test.yml"));
    defer config.deinit();
    config.value.name = "b";
    try config.save(e.ctx());
    try testing.expectEqualStrings("# A comment.\nname: b # the name\n", try dir.read(e.arena(), "doup-config-test.yml"));
}

test "save writes json back to a json file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "{\"name\":\"a\"}");

    var config = try TestConfig.File.fromFile(e.ctx(), try dir.join(e.arena(), "doup-config-test.json"));
    defer config.deinit();
    config.value.name = "b";
    try config.save(e.ctx());
    try testing.expectEqualStrings("{\n  \"name\": \"b\"\n}", try dir.read(e.arena(), "doup-config-test.json"));
}

test "save without a source fails" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try TestConfig.File.fromJson(e.ctx(), "{\"name\":\"a\"}");
    defer config.deinit();
    try testing.expectError(error.NoSource, config.save(e.ctx()));
}

test "toFile rejects an unsupported extension" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const path = try dir.join(e.arena(), "doup-config-test.toml");
    try testing.expectError(error.UnsupportedExtension, TestConfig.File.toFile(e.ctx(), .{ .name = "a" }, path));
    try testing.expectEqualStrings(path, e.diagnostics.detail.path.path);
    try testing.expect(!dir.exists("doup-config-test.toml"));
}

test "load resolves references while the file keeps them for saving" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "NAME", "resolved" }});
    defer e.deinit();
    try dir.write("doup-config-test.yaml", "name: ${env:NAME}\n");

    const loaded = try TestConfig.File.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    try testing.expectEqualStrings("resolved", loaded.merged.value.name);
    try testing.expectEqual(null, loaded.merged.source);
    const literal = loaded.file.?;
    try testing.expectEqualStrings("${env:NAME}", literal.value.name);
    try literal.save(e.ctx());
    const again = try TestConfig.File.fromFile(e.ctx(), literal.source.?);
    defer again.deinit();
    try testing.expectEqualStrings("${env:NAME}", again.value.name);
}

test "env overrides may hold references" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "NAME", "resolved" }, .{ "DOUP_CONFIG_TEST_NAME", "x-${env:NAME}" } });
    defer e.deinit();
    const loaded = try TestConfig.File.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    try testing.expectEqual(null, loaded.file);
    try testing.expectEqualStrings("x-resolved", loaded.merged.value.name);
}

test "unset references fail to load but not to read the file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "{ \"name\": \"${env:UNSET}\" }");
    const file = try TestConfig.File.fromFile(e.ctx(), try dir.join(e.arena(), "doup-config-test.json"));
    file.deinit();

    try testing.expectError(error.UnsetEnvVar, TestConfig.File.load(e.ctx(), .{ .start_dir = dir.path }));
    try testing.expectEqualStrings("UNSET", e.diagnostics.detail.env_ref.name);
    try testing.expectEqualStrings("/name", e.diagnostics.detail.env_ref.pointer);
}

test "malformed references fail to read the file, naming it" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "{ \"name\": \"${env:NAME\" }");
    const path = try dir.join(e.arena(), "doup-config-test.json");
    try testing.expectError(error.InvalidInterpolation, TestConfig.File.fromFile(e.ctx(), path));
    try testing.expectEqualStrings(path, e.diagnostics.file.?);
}

test "parse errors name the file and where" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("doup-config-test.json", "{ \"name\": ");
    const path = try dir.join(e.arena(), "doup-config-test.json");
    try testing.expectError(error.ParseJson, TestConfig.File.fromFile(e.ctx(), path));
    try testing.expectEqualStrings(path, e.diagnostics.file.?);
    try testing.expect(std.mem.indexOf(u8, e.diagnostics.detail.parse.cause, "line 1") != null);
}

test "missing files fail to read" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try testing.expectError(error.ReadConfig, TestConfig.File.fromFile(e.ctx(), try dir.join(e.arena(), "nope.json")));
    try testing.expectEqual(error.FileNotFound, e.diagnostics.detail.path.cause.?);
}

test "fromEnv builds the resolved view from the env alone" {
    const e = try test_util.Env.init(&.{ .{ "DOUP_CONFIG_TEST_NAME", "a" }, .{ "DOUP_CONFIG_TEST_0_NAME", "b" } });
    defer e.deinit();
    const plain = try TestConfig.File.fromEnv(e.ctx(), null);
    defer plain.deinit();
    try testing.expectEqualStrings("a", plain.value.name);
    const scoped = try TestConfig.File.fromEnv(e.ctx(), "DOUP_CONFIG_TEST_0");
    defer scoped.deinit();
    try testing.expectEqualStrings("b", scoped.value.name);
}
