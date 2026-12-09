//! The bot config, `doupbot.{json,yaml,yml}`: which repos the bot updates, how to authenticate to each, which Git
//! backend to use, how much work to do at once, & the secrets & network access shared by every plugin.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const env = @import("env.zig");
const file = @import("file.zig");
const interpolate = @import("interpolate.zig");
const network = @import("network.zig");
const ssh_key = @import("ssh_key.zig");
const Error = errors.Error;

/// Configuration to bootstrap the doup dependency updater bot, see `schemas/bot.schema.json`.
pub const DoupBotConfigFile = struct {
    const Self = @This();

    /// The JSON schema the file says it conforms to, kept so it round trips.
    @"$schema": ?[]const u8 = null,

    /// The auth shared by every repo that has none of its own, see `DoupBotAuth`. In the resolved view it has
    /// already been copied into those repos' `auth`.
    auth: ?DoupBotAuth = null,

    /// The git implementation used to clone every repo.
    git_backend: GitBackendKind = .git_cli,

    /// Limits how much work doup does at once.
    concurrency: Concurrency = .{},

    /// Which env vars the doup config of each repo may reference with `${env:...}`, see `RepoEnv`.
    repo_env: RepoEnv = .default,

    /// Secrets that plugins may use without ever seeing them, by name. A repo's doup config references one in a
    /// plugin's `with` as `${secret:NAME}`.
    secrets: json.ArrayHashMap(network.BotSecret) = .{},

    /// Network access shared by every plugin of every repo.
    network: network.BotNetwork = .{},

    /// The proxy every plugin reaches the network through.
    proxy: network.ProxyConfig = .{},

    /// The git repositories that the bot will update.
    repos: []DoupBotRepo = &.{},

    pub const default_names: []const []const u8 = &.{ "doupbot.json", "doupbot.yaml", "doupbot.yml" };
    pub const env_prefix = "DOUP_BOT";
    pub const schema = @embedFile("schemas/bot.schema.json");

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

    /// Like `load`, but a config with no repos is fine when no config file is found, rather than a schema error. So
    /// the file is optional, while `DOUP_BOT_*` env vars (eg: the git backend) still apply. For running doup against
    /// a local repo, which needs no repos.
    pub fn loadOrDefault(ctx: file.Context, options: file.LoadOptions) Error!Loaded {
        var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const overrides = try env.layeredValue(arena, ctx.env, env_prefix, options.env_scope, ctx.diagnostics);

        const has_repos = overrides == .object and overrides.object.contains("repos");
        const path = try locateFile(ctx, options.start_dir);
        if (path) |p| ctx.gpa.free(p);
        if (has_repos or path != null) return File.loadWithEnv(ctx, options, overrides);

        // The schema demands a repo, so one stands in while the env is validated & is then dropped.
        var placeholder: json.ObjectMap = .empty;
        try placeholder.put(arena, "origin", .{ .string = "https://localhost/placeholder.git" });
        var repos: json.Array = .init(arena);
        try repos.append(.{ .object = placeholder });
        var merged: json.Value = .{ .object = .empty };
        try merged.object.put(arena, "repos", .{ .array = repos });
        try env.merge(arena, &merged, overrides);
        var owned = try File.resolved(ctx, merged, null, .{ .env = ctx.env, .policy = options.env_policy });
        owned.value.repos = &.{};
        return .{ .file = null, .merged = owned };
    }

    /// Reads any `key_path` into `key`, checks every SSH key is a usable OpenSSH key & every network rule is valid.
    pub fn hydrate(self: *Self, h: file.Hydrate) Error!void {
        for (self.secrets.map.keys(), self.secrets.map.values()) |name, secret| {
            const pointer = try std.fmt.allocPrint(h.arena, "/secrets/{s}/hosts", .{name});
            try network.checkRules(h.arena, secret.hosts, pointer, h.view, h.diagnostics);
        }
        try network.checkRules(h.arena, self.network.allow, "/network/allow", h.view, h.diagnostics);
        try network.checkRules(h.arena, self.network.deny, "/network/deny", h.view, h.diagnostics);
        if (self.auth) |*auth| if (auth.ssh) |*ssh| try ssh.hydrate(h);
        for (self.repos) |*repo| if (repo.auth) |*auth| switch (auth.*) {
            .ssh => |*ssh| try ssh.hydrate(h),
            .https => {},
        };
    }

    /// Gives every repo without an `auth` of its own the shared auth for its kind of origin, if there is one.
    pub fn applyDefaults(self: *Self, _: Allocator) Error!void {
        const shared = self.auth orelse return;
        for (self.repos) |*repo| {
            if (repo.auth == null) repo.auth = shared.forOrigin(repo.origin);
        }
    }

    /// Leaves out everything that has its default value, except `repos`.
    pub fn jsonStringify(self: Self, jws: anytype) !void {
        try jws.beginObject();
        if (self.@"$schema") |uri| {
            try jws.objectField("$schema");
            try jws.write(uri);
        }
        if (self.auth) |auth| {
            try jws.objectField("auth");
            try jws.write(auth);
        }
        if (self.git_backend != .git_cli) {
            try jws.objectField("git_backend");
            try jws.write(self.git_backend);
        }
        if (!std.meta.eql(self.concurrency, Concurrency{})) {
            try jws.objectField("concurrency");
            try jws.write(self.concurrency);
        }
        if (!self.repo_env.isDefault()) {
            try jws.objectField("repo_env");
            try jws.write(self.repo_env);
        }
        if (self.secrets.map.count() > 0) {
            try jws.objectField("secrets");
            try jws.write(self.secrets);
        }
        if (!self.network.isDefault()) {
            try jws.objectField("network");
            try jws.write(self.network);
        }
        if (!self.proxy.isDefault()) {
            try jws.objectField("proxy");
            try jws.write(self.proxy);
        }
        try jws.objectField("repos");
        try jws.write(self.repos);
        try jws.endObject();
    }
};

/// Which git implementation to use.
pub const GitBackendKind = enum {
    /// Shells out to the `git` executable.
    git_cli,

    /// Uses the `grit` implementation.
    grit,
};

/// Which env vars the doup config of each repo may reference with `${env:...}`. Written as `allow_any` or a list of
/// names.
///
/// A repo's config is written by anyone who can commit to the repo, while the bot's env may hold secrets for every
/// repo (eg: their `auth`). So by default a repo's config may reference no env vars at all, see `policy`. The bot
/// config itself is trusted & may always reference any.
pub const RepoEnv = union(enum) {
    /// Any env var, accepting that anyone who can commit to a repo can read every secret the bot has.
    allow_any,

    /// Only these env vars. The default, with none.
    allow: []const []const u8,

    pub const default: RepoEnv = .{ .allow = &.{} };

    pub fn isDefault(self: RepoEnv) bool {
        return self == .allow and self.allow.len == 0;
    }

    /// Whether a repo's config may reference the env var `name`.
    pub fn allows(self: RepoEnv, name: []const u8) bool {
        return switch (self) {
            .allow_any => true,
            .allow => |names| for (names) |allowed| {
                if (std.mem.eql(u8, allowed, name)) break true;
            } else false,
        };
    }

    /// The policy to load a repo's config with, see `file.LoadOptions.env_policy`. `self` must outlive it.
    pub fn policy(self: *const RepoEnv) interpolate.EnvPolicy {
        return .{ .context = self, .allowsFn = struct {
            fn allows(context: ?*const anyopaque, name: []const u8) bool {
                const repo_env: *const RepoEnv = @ptrCast(@alignCast(context.?));
                return repo_env.allows(name);
            }
        }.allows };
    }

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !RepoEnv {
        if (source == .string) {
            if (std.mem.eql(u8, source.string, "allow_any")) return .allow_any;
            return error.InvalidEnumTag;
        }
        return .{ .allow = try json.innerParseFromValue([]const []const u8, allocator, source, options) };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !RepoEnv {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: RepoEnv, jws: anytype) !void {
        switch (self) {
            .allow_any => try jws.write("allow_any"),
            .allow => |names| try jws.write(names),
        }
    }
};

/// Limits how much work doup does at once, see the schema for what each limit covers. Every limit is 1 or more.
pub const Concurrency = struct {
    /// The maximum number of repos updated at once.
    repos: usize = 4,

    /// The maximum number of plugin calls in flight at once, per repo.
    plugin_calls: usize = 8,

    /// The maximum number of dependency updates applied at once, across every repo.
    apply_updates: usize = 2,

    /// The maximum number of git operations that reach a repo's remote at once (eg: fetches, pushes), per repo.
    git_operations: usize = 4,
};

pub const DoupBotRepo = struct {
    /// The git origin URL (https or ssh accepted). If no authentication details are given, doup assumes git is
    /// already configured correctly.
    origin: []const u8,

    /// The authentication strategy to use against the origin. When `null`, the config's shared `DoupBotAuth` for the
    /// origin's kind is used, if there is one.
    auth: ?DoupBotRepoAuth = null,
};

/// Auth shared by every repo that has no `auth` of its own: a repo with an `http(s)://` origin uses `https` & any
/// other repo `ssh`. A repo's own `auth` always replaces it whole.
pub const DoupBotAuth = struct {
    /// Used by every repo with an `http://` or `https://` origin & no auth of its own.
    https: ?HttpsAuth = null,

    /// Used by every repo with an SSH origin & no auth of its own.
    ssh: ?SshAuth = null,

    /// The auth that a repo at `origin`, with none of its own, uses.
    pub fn forOrigin(self: DoupBotAuth, origin: []const u8) ?DoupBotRepoAuth {
        if (isHttp(origin)) return if (self.https) |https| .{ .https = https } else null;
        return if (self.ssh) |ssh| .{ .ssh = ssh } else null;
    }
};

fn isHttp(origin: []const u8) bool {
    return std.mem.startsWith(u8, origin, "https://") or std.mem.startsWith(u8, origin, "http://");
}

/// How to authenticate to a repo's origin, `https` for an `http(s)://` origin & `ssh` otherwise.
pub const DoupBotRepoAuth = union(enum) {
    https: HttpsAuth,
    ssh: SshAuth,

    pub fn jsonParseFromValue(allocator: Allocator, source: json.Value, options: json.ParseOptions) !DoupBotRepoAuth {
        if (source != .object) return error.UnexpectedToken;
        if (source.object.contains("user") or source.object.contains("pass")) {
            return .{ .https = try json.innerParseFromValue(HttpsAuth, allocator, source, options) };
        }
        return .{ .ssh = try json.innerParseFromValue(SshAuth, allocator, source, options) };
    }

    pub fn jsonParse(allocator: Allocator, source: anytype, options: json.ParseOptions) !DoupBotRepoAuth {
        return jsonParseFromValue(allocator, try json.Value.jsonParse(allocator, source, options), options);
    }

    pub fn jsonStringify(self: DoupBotRepoAuth, jws: anytype) !void {
        switch (self) {
            inline else => |auth| try jws.write(auth),
        }
    }
};

/// Basic credentials for an HTTPS origin.
pub const HttpsAuth = struct {
    /// The username to use with a HTTPS origin.
    user: []const u8,

    /// The password to use with a HTTPS origin.
    pass: []const u8,
};

/// A private key for an SSH origin.
pub const SshAuth = struct {
    /// The private key to use with an SSH origin, in OpenSSH format. Must not be protected by a passphrase.
    /// Always set once loaded, even when it was given as a `key_path`.
    key: ?[]const u8 = null,

    /// Set when the key was given as a file path, so that it round trips as a path.
    key_path: ?[]const u8 = null,

    /// Reads any `key_path` into `key` & checks the key is a usable OpenSSH key.
    ///
    /// In the literal view, a key or path that uses `${env:...}` is left alone, as it is not resolved yet.
    fn hydrate(self: *SshAuth, h: file.Hydrate) Error!void {
        const uses_refs = (if (self.key) |key| interpolate.hasRefs(key) else false) or
            (if (self.key_path) |key_path| interpolate.hasRefs(key_path) else false);
        if (h.view == .literal and uses_refs) return;

        var found_at: ?[]const u8 = null;
        if (self.key_path) |key_path| {
            const found = try readKey(h, key_path);
            self.key = found.text;
            found_at = found.path;
        }
        var reason: []const u8 = "";
        ssh_key.validate(h.arena, self.key orelse "", &reason) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.EncryptedSshKey => return errors.fail(h.diagnostics, error.EncryptedSshKey, .{ .ssh_key = .{ .path = found_at } }),
            error.InvalidSshKey => return errors.fail(h.diagnostics, error.InvalidSshKey, .{ .ssh_key = .{ .path = found_at, .reason = reason } }),
        };
    }

    /// The schema allows `key` or `key_path` but never both, so only one is written back out.
    pub fn jsonStringify(self: SshAuth, jws: anytype) !void {
        try jws.beginObject();
        if (self.key_path) |key_path| {
            try jws.objectField("key_path");
            try jws.write(key_path);
        } else if (self.key) |key| {
            try jws.objectField("key");
            try jws.write(key);
        }
        try jws.endObject();
    }
};

/// Reads the key file at `key_path`, returning the path it was found at & its contents.
///
/// A relative `key_path` is looked for in `base_dir` (the config file's dir) first, then in the current dir. Only a
/// missing file moves on to the next place; any other error is returned.
fn readKey(h: file.Hydrate, key_path: []const u8) Error!struct { path: []const u8, text: []const u8 } {
    var searched: std.ArrayList([]const u8) = .empty;
    if (h.base_dir) |base_dir| if (!std.fs.path.isAbsolute(key_path)) {
        try searched.append(h.arena, try std.fs.path.join(h.arena, &.{ base_dir, key_path }));
    };
    if (searched.items.len == 0 or !std.mem.eql(u8, searched.items[0], key_path)) try searched.append(h.arena, key_path);

    for (searched.items) |path| {
        const text = Io.Dir.cwd().readFileAlloc(h.io, path, h.arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            error.OutOfMemory => return error.OutOfMemory,
            else => return errors.fail(h.diagnostics, error.ReadSshKey, .{ .path = .{ .path = path, .cause = err } }),
        };
        return .{ .path = path, .text = text };
    }
    return errors.fail(h.diagnostics, error.SshKeyNotFound, .{ .ssh_key_not_found = .{ .path = key_path, .searched = searched.items } });
}

const testing = std.testing;
const test_util = @import("test_util.zig");
const schema_validate = @import("schema.zig").validate;
const test_keys = ssh_key.test_keys;
const Bot = DoupBotConfigFile;

/// `text` as a JSON string literal.
fn quoted(arena: Allocator, text: []const u8) ![]const u8 {
    return json.Stringify.valueAlloc(arena, text, .{});
}

/// A config with just the one repo.
fn configJson(arena: Allocator, repo: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{{\"repos\":[{s}]}}", .{repo});
}

fn schemaValid(arena: Allocator, instance: []const u8) !bool {
    const value = try json.parseFromSliceLeaky(json.Value, arena, instance, .{});
    schema_validate(arena, Bot.schema, value, null) catch |err| switch (err) {
        error.SchemaViolation => return false,
        else => return err,
    };
    return true;
}

fn expectJsonRoundTrip(e: *test_util.Env, config: Bot) !void {
    const text = try Bot.toJson(e.arena(), config);
    const again = try Bot.fromJson(e.ctx(), text);
    defer again.deinit();
    try testing.expectEqualStrings(text, try Bot.toJson(e.arena(), again.value));
}

fn expectYamlRoundTrip(e: *test_util.Env, config: Bot) !void {
    const again = try Bot.fromYaml(e.ctx(), try Bot.toYaml(e.arena(), config));
    defer again.deinit();
    try testing.expectEqualStrings(try Bot.toJson(e.arena(), config), try Bot.toJson(e.arena(), again.value));
}

fn expectHttps(auth: ?DoupBotRepoAuth, user: []const u8, pass: []const u8) !void {
    try testing.expectEqualStrings(user, auth.?.https.user);
    try testing.expectEqualStrings(pass, auth.?.https.pass);
}

/// Writes `doupbot.json` with one repo, then loads it with `vars` as the env.
fn loadWith(dir: *test_util.TmpDir, e: *test_util.Env) !Bot.Loaded {
    try dir.write("doupbot.json", "{\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}");
    return Bot.load(e.ctx(), .{ .start_dir = dir.path });
}

test "none auth round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), "{\"origin\":\"https://github.com/a/b.git\"}"));
    defer config.deinit();
    try testing.expectEqual(null, config.value.repos[0].auth);
    try expectJsonRoundTrip(e, config.value);
}

test "https auth round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), "{\"origin\":\"https://github.com/a/b.git\",\"auth\":{\"user\":\"u\",\"pass\":\"p\"}}"));
    defer config.deinit();
    try expectHttps(config.value.repos[0].auth, "u", "p");
    try expectYamlRoundTrip(e, config.value);
}

test "inline ssh key round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const repo = try std.fmt.allocPrint(e.arena(), "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key\":{s}}}}}", .{try quoted(e.arena(), test_keys.ed25519)});
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), repo));
    defer config.deinit();
    const ssh = config.value.repos[0].auth.?.ssh;
    try testing.expectEqualStrings(test_keys.ed25519, ssh.key.?);
    try testing.expectEqual(null, ssh.key_path);
    try expectJsonRoundTrip(e, config.value);
    try expectYamlRoundTrip(e, config.value);
}

test "ssh key_path is read and round trips as a path" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("id_ed25519", test_keys.ed25519);
    const path = try dir.join(e.arena(), "id_ed25519");

    const repo = try std.fmt.allocPrint(e.arena(), "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key_path\":{s}}}}}", .{try quoted(e.arena(), path)});
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), repo));
    defer config.deinit();
    const ssh = config.value.repos[0].auth.?.ssh;
    try testing.expectEqualStrings(test_keys.ed25519, ssh.key.?);
    try testing.expectEqualStrings(path, ssh.key_path.?);

    const out = try json.parseFromSliceLeaky(json.Value, e.arena(), try Bot.toJson(e.arena(), config.value), .{});
    const auth = out.object.get("repos").?.array.items[0].object.get("auth").?.object;
    try testing.expectEqual(1, auth.count());
    try testing.expectEqualStrings(path, auth.get("key_path").?.string);
}

test "ssh key file with invalid contents is rejected" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("id_ed25519", "not a key");
    const path = try dir.join(e.arena(), "id_ed25519");
    const repo = try std.fmt.allocPrint(e.arena(), "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key_path\":{s}}}}}", .{try quoted(e.arena(), path)});
    try testing.expectError(error.InvalidSshKey, Bot.fromJson(e.ctx(), try configJson(e.arena(), repo)));
    try testing.expectEqualStrings(path, e.diagnostics.detail.ssh_key.path.?);
}

test "missing ssh key file is rejected" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try testing.expectError(error.SshKeyNotFound, Bot.fromJson(e.ctx(), try configJson(e.arena(), "{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"key_path\":\"/does/not/exist\"}}")));
    const detail = e.diagnostics.detail.ssh_key_not_found;
    try testing.expectEqualStrings("/does/not/exist", detail.path);
    try testing.expectEqual(1, detail.searched.len);
    try testing.expectEqualStrings("/does/not/exist", detail.searched[0]);
}

/// Writes `doupbot.json` into `dir`, with one repo using `key_path`.
fn writeKeyPathConfig(dir: *test_util.TmpDir, e: *test_util.Env, key_path: []const u8) !void {
    const repo = try std.fmt.allocPrint(e.arena(), "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key_path\":{s}}}}}", .{try quoted(e.arena(), key_path)});
    try dir.write("doupbot.json", try configJson(e.arena(), repo));
}

// Tests run in the repo's root, so a relative `build.zig` exists in the current dir but is not a key.

test "relative key_path resolves against the config file dir first" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try dir.write("build.zig", test_keys.ed25519);
    try writeKeyPathConfig(dir, e, "build.zig");

    const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    for ([_]Bot{ loaded.merged.value, loaded.file.?.value }) |config| {
        const ssh = config.repos[0].auth.?.ssh;
        try testing.expectEqualStrings(test_keys.ed25519, ssh.key.?);
        try testing.expectEqualStrings("build.zig", ssh.key_path.?);
    }
}

test "relative key_path falls back to the current dir" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try writeKeyPathConfig(dir, e, "build.zig");
    try testing.expectError(error.InvalidSshKey, Bot.fromFile(e.ctx(), try dir.join(e.arena(), "doupbot.json")));
    try testing.expectEqualStrings("build.zig", e.diagnostics.detail.ssh_key.path.?);
}

test "relative key_path found in neither dir lists both" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try writeKeyPathConfig(dir, e, "missing_key");
    try testing.expectError(error.SshKeyNotFound, Bot.fromFile(e.ctx(), try dir.join(e.arena(), "doupbot.json")));
    const searched = e.diagnostics.detail.ssh_key_not_found.searched;
    try testing.expectEqual(2, searched.len);
    try testing.expectEqualStrings(try dir.join(e.arena(), "missing_key"), searched[0]);
    try testing.expectEqualStrings("missing_key", searched[1]);
}

test "encrypted ssh key is rejected" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const repo = try std.fmt.allocPrint(e.arena(), "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key\":{s}}}}}", .{try quoted(e.arena(), test_keys.encrypted)});
    try testing.expectError(error.EncryptedSshKey, Bot.fromJson(e.ctx(), try configJson(e.arena(), repo)));
    try testing.expectEqual(null, e.diagnostics.detail.ssh_key.path);
}

test "parses the documented yaml" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    var indented: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, test_keys.ed25519, "\n"), '\n');
    while (lines.next()) |line| try indented.print(e.arena(), "        {s}\n", .{line});
    const yaml_text = try std.fmt.allocPrint(e.arena(),
        \\$schema: ./path/to/bot.schema.json
        \\repos:
        \\  - origin: https://forge-provider.com/path/to/repo.git
        \\  - origin: https://forge-provider.com/path/to/repo.git
        \\    auth:
        \\      user: foo
        \\      pass: bar
        \\  - origin: git@forge-provider.com:path/to/repo.git
        \\    auth:
        \\      key: |
        \\{s}
    , .{indented.items});
    const config = try Bot.fromYaml(e.ctx(), yaml_text);
    defer config.deinit();
    try testing.expectEqual(3, config.value.repos.len);
    try testing.expectEqual(null, config.value.repos[0].auth);
    try testing.expectEqualStrings(test_keys.ed25519, config.value.repos[2].auth.?.ssh.key.?);
    try testing.expectEqualStrings("./path/to/bot.schema.json", config.value.@"$schema".?);
    try expectYamlRoundTrip(e, config.value);
}

test "git_backend defaults to git_cli and round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), "{\"origin\":\"https://github.com/a/b.git\"}"));
    defer config.deinit();
    try testing.expectEqual(GitBackendKind.git_cli, config.value.git_backend);
    try testing.expect(std.mem.indexOf(u8, try Bot.toJson(e.arena(), config.value), "git_backend") == null);

    const grit = try Bot.fromJson(e.ctx(), "{\"git_backend\":\"grit\",\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}");
    defer grit.deinit();
    try testing.expectEqual(GitBackendKind.grit, grit.value.git_backend);
    try expectJsonRoundTrip(e, grit.value);
}

test "concurrency defaults and round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const config = try Bot.fromJson(e.ctx(), try configJson(e.arena(), "{\"origin\":\"https://github.com/a/b.git\"}"));
    defer config.deinit();
    try testing.expectEqual(Concurrency{}, config.value.concurrency);
    try testing.expect(std.mem.indexOf(u8, try Bot.toJson(e.arena(), config.value), "concurrency") == null);

    const set = try Bot.fromJson(e.ctx(),
        \\{"concurrency":{"repos":1,"apply_updates":3,"git_operations":2},"repos":[{"origin":"https://github.com/a/b.git"}]}
    );
    defer set.deinit();
    try testing.expectEqual(Concurrency{ .repos = 1, .apply_updates = 3, .git_operations = 2 }, set.value.concurrency);
    try expectYamlRoundTrip(e, set.value);
}

test "concurrency can be set from the env" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_CONCURRENCY__PLUGIN_CALLS", "16" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try testing.expectEqual(16, loaded.merged.value.concurrency.plugin_calls);
    try testing.expectEqual((Concurrency{}).repos, loaded.merged.value.concurrency.repos);
}

test "schema rejects invalid concurrency" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "0", "-1", "1.5", "\"0\"", "\"x\"", "\" 1\"" }) |value| {
        const config = try std.fmt.allocPrint(a, "{{\"concurrency\":{{\"repos\":{s}}},\"repos\":[{{\"origin\":\"https://github.com/a/b.git\"}}]}}", .{value});
        testing.expect(!try schemaValid(a, config)) catch |err| {
            std.debug.print("{s} should be invalid\n", .{value});
            return err;
        };
    }
    try testing.expect(!try schemaValid(a, "{\"concurrency\":{\"threads\":2},\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}"));
}

test "schema rejects an unknown git_backend" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try schemaValid(arena.allocator(), "{\"git_backend\":\"libgit2\",\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}"));
}

test "schema requires at least one repo" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect(!try schemaValid(arena.allocator(), "{}"));
    try testing.expect(!try schemaValid(arena.allocator(), "{\"repos\":[]}"));
}

test "schema rejects unknown keys" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(try schemaValid(a, "{\"$schema\":\"./s.json\",\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}"));
    try testing.expect(!try schemaValid(a, "{\"log\":\"x\",\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}"));
    try testing.expect(!try schemaValid(a, "{\"repos\":[{\"origin\":\"https://github.com/a/b.git\",\"x\":\"y\"}]}"));
}

test "schema accepts every kind of origin" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "https://github.com/a/b.git", "http://a/b.git", "ssh://git@github.com/a/b.git", "git@github.com:a/b.git", "a.b-c_d@x-y.z:p" }) |origin| {
        try testing.expect(try schemaValid(a, try configJson(a, try std.fmt.allocPrint(a, "{{\"origin\":\"{s}\"}}", .{origin}))));
    }
    for ([_][]const u8{ "ftp://a/b.git", "/a/b.git", "github.com:a/b.git", "@x:y" }) |origin| {
        try testing.expect(!try schemaValid(a, try configJson(a, try std.fmt.allocPrint(a, "{{\"origin\":\"{s}\"}}", .{origin}))));
    }
}

test "schema rejects mismatched auth" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const key = try quoted(a, test_keys.ed25519);
    for ([_][]const u8{
        "{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"user\":\"u\",\"pass\":\"p\"}}",
        try std.fmt.allocPrint(a, "{{\"origin\":\"https://github.com/a/b.git\",\"auth\":{{\"key\":{s}}}}}", .{key}),
        "{\"origin\":\"https://github.com/a/b.git\",\"auth\":{\"key_path\":\"/k\"}}",
        "{\"origin\":\"https://github.com/a/b.git\",\"auth\":{\"user\":\"u\"}}",
        try std.fmt.allocPrint(a, "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key\":{s},\"key_path\":\"/k\"}}}}", .{key}),
        "{\"origin\":\"git@github.com:a/b.git\",\"auth\":{}}",
        "{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"key\":\"/k\"}}",
        "{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"key_path\":\"\"}}",
    }) |repo| {
        testing.expect(!try schemaValid(a, try configJson(a, repo))) catch |err| {
            std.debug.print("{s} should be invalid\n", .{repo});
            return err;
        };
    }
}

test "schema key only accepts openssh key text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { key: []const u8, valid: bool };
    for ([_]Case{
        .{ .key = test_keys.ed25519, .valid = true },
        .{ .key = test_keys.rsa, .valid = true },
        .{ .key = "${env:SSH_KEY}", .valid = true },
        .{ .key = "/home/me/.ssh/id_ed25519", .valid = false },
        .{ .key = "not a key", .valid = false },
        .{ .key = "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----", .valid = false },
    }) |case| {
        const repo = try std.fmt.allocPrint(a, "{{\"origin\":\"git@github.com:a/b.git\",\"auth\":{{\"key\":{s}}}}}", .{try quoted(a, case.key)});
        try testing.expectEqual(case.valid, try schemaValid(a, try configJson(a, repo)));
    }
}

test "secrets, network and proxy load from the file and env" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{
        .{ "TOKEN", "ghp_x" },
        .{ "DOUP_BOT_SECRETS__NPM__VALUE", "npm_x" },
        .{ "DOUP_BOT_SECRETS__NPM__HOSTS__0", "registry.npmjs.org" },
        .{ "DOUP_BOT_PROXY__CACHE", "false" },
        .{ "DOUP_BOT_PROXY__DISABLED", "true" },
    });
    defer e.deinit();
    try dir.write("doupbot.json",
        \\{
        \\  "secrets": {
        \\    "github_token": { "value": "${env:TOKEN}", "hosts": ["api.github.com"] },
        \\    "jfrog": {
        \\      "oidc": { "provider": "jfrog", "url": "https://acme.jfrog.io", "provider_name": "github" },
        \\      "hosts": ["acme.jfrog.io"]
        \\    }
        \\  },
        \\  "network": { "allow": ["*.github.com"], "deny": ["169.254.169.254"] },
        \\  "repos": [{ "origin": "https://github.com/a/b.git" }]
        \\}
    );
    const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();

    const merged = loaded.merged.value;
    try testing.expectEqualStrings("ghp_x", merged.secrets.map.get("github_token").?.source.value);
    try testing.expectEqualStrings("registry.npmjs.org", merged.secrets.map.get("npm").?.hosts[0]);
    try testing.expect(merged.secrets.map.get("jfrog").?.source == .oidc);
    try testing.expectEqualStrings("*.github.com", merged.network.allow[0]);
    try testing.expectEqualStrings("169.254.169.254", merged.network.deny[0]);
    try testing.expectEqual(network.ProxyCache.off, merged.proxy.cache);
    try testing.expect(merged.proxy.disabled);
    // The file keeps its env refs, so saving it never writes a secret.
    const literal = loaded.file.?.value;
    try testing.expectEqualStrings("${env:TOKEN}", literal.secrets.map.get("github_token").?.source.value);
    try testing.expect(std.mem.indexOf(u8, try Bot.toJson(e.arena(), literal), "ghp_x") == null);
}

test "invalid network rules and secret names are rejected" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    try testing.expectError(error.InvalidNetworkRule, Bot.fromJson(e.ctx(), "{\"network\":{\"allow\":[\"not a host\"]},\"repos\":[{\"origin\":\"https://a/b.git\"}]}"));
    try testing.expectEqualStrings("/network/allow/0", e.diagnostics.detail.network_rule.pointer);
    try testing.expectError(error.InvalidNetworkRule, Bot.fromJson(e.ctx(), "{\"network\":{\"deny\":[\"not a host\"]},\"repos\":[{\"origin\":\"https://a/b.git\"}]}"));
    try testing.expectEqualStrings("/network/deny/0", e.diagnostics.detail.network_rule.pointer);
    try testing.expectError(error.InvalidNetworkRule, Bot.fromJson(e.ctx(), "{\"secrets\":{\"a\":{\"value\":\"x\",\"hosts\":[\"a b\"]}},\"repos\":[{\"origin\":\"https://a/b.git\"}]}"));
    try testing.expectEqualStrings("/secrets/a/hosts/0", e.diagnostics.detail.network_rule.pointer);

    for ([_][]const u8{ "GitHub", "1x", "a-b" }) |name| {
        const config = try std.fmt.allocPrint(e.arena(), "{{\"secrets\":{{\"{s}\":{{\"value\":\"x\",\"hosts\":[\"a.com\"]}}}},\"repos\":[{{\"origin\":\"https://a/b.git\"}}]}}", .{name});
        try testing.expectError(error.SchemaViolation, Bot.fromJson(e.ctx(), config));
    }
    try testing.expectError(error.SchemaViolation, Bot.fromJson(e.ctx(), "{\"secrets\":{\"a\":{\"value\":\"x\",\"hosts\":[]}},\"repos\":[{\"origin\":\"https://a/b.git\"}]}"));
}

test "shared auth is used by repos without their own once resolved" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "TOKEN", "abc" }});
    defer e.deinit();
    try dir.write("id_ed25519", test_keys.ed25519);
    const key_path = try dir.join(e.arena(), "id_ed25519");
    const config_text = try std.fmt.allocPrint(e.arena(),
        \\{{"auth":{{"https":{{"user":"x-access-token","pass":"${{env:TOKEN}}"}},"ssh":{{"key_path":{s}}}}},"repos":[{{"origin":"https://github.com/a/b.git"}},{{"origin":"https://github.com/c/d.git","auth":{{"user":"own","pass":"p"}}}},{{"origin":"git@github.com:e/f.git"}}]}}
    , .{try quoted(e.arena(), key_path)});
    try dir.write("doupbot.json", config_text);
    const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();

    const repos = loaded.merged.value.repos;
    try expectHttps(repos[0].auth, "x-access-token", "abc");
    try expectHttps(repos[1].auth, "own", "p");
    try testing.expectEqualStrings(test_keys.ed25519, repos[2].auth.?.ssh.key.?);
    try testing.expectEqualStrings(key_path, repos[2].auth.?.ssh.key_path.?);

    // The literal view is left exactly as written, so it can be saved.
    const literal = loaded.file.?.value;
    try testing.expectEqual(null, literal.repos[0].auth);
    try testing.expectEqualStrings("${env:TOKEN}", literal.auth.?.https.?.pass);
    const saved = try json.parseFromSliceLeaky(json.Value, e.arena(), try Bot.toJson(e.arena(), literal), .{});
    const written = try json.parseFromSliceLeaky(json.Value, e.arena(), config_text, .{});
    try testing.expect(@import("yaml.zig").eql(written, saved));
}

test "shared auth of the wrong kind is not used" {
    const auth: DoupBotAuth = .{ .https = .{ .user = "u", .pass = "p" } };
    try expectHttps(auth.forOrigin("http://example.com/a.git"), "u", "p");
    try testing.expectEqual(null, auth.forOrigin("ssh://git@example.com/a.git"));
    try testing.expectEqual(null, auth.forOrigin("git@example.com:a.git"));
}

test "env can supply the shared auth" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{
        .{ "TOKEN", "abc" },
        .{ "DOUP_BOT_AUTH__HTTPS__USER", "x-access-token" },
        .{ "DOUP_BOT_AUTH__HTTPS__PASS", "${env:TOKEN}" },
    });
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try expectHttps(loaded.merged.value.repos[0].auth, "x-access-token", "abc");
}

test "ssh keys referencing env vars are only checked once resolved" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    try dir.write("doupbot.json", "{\"repos\":[{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"key\":\"${env:SSH_KEY}\"}}]}");

    {
        const e = try test_util.Env.init(&.{});
        defer e.deinit();
        const literal = try Bot.fromFile(e.ctx(), try dir.join(e.arena(), "doupbot.json"));
        literal.deinit();
    }
    {
        const e = try test_util.Env.init(&.{.{ "SSH_KEY", test_keys.ed25519 }});
        defer e.deinit();
        const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
        defer loaded.deinit();
        try testing.expectEqualStrings(test_keys.ed25519, loaded.merged.value.repos[0].auth.?.ssh.key.?);
    }
    {
        const e = try test_util.Env.init(&.{.{ "SSH_KEY", test_keys.encrypted }});
        defer e.deinit();
        try testing.expectError(error.EncryptedSshKey, Bot.load(e.ctx(), .{ .start_dir = dir.path }));
        try testing.expectEqual(null, e.diagnostics.detail.ssh_key.path);
    }
}

test "schema errors never include a resolved secret" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "SSH_KEY", "-----BEGIN RSA PRIVATE KEY-----\nsecret" }});
    defer e.deinit();
    try dir.write("doupbot.json", "{\"repos\":[{\"origin\":\"git@github.com:a/b.git\",\"auth\":{\"key\":\"${env:SSH_KEY}\"}}]}");
    try testing.expectError(error.SchemaViolation, Bot.load(e.ctx(), .{ .start_dir = dir.path }));
    try testing.expectEqualStrings("/repos/0/auth", e.diagnostics.detail.schema.pointer);
    const message = try std.fmt.allocPrint(e.arena(), "{f}", .{e.diagnostics});
    try testing.expect(std.mem.indexOf(u8, message, "secret") == null);
}

test "repo_env allows no vars by default and round trips" {
    const e = try test_util.Env.init(&.{});
    defer e.deinit();
    const Case = struct { repo_env: ?[]const u8, check: *const fn (RepoEnv) anyerror!void };
    for ([_]Case{
        .{ .repo_env = null, .check = struct {
            fn check(r: RepoEnv) !void {
                try testing.expect(r.isDefault() and !r.allows("GITHUB_TOKEN"));
            }
        }.check },
        .{ .repo_env = "[\"GITHUB_TOKEN\"]", .check = struct {
            fn check(r: RepoEnv) !void {
                try testing.expect(r.allows("GITHUB_TOKEN") and !r.allows("OTHER"));
            }
        }.check },
        .{ .repo_env = "\"allow_any\"", .check = struct {
            fn check(r: RepoEnv) !void {
                try testing.expect(r == .allow_any and r.allows("OTHER"));
            }
        }.check },
    }) |case| {
        const text = if (case.repo_env) |r|
            try std.fmt.allocPrint(e.arena(), "{{\"repo_env\":{s},\"repos\":[{{\"origin\":\"https://github.com/a/b.git\"}}]}}", .{r})
        else
            "{\"repos\":[{\"origin\":\"https://github.com/a/b.git\"}]}";
        const config = try Bot.fromJson(e.ctx(), text);
        defer config.deinit();
        try case.check(config.value.repo_env);
        try expectYamlRoundTrip(e, config.value);
    }
}

test "repo_env gives a policy for loading a repo's config" {
    const allow: RepoEnv = .{ .allow = &.{"GITHUB_TOKEN"} };
    const policy = allow.policy();
    try testing.expect(policy.allows("GITHUB_TOKEN"));
    try testing.expect(!policy.allows("OTHER"));
}

test "env can set repo_env" {
    {
        const dir = try test_util.TmpDir.init();
        defer dir.deinit();
        const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPO_ENV", "allow_any" }});
        defer e.deinit();
        const loaded = try loadWith(dir, e);
        defer loaded.deinit();
        try testing.expect(loaded.merged.value.repo_env == .allow_any);
    }
    {
        const dir = try test_util.TmpDir.init();
        defer dir.deinit();
        const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPO_ENV__0", "GITHUB_TOKEN" }});
        defer e.deinit();
        const loaded = try loadWith(dir, e);
        defer loaded.deinit();
        try testing.expect(loaded.merged.value.repo_env.allows("GITHUB_TOKEN"));
    }
}

test "schema rejects invalid repo_env" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "\"allow_all\"", "[\"NOT-A-NAME\"]", "[\"${env:X}\"]", "[\"A\",\"A\"]", "true" }) |repo_env| {
        const config = try std.fmt.allocPrint(a, "{{\"repo_env\":{s},\"repos\":[{{\"origin\":\"https://github.com/a/b.git\"}}]}}", .{repo_env});
        testing.expect(!try schemaValid(a, config)) catch |err| {
            std.debug.print("{s} should be invalid\n", .{repo_env});
            return err;
        };
    }
}

test "schema checks the kind of each shared auth" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { auth: []const u8, valid: bool };
    for ([_]Case{
        .{ .auth = "{}", .valid = true },
        .{ .auth = "{\"https\":{\"user\":\"u\",\"pass\":\"p\"},\"ssh\":{\"key_path\":\"/k\"}}", .valid = true },
        .{ .auth = "{\"ssh\":{\"key\":\"${env:SSH_KEY}\"}}", .valid = true },
        .{ .auth = "{\"https\":{\"key_path\":\"/k\"}}", .valid = false },
        .{ .auth = "{\"ssh\":{\"user\":\"u\",\"pass\":\"p\"}}", .valid = false },
        .{ .auth = "{\"user\":\"u\",\"pass\":\"p\"}", .valid = false },
    }) |case| {
        const config = try std.fmt.allocPrint(a, "{{\"auth\":{s},\"repos\":[{{\"origin\":\"https://github.com/a/b.git\"}}]}}", .{case.auth});
        try testing.expectEqual(case.valid, try schemaValid(a, config));
    }
}

test "env overrides file values" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__ORIGIN", "https://github.com/c/d.git" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try testing.expectEqualStrings("https://github.com/c/d.git", loaded.merged.value.repos[0].origin);
    try testing.expectEqualStrings("https://github.com/a/b.git", loaded.file.?.value.repos[0].origin);
}

test "env sets a top level key with underscores" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_GIT_BACKEND", "grit" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try testing.expectEqual(GitBackendKind.grit, loaded.merged.value.git_backend);
}

test "env can add array items" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__1__ORIGIN", "https://github.com/c/d.git" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try testing.expectEqual(2, loaded.merged.value.repos.len);
    try testing.expectEqual(1, loaded.file.?.value.repos.len);
}

test "env can supply partial overrides" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{ .{ "DOUP_BOT_REPOS__0__AUTH__USER", "u" }, .{ "DOUP_BOT_REPOS__0__AUTH__PASS", "p" } });
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try expectHttps(loaded.merged.value.repos[0].auth, "u", "p");
    try testing.expectEqual(null, loaded.file.?.value.repos[0].auth);
}

test "env can supply a nested key with underscores" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    try dir.write("id_ed25519", test_keys.ed25519);
    try dir.write("doupbot.json", "{\"repos\":[{\"origin\":\"git@github.com:a/b.git\"}]}");
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const key_path = try std.fmt.bufPrint(&path_buf, "{s}/id_ed25519", .{dir.path});
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__AUTH__KEY_PATH", key_path }});
    defer e.deinit();
    const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    const ssh = loaded.merged.value.repos[0].auth.?.ssh;
    try testing.expectEqualStrings(test_keys.ed25519, ssh.key.?);
    try testing.expectEqualStrings(key_path, ssh.key_path.?);
    try testing.expectEqual(null, loaded.file.?.value.repos[0].auth);
}

test "an invalid env override is rejected" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__AUTH__KEY", "/k" }});
    defer e.deinit();
    try testing.expectError(error.SchemaViolation, loadWith(dir, e));
}

test "unknown env keys are rejected" {
    for ([_][]const u8{ "DOUP_BOT_LOG", "DOUP_BOT_REPOS__0__ORIGN", "DOUP_BOT_REPOS_0_ORIGIN" }) |name| {
        const dir = try test_util.TmpDir.init();
        defer dir.deinit();
        const e = try test_util.Env.init(&.{.{ name, "x" }});
        defer e.deinit();
        testing.expectError(error.SchemaViolation, loadWith(dir, e)) catch |err| {
            std.debug.print("{s} should be rejected\n", .{name});
            return err;
        };
    }
}

test "env overrides are not saved to the file" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__ORIGIN", "https://github.com/c/d.git" }});
    defer e.deinit();
    const loaded = try loadWith(dir, e);
    defer loaded.deinit();
    try testing.expectError(error.NoSource, loaded.merged.save(e.ctx()));

    try loaded.file.?.save(e.ctx());
    const saved = try dir.read(e.arena(), "doupbot.json");
    try testing.expect(std.mem.indexOf(u8, saved, "https://github.com/a/b.git") != null);
    try testing.expect(std.mem.indexOf(u8, saved, "c/d.git") == null);
}

test "loads from the env alone when no file exists" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__ORIGIN", "https://github.com/c/d.git" }});
    defer e.deinit();
    const loaded = try Bot.load(e.ctx(), .{ .start_dir = dir.path });
    defer loaded.deinit();
    try testing.expectEqual(null, loaded.file);
    try testing.expectEqualStrings("https://github.com/c/d.git", loaded.merged.value.repos[0].origin);
}

test "loadOrDefault needs no file or repos" {
    const dir = try test_util.TmpDir.init();
    defer dir.deinit();
    {
        const e = try test_util.Env.init(&.{.{ "DOUP_BOT_GIT_BACKEND", "grit" }});
        defer e.deinit();
        const loaded = try Bot.loadOrDefault(e.ctx(), .{ .start_dir = dir.path });
        defer loaded.deinit();
        try testing.expectEqual(null, loaded.file);
        try testing.expectEqual(0, loaded.merged.value.repos.len);
        try testing.expectEqual(GitBackendKind.grit, loaded.merged.value.git_backend);
    }
    // The env is still validated.
    {
        const e = try test_util.Env.init(&.{.{ "DOUP_BOT_NOPE", "x" }});
        defer e.deinit();
        try testing.expectError(error.SchemaViolation, Bot.loadOrDefault(e.ctx(), .{ .start_dir = dir.path }));
    }
    {
        const e = try test_util.Env.init(&.{.{ "DOUP_BOT_REPOS__0__ORIGIN", "https://github.com/c/d.git" }});
        defer e.deinit();
        const loaded = try Bot.loadOrDefault(e.ctx(), .{ .start_dir = dir.path });
        defer loaded.deinit();
        try testing.expectEqual(1, loaded.merged.value.repos.len);
    }
    // As is a file, when one is found.
    {
        try dir.write("doupbot.yaml", "repos: []\n");
        const e = try test_util.Env.init(&.{});
        defer e.deinit();
        try testing.expectError(error.SchemaViolation, Bot.loadOrDefault(e.ctx(), .{ .start_dir = dir.path }));
        try testing.expect(e.diagnostics.file != null);
    }
}
