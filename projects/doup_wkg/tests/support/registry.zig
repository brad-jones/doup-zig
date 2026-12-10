//! What the integration tests resolve packages from: local registries & a fake OCI registry.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;

/// Publishes `content` as `<namespace>:<name>@<version>` to the local registry at `root`.
pub fn publishLocal(io: Io, root: []const u8, namespace: []const u8, name: []const u8, version: []const u8, content: []const u8) !void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ root, namespace, name });
    try Io.Dir.cwd().createDirPath(io, dir);
    var file_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&file_buf, "{s}/{s}.wasm", .{ dir, version });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = content });
}

/// A minimal OCI distribution registry over plain HTTP, serving packages the way wkg publishes them: one layer of
/// `application/wasm` per version. Every request needs `Authorization: Bearer <token>`, handed out by `/token` after a
/// `401` with a bearer challenge, like ghcr.io does for anonymous pulls. `/.well-known/wasm-pkg/registry.json` says
/// packages are under `prefix`.
pub const FakeOci = struct {
    gpa: Allocator,
    io: Io,
    server: net.Server,
    group: Io.Group = .init,
    /// Repository (eg: `test/plugin`) → versions.
    packages: std.array_hash_map.String(std.array_hash_map.String([]const u8)) = .empty,
    prefix: []const u8 = "",
    blob_requests: std.atomic.Value(u32) = .init(0),
    token: []const u8 = "secret-token",

    pub fn start(gpa: Allocator, io: Io) !*FakeOci {
        var address: net.IpAddress = try .parse("127.0.0.1", 0);
        const self = try gpa.create(FakeOci);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .io = io, .server = try address.listen(io, .{ .reuse_address = true }) };
        try self.group.concurrent(io, acceptLoop, .{self});
        return self;
    }

    pub fn stop(self: *FakeOci) void {
        self.group.cancel(self.io);
        self.server.deinit(self.io);
        for (self.packages.values()) |*versions| versions.deinit(self.gpa);
        self.packages.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// eg: `127.0.0.1:41234`.
    pub fn host(self: *FakeOci, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "127.0.0.1:{d}", .{self.server.socket.address.getPort()}) catch @panic("buf is too small for the host");
    }

    /// Publishes `content` (borrowed) at `repository:version`.
    pub fn publish(self: *FakeOci, repository: []const u8, version: []const u8, content: []const u8) !void {
        const slot = try self.packages.getOrPut(self.gpa, repository);
        if (!slot.found_existing) slot.value_ptr.* = .empty;
        try slot.value_ptr.put(self.gpa, version, content);
    }

    pub fn blobRequests(self: *FakeOci) u32 {
        return self.blob_requests.load(.seq_cst);
    }

    fn acceptLoop(self: *FakeOci) Io.Cancelable!void {
        while (true) {
            const stream = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            self.group.concurrent(self.io, serve, .{ self, stream }) catch stream.close(self.io);
        }
    }

    fn serve(self: *FakeOci, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var in_buf: [16 * 1024]u8 = undefined;
        var out_buf: [16 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = http.receiveHead() catch return;
            self.answer(&request) catch return;
        }
    }

    fn answer(self: *FakeOci, request: *std.http.Server.Request) !void {
        var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const target = try a.dupe(u8, request.head.target);
        const path = if (std.mem.findScalar(u8, target, '?')) |q| target[0..q] else target;
        var authorized = false;
        const expected = try std.fmt.allocPrint(a, "Bearer {s}", .{self.token});
        var it = request.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) authorized = std.mem.eql(u8, header.value, expected);
        }

        var host_buf: [64]u8 = undefined;
        const json: []const std.http.Header = &.{.{ .name = "content-type", .value = "application/json" }};
        if (std.mem.eql(u8, path, "/.well-known/wasm-pkg/registry.json")) {
            const body = try std.fmt.allocPrint(a, "{{\"preferredProtocol\":\"oci\",\"oci\":{{\"registry\":\"{s}\",\"namespacePrefix\":\"{s}\"}}}}", .{ self.host(&host_buf), self.prefix });
            return request.respond(body, .{ .extra_headers = json });
        }
        if (std.mem.eql(u8, path, "/token")) {
            const body = try std.fmt.allocPrint(a, "{{\"token\":\"{s}\"}}", .{self.token});
            return request.respond(body, .{ .extra_headers = json });
        }
        if (!std.mem.startsWith(u8, path, "/v2/")) return request.respond("", .{ .status = .not_found });
        if (!authorized) {
            const challenge = try std.fmt.allocPrint(a, "Bearer realm=\"http://{s}/token\",service=\"fake\",scope=\"repository:x:pull\"", .{self.host(&host_buf)});
            return request.respond("{\"errors\":[{\"code\":\"UNAUTHORIZED\",\"message\":\"authentication required\"}]}", .{
                .status = .unauthorized,
                .extra_headers = &.{.{ .name = "www-authenticate", .value = challenge }},
            });
        }
        if (std.mem.eql(u8, path, "/v2/")) return request.respond("{}", .{ .extra_headers = json });

        // /v2/<repository>/<kind>/<ref>
        const rest = path["/v2/".len..];
        if (std.mem.find(u8, rest, "/tags/list")) |at| {
            const versions = self.packages.get(rest[0..at]) orelse return notFound(request);
            var tags: std.ArrayList([]const u8) = .empty;
            try tags.appendSlice(a, versions.keys());
            try tags.append(a, "sha256-0123.sig");
            const body = try std.json.Stringify.valueAlloc(a, .{ .name = rest[0..at], .tags = tags.items }, .{});
            return request.respond(body, .{ .extra_headers = json });
        }
        if (std.mem.find(u8, rest, "/manifests/")) |at| {
            const versions = self.packages.get(rest[0..at]) orelse return notFound(request);
            const content = versions.get(rest[at + "/manifests/".len ..]) orelse return notFound(request);
            const layer = digestOf(content);
            const config = digestOf("{}");
            const body = try std.fmt.allocPrint(a,
                \\{{"schemaVersion":2,"mediaType":"application/vnd.oci.image.manifest.v1+json","config":{{"mediaType":"application/vnd.wasm.config.v0+json","digest":"{s}","size":2}},"layers":[{{"mediaType":"application/wasm","digest":"{s}","size":{d}}}]}}
            , .{ &config, &layer, content.len });
            const manifest_digest = digestOf(body);
            return request.respond(body, .{ .extra_headers = &.{
                .{ .name = "content-type", .value = "application/vnd.oci.image.manifest.v1+json" },
                .{ .name = "docker-content-digest", .value = &manifest_digest },
            } });
        }
        if (std.mem.find(u8, rest, "/blobs/")) |at| {
            _ = self.blob_requests.fetchAdd(1, .seq_cst);
            const versions = self.packages.get(rest[0..at]) orelse return notFound(request);
            const ref = rest[at + "/blobs/".len ..];
            for (versions.values()) |content| {
                if (std.mem.eql(u8, ref, &digestOf(content))) {
                    return request.respond(content, .{ .extra_headers = &.{.{ .name = "content-type", .value = "application/octet-stream" }} });
                }
            }
        }
        return notFound(request);
    }

    fn notFound(request: *std.http.Server.Request) !void {
        return request.respond("{\"errors\":[{\"code\":\"NAME_UNKNOWN\",\"message\":\"not found\"}]}", .{ .status = .not_found });
    }
};

/// `sha256:<hex>` of `bytes`.
pub fn digestOf(bytes: []const u8) [71]u8 {
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    return ("sha256:" ++ std.fmt.bytesToHex(hash, .lower)).*;
}
