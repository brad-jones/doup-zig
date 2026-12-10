//! Where the Docker daemon is, found the way the docker CLI finds it: `DOCKER_HOST`, else the current context
//! (`DOCKER_CONTEXT` or the docker config's `currentContext`), else the platform's default socket.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;

/// How to reach the daemon.
pub const Endpoint = union(enum) {
    /// A unix socket, eg: `/var/run/docker.sock`.
    unix: []const u8,
    /// A plain (not TLS) TCP address.
    tcp: Tcp,
    /// A Windows named pipe, eg: `\\.\pipe\docker_engine`.
    npipe: []const u8,

    pub const Tcp = struct { host: []const u8, port: u16 };

    /// The daemon's default address on this platform.
    pub const default: Endpoint = if (builtin.os.tag == .windows)
        .{ .npipe = "\\\\.\\pipe\\docker_engine" }
    else
        .{ .unix = "/var/run/docker.sock" };

    /// Parses a docker host, eg: `unix:///var/run/docker.sock`, `tcp://127.0.0.1:2375` or
    /// `npipe:////./pipe/docker_engine`. Allocated with `arena`, as a pipe's path is rewritten with backslashes.
    pub fn parse(arena: Allocator, text: []const u8) error{ InvalidHost, OutOfMemory }!Endpoint {
        if (std.mem.startsWith(u8, text, "unix://")) {
            const path = text["unix://".len..];
            if (path.len == 0) return error.InvalidHost;
            return .{ .unix = try arena.dupe(u8, path) };
        }
        if (std.mem.startsWith(u8, text, "npipe://")) {
            const path = text["npipe://".len..];
            if (path.len == 0) return error.InvalidHost;
            const pipe = try arena.dupe(u8, path);
            std.mem.replaceScalar(u8, pipe, '/', '\\');
            return .{ .npipe = pipe };
        }
        if (std.mem.startsWith(u8, text, "tcp://")) {
            var rest = text["tcp://".len..];
            if (std.mem.findScalar(u8, rest, '/')) |slash| rest = rest[0..slash];
            var host = rest;
            var port: u16 = 2375;
            if (std.mem.startsWith(u8, rest, "[")) {
                const close = std.mem.findScalar(u8, rest, ']') orelse return error.InvalidHost;
                host = rest[1..close];
                const after = rest[close + 1 ..];
                if (after.len > 0) {
                    if (after[0] != ':') return error.InvalidHost;
                    port = std.fmt.parseInt(u16, after[1..], 10) catch return error.InvalidHost;
                }
            } else if (std.mem.findScalarLast(u8, rest, ':')) |colon| {
                host = rest[0..colon];
                port = std.fmt.parseInt(u16, rest[colon + 1 ..], 10) catch return error.InvalidHost;
            }
            if (host.len == 0) return error.InvalidHost;
            return .{ .tcp = .{ .host = try arena.dupe(u8, host), .port = port } };
        }
        return error.InvalidHost;
    }

    pub fn format(self: Endpoint, writer: *Io.Writer) Io.Writer.Error!void {
        switch (self) {
            .unix => |path| try writer.print("unix://{s}", .{path}),
            .tcp => |tcp| if (std.mem.findScalar(u8, tcp.host, ':') != null)
                try writer.print("tcp://[{s}]:{d}", .{ tcp.host, tcp.port })
            else
                try writer.print("tcp://{s}:{d}", .{ tcp.host, tcp.port }),
            .npipe => |path| {
                try writer.writeAll("npipe://");
                for (path) |c| try writer.writeByte(if (c == '\\') '/' else c);
            },
        }
    }
};

/// Finds the daemon from `env` & the docker config, allocated with `arena`. Fails with `InvalidHost`,
/// `TlsUnsupported` or `InvalidConfig`.
pub fn resolve(arena: Allocator, io: Io, env: *const std.process.Environ.Map, diag: ?*Diagnostics) Error!Endpoint {
    if (nonEmpty(env.get("DOCKER_HOST"))) |text| {
        const endpoint = try parseHost(arena, text, diag);
        if (endpoint == .tcp and nonEmpty(env.get("DOCKER_TLS_VERIFY")) != null) {
            return errors.fail(diag, error.TlsUnsupported, .{ .host = text });
        }
        return endpoint;
    }

    const config_dir = try configDir(arena, env) orelse return .default;
    const context = nonEmpty(env.get("DOCKER_CONTEXT")) orelse try currentContext(arena, io, config_dir, diag) orelse return .default;
    if (std.mem.eql(u8, context, "default")) return .default;

    // A context's files are named after the sha256 of its name.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(context, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const meta_path = try std.fs.path.join(arena, &.{ config_dir, "contexts", "meta", &hex, "meta.json" });
    const source = Io.Dir.cwd().readFileAlloc(io, meta_path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return errors.fail(diag, error.InvalidConfig, .{ .path = meta_path, .cause = err, .message = "the current docker context does not exist" }),
    };
    const Meta = struct {
        Endpoints: struct { docker: ?struct { Host: []const u8 = "", SkipTLSVerify: bool = false } = null } = .{},
    };
    const meta = std.json.parseFromSliceLeaky(Meta, arena, source, .{ .ignore_unknown_fields = true }) catch
        return errors.fail(diag, error.InvalidConfig, .{ .path = meta_path, .message = "the context's metadata is not valid JSON" });
    const host = (meta.Endpoints.docker orelse return .default).Host;
    if (host.len == 0) return .default;
    const endpoint = try parseHost(arena, host, diag);

    const tls_dir = try std.fs.path.join(arena, &.{ config_dir, "contexts", "tls", &hex, "docker" });
    if (endpoint == .tcp and exists(io, tls_dir)) return errors.fail(diag, error.TlsUnsupported, .{ .host = host });
    return endpoint;
}

fn parseHost(arena: Allocator, text: []const u8, diag: ?*Diagnostics) Error!Endpoint {
    return Endpoint.parse(arena, text) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidHost => errors.fail(diag, error.InvalidHost, .{ .host = text }),
    };
}

/// `DOCKER_CONFIG`, else `~/.docker`, `null` when there's no home dir.
pub fn configDir(arena: Allocator, env: *const std.process.Environ.Map) Allocator.Error!?[]const u8 {
    if (nonEmpty(env.get("DOCKER_CONFIG"))) |dir| return dir;
    const home = nonEmpty(env.get(if (builtin.os.tag == .windows) "USERPROFILE" else "HOME")) orelse return null;
    return try std.fs.path.join(arena, &.{ home, ".docker" });
}

/// The `currentContext` of `<config_dir>/config.json`, `null` when there's no config or it names none.
fn currentContext(arena: Allocator, io: Io, config_dir: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
    const path = try std.fs.path.join(arena, &.{ config_dir, "config.json" });
    const source = Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return errors.fail(diag, error.InvalidConfig, .{ .path = path, .cause = err }),
    };
    const Config = struct { currentContext: []const u8 = "" };
    const config = std.json.parseFromSliceLeaky(Config, arena, source, .{ .ignore_unknown_fields = true }) catch
        return errors.fail(diag, error.InvalidConfig, .{ .path = path, .message = "it is not valid JSON" });
    return nonEmpty(config.currentContext);
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

const testing = std.testing;

fn expectFormat(expected: []const u8, endpoint: Endpoint) !void {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(expected, try std.fmt.bufPrint(&buf, "{f}", .{endpoint}));
}

test "every supported host form parses & formats back" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expectEqualStrings("/var/run/docker.sock", (try Endpoint.parse(a, "unix:///var/run/docker.sock")).unix);
    try testing.expectEqualStrings("\\\\.\\pipe\\docker_engine", (try Endpoint.parse(a, "npipe:////./pipe/docker_engine")).npipe);
    try expectFormat("npipe:////./pipe/docker_engine", try Endpoint.parse(a, "npipe:////./pipe/docker_engine"));

    const tcp = (try Endpoint.parse(a, "tcp://docker.local:2376")).tcp;
    try testing.expectEqualStrings("docker.local", tcp.host);
    try testing.expectEqual(@as(u16, 2376), tcp.port);
    try testing.expectEqual(@as(u16, 2375), (try Endpoint.parse(a, "tcp://127.0.0.1")).tcp.port);
    const v6 = (try Endpoint.parse(a, "tcp://[::1]:1234/")).tcp;
    try testing.expectEqualStrings("::1", v6.host);
    try expectFormat("tcp://[::1]:1234", .{ .tcp = v6 });

    for ([_][]const u8{ "", "ssh://me@host", "unix://", "tcp://:1", "tcp://host:port", "tcp://[::1", "http://x" }) |bad| {
        try testing.expectError(error.InvalidHost, Endpoint.parse(a, bad));
    }
}

test "DOCKER_HOST wins, & TLS is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try env.put("DOCKER_CONFIG", try std.fs.path.join(arena.allocator(), &.{ root, "missing" }));

    try testing.expectEqual(Endpoint.default, try resolve(arena.allocator(), testing.io, &env, null));

    try env.put("DOCKER_HOST", "tcp://10.0.0.1:2375");
    try testing.expectEqualStrings("10.0.0.1", (try resolve(arena.allocator(), testing.io, &env, null)).tcp.host);

    try env.put("DOCKER_TLS_VERIFY", "1");
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.TlsUnsupported, resolve(arena.allocator(), testing.io, &env, &diag));
    try testing.expectEqualStrings("tcp://10.0.0.1:2375", diag.detail.host.?);

    try env.put("DOCKER_HOST", "ssh://me@there");
    try testing.expectError(error.InvalidHost, resolve(arena.allocator(), testing.io, &env, null));
}

test "the current context is read from the docker config" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DOCKER_CONFIG", root);

    // No config at all.
    try testing.expectEqual(Endpoint.default, try resolve(a, testing.io, &env, null));

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("desktop-linux", &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const meta = try std.fs.path.join(a, &.{ "contexts", "meta", &hex });
    try tmp.dir.createDirPath(testing.io, meta);
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = try std.fs.path.join(a, &.{ meta, "meta.json" }),
        .data = "{\"Name\":\"desktop-linux\",\"Endpoints\":{\"docker\":{\"Host\":\"unix:///home/me/.docker/desktop/docker.sock\",\"SkipTLSVerify\":false}}}",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "config.json", .data = "{\"auths\":{},\"currentContext\":\"desktop-linux\"}" });
    try testing.expectEqualStrings("/home/me/.docker/desktop/docker.sock", (try resolve(a, testing.io, &env, null)).unix);

    // DOCKER_CONTEXT overrides the config, & "default" is the default socket.
    try env.put("DOCKER_CONTEXT", "default");
    try testing.expectEqual(Endpoint.default, try resolve(a, testing.io, &env, null));

    try env.put("DOCKER_CONTEXT", "missing");
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidConfig, resolve(a, testing.io, &env, &diag));
}
