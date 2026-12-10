//! Registry credentials, found the way wasm-pkg-client finds them, first match winning:
//!
//! 1. `WKG_REGISTRY_<REGISTRY>_AUTH_BEARER` (the registry upper-cased, anything but letters & digits as `_`, eg:
//!    `WKG_REGISTRY_GHCR_IO_AUTH_BEARER`), a bearer token.
//! 2. The registry's `auth` in the wkg config.
//! 3. Docker's config (`$DOCKER_CONFIG/config.json`, else `~/.docker/config.json`): the registry's `credHelpers`
//!    entry, its `auths` entry, then the `credsStore`, by the registry & then `https://<registry>`. Helpers are run
//!    as `docker-credential-<helper> get`.
//! 4. Anonymous.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oci = @import("oci");
const Basic = @import("config.zig").Basic;

const log = std.log.scoped(.doup_wkg);

pub const Auth = oci.secrets.RegistryAuth;

/// The credentials for the OCI registry `registry` (eg: `ghcr.io`), allocated with `arena`.
pub fn find(arena: Allocator, io: Io, env: *const std.process.Environ.Map, registry: []const u8, configured: ?Basic) Allocator.Error!Auth {
    const bearer_var = try envVarName(arena, registry, "BEARER");
    if (env.get(bearer_var)) |token| if (token.len > 0) return .{ .bearer = token };
    if (configured) |basic| return .{ .basic = .{ .username = basic.username, .password = basic.password } };
    const server_url = try std.fmt.allocPrint(arena, "https://{s}", .{registry});
    for ([_][]const u8{ registry, server_url }) |server| {
        if (try docker(arena, io, env, server)) |basic| return .{ .basic = basic };
    }
    return .anonymous;
}

/// eg: `WKG_REGISTRY_GHCR_IO_AUTH_BEARER`.
pub fn envVarName(arena: Allocator, registry: []const u8, scheme: []const u8) Allocator.Error![]u8 {
    const name = try std.fmt.allocPrint(arena, "WKG_REGISTRY_{s}_AUTH_{s}", .{ registry, scheme });
    for (name["WKG_REGISTRY_".len..][0..registry.len]) |*c| c.* = if (std.ascii.isAlphanumeric(c.*)) std.ascii.toUpper(c.*) else '_';
    return name;
}

const DockerConfig = struct {
    auths: ?std.json.ArrayHashMap(struct { auth: ?[]const u8 = null, username: ?[]const u8 = null, password: ?[]const u8 = null, identitytoken: ?[]const u8 = null }) = null,
    credsStore: ?[]const u8 = null,
    credHelpers: ?std.json.ArrayHashMap([]const u8) = null,
};

/// Docker's credentials for `server`, `null` when it has none (or they can't be read, which is only logged).
fn docker(arena: Allocator, io: Io, env: *const std.process.Environ.Map, server: []const u8) Allocator.Error!?oci.secrets.Basic {
    const config_dir = if (env.get("DOCKER_CONFIG")) |dir| if (dir.len > 0) dir else null else null;
    const home = env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME");
    const path = if (config_dir) |dir|
        try std.fs.path.join(arena, &.{ dir, "config.json" })
    else if (home) |h|
        try std.fs.path.join(arena, &.{ h, ".docker", "config.json" })
    else
        return null;
    const source = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound => return null,
        else => {
            log.debug("failed to read the docker config '{s}': {t}", .{ path, err });
            return null;
        },
    };
    const config = std.json.parseFromSliceLeaky(DockerConfig, arena, source, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.debug("failed to parse the docker config '{s}': {t}", .{ path, err });
            return null;
        },
    };

    if (config.credHelpers) |helpers| if (helpers.map.get(server)) |helper| return runHelper(arena, io, env, helper, server);
    if (config.auths) |auths| if (auths.map.get(server)) |entry| {
        if (entry.identitytoken != null) {
            log.debug("docker's credentials for '{s}' are an identity token, which isn't supported", .{server});
        } else if (entry.auth) |encoded| {
            if (try decodeBasic(arena, encoded)) |basic| return basic;
        } else if (entry.username) |username| {
            if (entry.password) |password| return .{ .username = username, .password = password };
        }
    };
    if (config.credsStore) |store| if (store.len > 0) return runHelper(arena, io, env, store, server);
    return null;
}

fn decodeBasic(arena: Allocator, encoded: []const u8) Allocator.Error!?oci.secrets.Basic {
    const decoder = std.base64.standard.Decoder;
    const len = decoder.calcSizeForSlice(encoded) catch return null;
    const decoded = try arena.alloc(u8, len);
    decoder.decode(decoded, encoded) catch return null;
    const colon = std.mem.findScalar(u8, decoded, ':') orelse return null;
    return .{ .username = decoded[0..colon], .password = decoded[colon + 1 ..] };
}

/// Runs `docker-credential-<helper> get` with `server` on its stdin.
fn runHelper(arena: Allocator, io: Io, env: *const std.process.Environ.Map, helper: []const u8, server: []const u8) Allocator.Error!?oci.secrets.Basic {
    const exe = try std.fmt.allocPrint(arena, "docker-credential-{s}", .{helper});
    var child = std.process.spawn(io, .{
        .argv = &.{ exe, "get" },
        .environ_map = env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch |err| {
        log.debug("failed to run '{s}': {t}", .{ exe, err });
        return null;
    };
    defer child.kill(io);
    // The server is far smaller than a pipe's buffer, so it's written before stdout is read.
    const stdin = child.stdin.?;
    child.stdin = null;
    // A helper that didn't read it fails, which is reported below.
    stdin.writeStreamingAll(io, server) catch |err| log.debug("failed to write to '{s}': {t}", .{ exe, err });
    stdin.close(io);
    var buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(io, &buffer);
    const output = reader.interface.allocRemaining(arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const term = child.wait(io) catch return null;
    if (!term.success()) {
        log.debug("'{s} get' found no credentials for '{s}'", .{ exe, server });
        return null;
    }
    const Credential = struct { Username: []const u8 = "", Secret: []const u8 = "" };
    const credential = std.json.parseFromSliceLeaky(Credential, arena, output, .{ .ignore_unknown_fields = true }) catch return null;
    // An identity token, which can't be used as a password.
    if (std.mem.eql(u8, credential.Username, "<token>")) return null;
    if (credential.Secret.len == 0) return null;
    return .{ .username = credential.Username, .password = credential.Secret };
}

const testing = std.testing;

test "env var names are sanitised" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("WKG_REGISTRY_GHCR_IO_AUTH_BEARER", try envVarName(a, "ghcr.io", "BEARER"));
    try testing.expectEqualStrings("WKG_REGISTRY_LOCALHOST_1234_AUTH_BEARER", try envVarName(a, "localhost:1234", "BEARER"));
}

test "credentials come from the env, then the wkg config, then docker" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DOCKER_CONFIG", dir);

    try testing.expectEqual(Auth.anonymous, try find(a, testing.io, &env, "ghcr.io", null));

    // "me:pass" & a username/password pair.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data =
        \\{"auths":{"https://ghcr.io":{"auth":"bWU6cGFzcw=="},"other.io":{"username":"u","password":"p"},"tok.io":{"identitytoken":"x"}}}
    });
    const docker_auth = try find(a, testing.io, &env, "ghcr.io", null);
    try testing.expectEqualStrings("me", docker_auth.basic.username);
    try testing.expectEqualStrings("pass", docker_auth.basic.password);
    try testing.expectEqualStrings("p", (try find(a, testing.io, &env, "other.io", null)).basic.password);
    try testing.expectEqual(Auth.anonymous, try find(a, testing.io, &env, "tok.io", null));

    const configured = try find(a, testing.io, &env, "ghcr.io", .{ .username = "cfg", .password = "x" });
    try testing.expectEqualStrings("cfg", configured.basic.username);

    try env.put("WKG_REGISTRY_GHCR_IO_AUTH_BEARER", "token");
    try testing.expectEqualStrings("token", (try find(a, testing.io, &env, "ghcr.io", .{ .username = "cfg", .password = "x" })).bearer);

    // A helper that can't be run is no credentials.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"credsStore\":\"doup-does-not-exist\"}" });
    try testing.expectEqual(Auth.anonymous, try find(a, testing.io, &env, "example.com", null));
}
