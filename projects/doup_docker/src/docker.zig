//! `Docker`: the endpoints of the Docker Engine API doup uses to run a plugin's containers & their proxies.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const errors = @import("errors.zig");
const Error = errors.Error;
const Diagnostics = errors.Diagnostics;
const host = @import("host.zig");
const Endpoint = host.Endpoint;
const http = @import("http.zig");
const Connection = @import("connection.zig").Connection;
const frames = @import("frames.zig");

/// The newest API version this client speaks, see `Docker.connect`.
pub const max_api_version = "1.47";

/// A client for one daemon. Every call opens a connection of its own, so it may be used from many threads at once.
pub const Docker = struct {
    gpa: Allocator,
    io: Io,
    endpoint: Endpoint,
    /// eg: `1.47`, the lower of `max_api_version` & the daemon's.
    api_version: []const u8,
    arena: std.heap.ArenaAllocator,

    /// Finds the daemon (see `host.resolve`), pings it & negotiates the API version. Free with `deinit`.
    pub fn connect(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, diag: ?*Diagnostics) Error!Docker {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const endpoint = host.resolve(arena.allocator(), io, env, diag) catch |err| {
            arena.deinit();
            return err;
        };
        return connectTo(gpa, io, endpoint, arena, diag);
    }

    /// Like `connect`, but to `endpoint`, which is copied.
    pub fn connectEndpoint(gpa: Allocator, io: Io, endpoint: Endpoint, diag: ?*Diagnostics) Error!Docker {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        const copy = copyEndpoint(arena.allocator(), endpoint) catch |err| {
            arena.deinit();
            return err;
        };
        return connectTo(gpa, io, copy, arena, diag);
    }

    fn copyEndpoint(a: Allocator, endpoint: Endpoint) Allocator.Error!Endpoint {
        return switch (endpoint) {
            .unix => |path| .{ .unix = try a.dupe(u8, path) },
            .npipe => |path| .{ .npipe = try a.dupe(u8, path) },
            .tcp => |tcp| .{ .tcp = .{ .host = try a.dupe(u8, tcp.host), .port = tcp.port } },
        };
    }

    /// Takes ownership of `arena`, which `endpoint` is allocated with.
    fn connectTo(gpa: Allocator, io: Io, endpoint: Endpoint, arena: std.heap.ArenaAllocator, diag: ?*Diagnostics) Error!Docker {
        var self: Docker = .{ .gpa = gpa, .io = io, .endpoint = endpoint, .api_version = max_api_version, .arena = arena };
        errdefer self.arena.deinit();
        const call = try self.open(.GET, "/_ping", .{ .action = "ping docker", .versioned = false }, diag);
        defer call.close();
        try call.expectSuccess(diag);
        if (call.response.api_version.len > 0 and olderThan(call.response.api_version, max_api_version)) {
            self.api_version = try self.arena.allocator().dupe(u8, call.response.api_version);
        }
        return self;
    }

    pub fn deinit(self: *Docker) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub const Version = struct {
        /// The engine's version, eg: `28.3.1`.
        version: []const u8,
        /// The newest API version it speaks, eg: `1.51`.
        api_version: []const u8,

        /// The engine's major version, eg: `28`, `null` when it isn't a number.
        pub fn major(self: Version) ?u32 {
            const end = std.mem.findScalar(u8, self.version, '.') orelse self.version.len;
            return std.fmt.parseInt(u32, self.version[0..end], 10) catch null;
        }
    };

    /// The daemon's version, allocated with `arena`.
    pub fn version(self: *Docker, arena: Allocator, diag: ?*Diagnostics) Error!Version {
        const Body = struct { Version: []const u8 = "", ApiVersion: []const u8 = "" };
        const body = try self.callJson(arena, Body, .GET, "/version", null, "get the docker version", diag);
        return .{ .version = body.Version, .api_version = body.ApiVersion };
    }

    /// Whether the image (eg: `busybox:stable`) is present locally.
    pub fn imageExists(self: *Docker, image: []const u8, diag: ?*Diagnostics) Error!bool {
        const target = try std.fmt.allocPrint(self.gpa, "/images/{s}/json", .{image});
        defer self.gpa.free(target);
        self.callEmpty(.GET, target, null, "inspect image", diag) catch |err| switch (err) {
            error.NotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Pulls `image` (eg: `docker.io/library/busybox:stable`), see `splitImage`. Returns once it's done.
    pub fn pullImage(self: *Docker, image: []const u8, diag: ?*Diagnostics) Error!void {
        const name, const tag = splitImage(image);
        var target: std.ArrayList(u8) = .empty;
        defer target.deinit(self.gpa);
        try target.appendSlice(self.gpa, "/images/create?fromImage=");
        try http.appendQueryValue(&target, self.gpa, name);
        try target.appendSlice(self.gpa, "&tag=");
        try http.appendQueryValue(&target, self.gpa, tag);

        const call = try self.open(.POST, target.items, .{ .action = "pull image" }, diag);
        defer call.close();
        try call.expectSuccess(diag);
        // A stream of JSON progress messages, any of which may report that it failed.
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        while (true) {
            _ = arena.reset(.retain_capacity);
            const line = call.response.body.takeDelimiter('\n') catch |err| switch (err) {
                error.ReadFailed => return call.readFailed(diag),
                error.StreamTooLong => return errors.fail(diag, error.Protocol, .{ .action = "pull image", .message = "a progress message is too long" }),
            } orelse break;
            if (std.mem.trim(u8, line, " \r").len == 0) continue;
            const Message = struct { @"error": []const u8 = "" };
            const message = std.json.parseFromSliceLeaky(Message, arena.allocator(), line, .{ .ignore_unknown_fields = true }) catch continue;
            if (message.@"error".len > 0) return errors.fail(diag, error.PullFailed, .{ .action = "pull image", .message = message.@"error" });
        }
    }

    /// Creates a network, returning its id (allocated with `gpa`).
    pub fn createNetwork(self: *Docker, spec: NetworkSpec, diag: ?*Diagnostics) Error![]u8 {
        return self.create("/networks/create", spec, "create network", diag);
    }

    /// Connects `container` to `network`.
    pub fn connectNetwork(self: *Docker, network: []const u8, container: []const u8, diag: ?*Diagnostics) Error!void {
        const target = try std.fmt.allocPrint(self.gpa, "/networks/{s}/connect", .{network});
        defer self.gpa.free(target);
        const body = try std.json.Stringify.valueAlloc(self.gpa, .{ .Container = container }, .{});
        defer self.gpa.free(body);
        try self.callEmpty(.POST, target, body, "connect a container to a network", diag);
    }

    pub fn removeNetwork(self: *Docker, network: []const u8, diag: ?*Diagnostics) Error!void {
        const target = try std.fmt.allocPrint(self.gpa, "/networks/{s}", .{network});
        defer self.gpa.free(target);
        try self.callEmpty(.DELETE, target, null, "remove network", diag);
    }

    /// The names of the networks with `label` (eg: `dev.doup.managed=true`), allocated with `arena`.
    pub fn listNetworks(self: *Docker, arena: Allocator, label: []const u8, diag: ?*Diagnostics) Error![]const []const u8 {
        var target: std.ArrayList(u8) = .empty;
        try target.appendSlice(arena, "/networks?filters=");
        const filters = try std.json.Stringify.valueAlloc(arena, .{ .label = &[_][]const u8{label} }, .{});
        try http.appendQueryValue(&target, arena, filters);
        const Network = struct { Name: []const u8 = "" };
        const networks = try self.callJson(arena, []const Network, .GET, target.items, null, "list networks", diag);
        const names = try arena.alloc([]const u8, networks.len);
        for (networks, names) |network, *name| name.* = network.Name;
        return names;
    }

    /// Creates a container, returning its id (allocated with `gpa`).
    pub fn createContainer(self: *Docker, spec: ContainerSpec, diag: ?*Diagnostics) Error![]u8 {
        return self.create("/containers/create", spec, "create container", diag);
    }

    pub fn startContainer(self: *Docker, id: []const u8, diag: ?*Diagnostics) Error!void {
        const target = try std.fmt.allocPrint(self.gpa, "/containers/{s}/start", .{id});
        defer self.gpa.free(target);
        try self.callEmpty(.POST, target, null, "start container", diag);
    }

    /// Attaches to the container's stdout & stderr (& stdin when `stdin`), see `Attach`. Attach before starting a
    /// container to see everything it writes.
    pub fn attach(self: *Docker, id: []const u8, stdin: bool, diag: ?*Diagnostics) Error!*Attach {
        const target = try std.fmt.allocPrint(self.gpa, "/containers/{s}/attach?stream=1&stdout=1&stderr=1&stdin={d}", .{ id, @intFromBool(stdin) });
        defer self.gpa.free(target);
        const self_attach = try self.gpa.create(Attach);
        errdefer self.gpa.destroy(self_attach);
        self_attach.* = .{ .gpa = self.gpa, .call = try self.open(.POST, target, .{ .action = "attach to container", .upgrade = true }, diag) };
        errdefer self_attach.call.close();
        try self_attach.call.expectSuccess(diag);
        return self_attach;
    }

    /// Waits for the container to stop, returning its exit code.
    pub fn waitContainer(self: *Docker, id: []const u8, diag: ?*Diagnostics) Error!i64 {
        const target = try std.fmt.allocPrint(self.gpa, "/containers/{s}/wait", .{id});
        defer self.gpa.free(target);
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const Body = struct { StatusCode: i64 = -1, Error: ?struct { Message: []const u8 = "" } = null };
        const body = try self.callJson(arena.allocator(), Body, .POST, target, null, "wait for container", diag);
        if (body.Error) |err| if (err.Message.len > 0) return errors.fail(diag, error.Api, .{ .action = "wait for container", .message = err.Message });
        return body.StatusCode;
    }

    /// Everything the container wrote to stdout & stderr so far.
    pub fn containerLogs(self: *Docker, id: []const u8, output: *frames.Output, diag: ?*Diagnostics) Error!void {
        const target = try std.fmt.allocPrint(self.gpa, "/containers/{s}/logs?stdout=1&stderr=1", .{id});
        defer self.gpa.free(target);
        const call = try self.open(.GET, target, .{ .action = "read the logs of container" }, diag);
        defer call.close();
        try call.expectSuccess(diag);
        frames.collect(call.response.body, self.gpa, output, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return call.readFailed(diag),
            error.Protocol => return errors.fail(diag, error.Protocol, .{ .action = "read the logs of container", .message = "a frame is truncated" }),
        };
    }

    /// The container's address on `network`, IPv4 if it has one else IPv6, allocated with `arena`. `null` when it has
    /// none.
    pub fn containerAddress(self: *Docker, arena: Allocator, id: []const u8, network: []const u8, diag: ?*Diagnostics) Error!?[]const u8 {
        const target = try std.fmt.allocPrint(arena, "/containers/{s}/json", .{id});
        const Endpoint_ = struct { IPAddress: []const u8 = "", GlobalIPv6Address: []const u8 = "" };
        const Body = struct { NetworkSettings: struct { Networks: std.json.ArrayHashMap(Endpoint_) = .{} } = .{} };
        const body = try self.callJson(arena, Body, .GET, target, null, "inspect container", diag);
        const endpoint = body.NetworkSettings.Networks.map.get(network) orelse return null;
        if (endpoint.IPAddress.len > 0) return endpoint.IPAddress;
        if (endpoint.GlobalIPv6Address.len > 0) return endpoint.GlobalIPv6Address;
        return null;
    }

    /// Removes the container, killing it first if it's running, & its anonymous volumes.
    pub fn removeContainer(self: *Docker, id: []const u8, diag: ?*Diagnostics) Error!void {
        const target = try std.fmt.allocPrint(self.gpa, "/containers/{s}?force=1&v=1", .{id});
        defer self.gpa.free(target);
        try self.callEmpty(.DELETE, target, null, "remove container", diag);
    }

    // The plumbing every call shares.

    const OpenOptions = struct {
        action: []const u8,
        versioned: bool = true,
        body: ?[]const u8 = null,
        upgrade: bool = false,
    };

    /// The call, heap allocated as its `response` must not move. Free with `Call.close`.
    fn open(self: *Docker, method: std.http.Method, path: []const u8, options: OpenOptions, diag: ?*Diagnostics) Error!*Call {
        var cause: anyerror = error.Unexpected;
        const connection = Connection.open(self.gpa, self.io, self.endpoint, &cause) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            error.ConnectFailed => return daemonUnreachable(self.endpoint, options.action, cause, diag),
        };
        errdefer connection.close(self.gpa);
        const call = try self.gpa.create(Call);
        errdefer self.gpa.destroy(call);
        // SAFETY: `response` is received below, before the call is returned.
        call.* = .{ .gpa = self.gpa, .endpoint = self.endpoint, .connection = connection, .action = options.action, .response = undefined };
        const target = if (options.versioned)
            try std.fmt.allocPrint(self.gpa, "/v{s}{s}", .{ self.api_version, path })
        else
            try self.gpa.dupe(u8, path);
        defer self.gpa.free(target);
        http.writeRequest(connection.writer(), .{ .method = method, .target = target, .body = options.body, .upgrade = options.upgrade }) catch
            return daemonUnreachable(self.endpoint, options.action, error.WriteFailed, diag);
        call.response.receive(connection.reader()) catch |err| switch (err) {
            error.ReadFailed => return call.readFailed(diag),
            error.Protocol => return errors.fail(diag, error.Protocol, .{ .action = options.action, .message = "the response is not HTTP/1.1" }),
        };
        return call;
    }

    fn create(self: *Docker, path: []const u8, spec: anytype, action: []const u8, diag: ?*Diagnostics) Error![]u8 {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var target: std.ArrayList(u8) = .empty;
        try target.appendSlice(a, path);
        if (@TypeOf(spec) == ContainerSpec) if (spec.name) |name| {
            try target.appendSlice(a, "?name=");
            try http.appendQueryValue(&target, a, name);
        };
        const body = try std.json.Stringify.valueAlloc(a, spec, .{});
        const Created = struct { Id: []const u8 = "" };
        const created = try self.callJson(a, Created, .POST, target.items, body, action, diag);
        if (created.Id.len == 0) return errors.fail(diag, error.Protocol, .{ .action = action, .message = "no id was returned" });
        return self.gpa.dupe(u8, created.Id);
    }

    fn callEmpty(self: *Docker, method: std.http.Method, path: []const u8, body: ?[]const u8, action: []const u8, diag: ?*Diagnostics) Error!void {
        const call = try self.open(method, path, .{ .action = action, .body = body }, diag);
        defer call.close();
        try call.expectSuccess(diag);
        call.response.discard() catch return call.readFailed(diag);
    }

    fn callJson(
        self: *Docker,
        arena: Allocator,
        comptime T: type,
        method: std.http.Method,
        path: []const u8,
        body: ?[]const u8,
        action: []const u8,
        diag: ?*Diagnostics,
    ) Error!T {
        const call = try self.open(method, path, .{ .action = action, .body = body }, diag);
        defer call.close();
        try call.expectSuccess(diag);
        const bytes = call.response.readAll(arena, .limited(64 * 1024 * 1024)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ReadFailed => return call.readFailed(diag),
            error.StreamTooLong => return errors.fail(diag, error.Protocol, .{ .action = action, .message = "the response is too large" }),
        };
        return std.json.parseFromSliceLeaky(T, arena, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => errors.fail(diag, error.Protocol, .{ .action = action, .message = "the response is not the JSON expected" }),
        };
    }
};

fn daemonUnreachable(endpoint: Endpoint, action: []const u8, cause: anyerror, diag: ?*Diagnostics) Error {
    if (cause == error.Canceled) return error.Canceled;
    var buf: [256]u8 = undefined;
    const text = std.fmt.bufPrint(&buf, "{f}", .{endpoint}) catch "?";
    return errors.fail(diag, error.DaemonUnreachable, .{ .action = action, .host = text, .cause = cause });
}

/// One request & its response, on a connection of its own.
const Call = struct {
    gpa: Allocator,
    /// Borrowed from the `Docker`.
    endpoint: Endpoint,
    connection: *Connection,
    action: []const u8,
    response: http.Response,

    fn close(self: *Call) void {
        self.connection.close(self.gpa);
        self.gpa.destroy(self);
    }

    /// Fails with the daemon's message unless the response is successful.
    fn expectSuccess(self: *Call, diag: ?*Diagnostics) Error!void {
        if (self.response.isSuccess()) return;
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const body = self.response.readAll(arena.allocator(), .limited(64 * 1024)) catch "";
        return errors.fail(diag, errors.fromStatus(self.response.status), .{
            .action = self.action,
            .status = self.response.status,
            .message = http.errorMessage(arena.allocator(), body),
        });
    }

    fn readFailed(self: *Call, diag: ?*Diagnostics) Error {
        return daemonUnreachable(self.endpoint, self.action, error.ReadFailed, diag);
    }
};

/// A hijacked `attach` connection: write to the container's stdin with `stdin`, read its output with `output` (a
/// multiplexed stream, see `frames`). Free with `close`.
pub const Attach = struct {
    gpa: Allocator,
    call: *Call,

    pub fn stdin(self: *Attach) *Io.Writer {
        return self.call.connection.writer();
    }

    /// Closes the container's stdin, eg: so a process that reads it until EOF stops. Still reads its output.
    pub fn closeStdin(self: *Attach) void {
        self.call.connection.closeWrite();
    }

    /// The container's output, see `frames.next` & `frames.collect`.
    pub fn output(self: *Attach) *Io.Reader {
        return self.call.response.body;
    }

    pub fn close(self: *Attach) void {
        self.call.close();
        self.gpa.destroy(self);
    }
};

/// See `Docker.createNetwork`.
pub const NetworkSpec = struct {
    name: []const u8,
    /// No route outside the network.
    internal: bool = false,
    labels: []const Label = &.{},
    /// Driver options, eg: `com.docker.network.bridge.gateway_mode_ipv4=isolated`.
    options: []const Label = &.{},

    pub fn jsonStringify(self: NetworkSpec, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("Name");
        try jws.write(self.name);
        try jws.objectField("Driver");
        try jws.write("bridge");
        try jws.objectField("Internal");
        try jws.write(self.internal);
        try writeMap(jws, "Labels", self.labels);
        try writeMap(jws, "Options", self.options);
        try jws.endObject();
    }
};

pub const Label = struct { name: []const u8, value: []const u8 };

pub const Mount = struct {
    /// The host path.
    source: []const u8,
    /// Where it's mounted in the container.
    target: []const u8,
    read_only: bool = false,
};

/// See `Docker.createContainer`.
pub const ContainerSpec = struct {
    /// `null` for a generated name.
    name: ?[]const u8 = null,
    image: []const u8,
    /// Replaces the image's entrypoint.
    entrypoint: ?[]const u8 = null,
    /// `null` for the image's own command.
    command: ?[]const []const u8 = null,
    env: []const Label = &.{},
    working_dir: ?[]const u8 = null,
    /// eg: `1000:1000`.
    user: ?[]const u8 = null,
    labels: []const Label = &.{},
    mounts: []const Mount = &.{},
    /// A network's name or id, `none`, or `null` for the default bridge.
    network: ?[]const u8 = null,
    /// Aliases on `network`.
    network_aliases: []const []const u8 = &.{},
    /// Keeps stdin open, for `attach` with stdin, closing it once the attached client does.
    open_stdin: bool = false,
    /// Drops every capability, forbids gaining privileges & mounts the root fs read-only.
    hardened: bool = false,

    pub fn jsonStringify(self: ContainerSpec, jws: anytype) !void {
        try jws.beginObject();
        try jws.objectField("Image");
        try jws.write(self.image);
        if (self.entrypoint) |entrypoint| {
            try jws.objectField("Entrypoint");
            try jws.write(&[_][]const u8{entrypoint});
        }
        if (self.command) |command| {
            try jws.objectField("Cmd");
            try jws.write(command);
        }
        try jws.objectField("Env");
        try jws.beginArray();
        for (self.env) |env| {
            try jws.beginWriteRaw();
            try jws.writer.writeByte('"');
            try std.json.Stringify.encodeJsonStringChars(env.name, .{}, jws.writer);
            try jws.writer.writeByte('=');
            try std.json.Stringify.encodeJsonStringChars(env.value, .{}, jws.writer);
            try jws.writer.writeByte('"');
            jws.endWriteRaw();
        }
        try jws.endArray();
        if (self.working_dir) |dir| {
            try jws.objectField("WorkingDir");
            try jws.write(dir);
        }
        if (self.user) |user| {
            try jws.objectField("User");
            try jws.write(user);
        }
        try writeMap(jws, "Labels", self.labels);
        for ([_][]const u8{ "AttachStdout", "AttachStderr" }) |field| {
            try jws.objectField(field);
            try jws.write(true);
        }
        inline for (.{ "AttachStdin", "OpenStdin", "StdinOnce" }) |field| {
            try jws.objectField(field);
            try jws.write(self.open_stdin);
        }
        try jws.objectField("Tty");
        try jws.write(false);

        try jws.objectField("HostConfig");
        try jws.beginObject();
        try jws.objectField("Mounts");
        try jws.beginArray();
        for (self.mounts) |mount| {
            try jws.write(.{ .Type = "bind", .Source = mount.source, .Target = mount.target, .ReadOnly = mount.read_only });
        }
        try jws.endArray();
        if (self.network) |network| {
            try jws.objectField("NetworkMode");
            try jws.write(network);
        }
        if (self.hardened) {
            try jws.objectField("CapDrop");
            try jws.write(&[_][]const u8{"ALL"});
            try jws.objectField("SecurityOpt");
            try jws.write(&[_][]const u8{"no-new-privileges"});
            try jws.objectField("ReadonlyRootfs");
            try jws.write(true);
        }
        try jws.endObject();

        if (self.network) |network| if (self.network_aliases.len > 0) {
            try jws.objectField("NetworkingConfig");
            try jws.beginObject();
            try jws.objectField("EndpointsConfig");
            try jws.beginObject();
            try jws.objectField(network);
            try jws.write(.{ .Aliases = self.network_aliases });
            try jws.endObject();
            try jws.endObject();
        };
        try jws.endObject();
    }
};

fn writeMap(jws: anytype, field: []const u8, entries: []const Label) !void {
    try jws.objectField(field);
    try jws.beginObject();
    for (entries) |entry| {
        try jws.objectField(entry.name);
        try jws.write(entry.value);
    }
    try jws.endObject();
}

/// Splits an image reference into its name & tag. The tag is whatever follows the last `:` of the final path segment,
/// `latest` when there's none, so a digest such as `rust@sha256:abc` splits into `rust@sha256` & `abc`, which rejoin
/// with a `:` to the original reference.
pub fn splitImage(image: []const u8) struct { []const u8, []const u8 } {
    const last_segment = if (std.mem.findScalarLast(u8, image, '/')) |i| i + 1 else 0;
    if (std.mem.findScalarLast(u8, image[last_segment..], ':')) |i| {
        return .{ image[0 .. last_segment + i], image[last_segment + i + 1 ..] };
    }
    return .{ image, "latest" };
}

/// Whether API version `a` (eg: `1.44`) is older than `b`.
fn olderThan(a: []const u8, b: []const u8) bool {
    const parse = struct {
        fn f(v: []const u8) [2]u32 {
            var it = std.mem.splitScalar(u8, v, '.');
            const major = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
            const minor = std.fmt.parseInt(u32, it.next() orelse "0", 10) catch 0;
            return .{ major, minor };
        }
    }.f;
    const va, const vb = .{ parse(a), parse(b) };
    return va[0] < vb[0] or (va[0] == vb[0] and va[1] < vb[1]);
}

const testing = std.testing;

test "images are split into name & tag" {
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "rust", "rust", "latest" },
        .{ "rust:slim", "rust", "slim" },
        .{ "docker.io/library/rust:1.90-slim", "docker.io/library/rust", "1.90-slim" },
        .{ "localhost:5000/rust", "localhost:5000/rust", "latest" },
        .{ "localhost:5000/rust:slim", "localhost:5000/rust", "slim" },
        .{ "rust@sha256:abc", "rust@sha256", "abc" },
    };
    for (cases) |case| {
        const name, const tag = splitImage(case[0]);
        try testing.expectEqualStrings(case[1], name);
        try testing.expectEqualStrings(case[2], tag);
    }
}

test "api versions compare numerically" {
    try testing.expect(olderThan("1.44", "1.47"));
    try testing.expect(olderThan("1.9", "1.10"));
    try testing.expect(!olderThan("1.51", "1.47"));
    try testing.expect(!olderThan("1.47", "1.47"));
}

test "a container spec is Docker's JSON" {
    const json = try std.json.Stringify.valueAlloc(testing.allocator, ContainerSpec{
        .image = "busybox",
        .entrypoint = "sh",
        .command = &.{ "-c", "echo hi" },
        .env = &.{.{ .name = "A", .value = "b \"c\"" }},
        .user = "1000:1000",
        .labels = &.{.{ .name = "dev.doup.managed", .value = "true" }},
        .mounts = &.{.{ .source = "/tmp/w", .target = "/workspace", .read_only = true }},
        .network = "doup-x",
        .network_aliases = &.{"doup-proxy"},
        .open_stdin = true,
        .hardened = true,
    }, .{});
    defer testing.allocator.free(json);
    try testing.expectEqualStrings(
        \\{"Image":"busybox","Entrypoint":["sh"],"Cmd":["-c","echo hi"],"Env":["A=b \"c\""],"User":"1000:1000","Labels":{"dev.doup.managed":"true"},"AttachStdout":true,"AttachStderr":true,"AttachStdin":true,"OpenStdin":true,"StdinOnce":true,"Tty":false,"HostConfig":{"Mounts":[{"Type":"bind","Source":"/tmp/w","Target":"/workspace","ReadOnly":true}],"NetworkMode":"doup-x","CapDrop":["ALL"],"SecurityOpt":["no-new-privileges"],"ReadonlyRootfs":true},"NetworkingConfig":{"EndpointsConfig":{"doup-x":{"Aliases":["doup-proxy"]}}}}
    , json);

    const network = try std.json.Stringify.valueAlloc(testing.allocator, NetworkSpec{
        .name = "doup-x",
        .internal = true,
        .options = &.{.{ .name = "com.docker.network.bridge.gateway_mode_ipv4", .value = "isolated" }},
    }, .{});
    defer testing.allocator.free(network);
    try testing.expectEqualStrings(
        \\{"Name":"doup-x","Driver":"bridge","Internal":true,"Labels":{},"Options":{"com.docker.network.bridge.gateway_mode_ipv4":"isolated"}}
    , network);
}
