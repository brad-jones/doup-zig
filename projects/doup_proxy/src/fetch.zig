//! A minimal HTTP client for the proxy's own requests, eg: to exchange an OIDC token. These aren't a plugin's
//! requests, so no policy applies to them.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Header = std.http.Header;
const build_options = @import("build_options");
const rules = @import("rules.zig");
const policy = @import("policy.zig");
const upstream_mod = @import("upstream.zig");
const Upstream = upstream_mod.Upstream;
const Target = upstream_mod.Target;

/// The most of a response body `DirectFetch` reads.
const max_body = 10 * 1024 * 1024;

pub const Request = struct {
    method: std.http.Method = .GET,
    /// Absolute, eg: `https://sts.amazonaws.com/`.
    url: []const u8,
    headers: []const Header = &.{},
    body: []const u8 = "",
};

pub const Response = struct {
    status: u16,
    body: []const u8,
};

/// Every way a fetch can fail.
pub const Error = error{
    /// The URL is not an absolute http(s) URL.
    InvalidUrl,
    /// The URL's host could not be resolved.
    ResolveFailed,
    /// Sending the request failed, eg: the connection was refused.
    RequestFailed,
    /// Reading the response's body failed.
    BodyFailed,
    /// The response's body is larger than the most that's read.
    BodyTooLarge,
    OutOfMemory,
    Canceled,
};

/// Sends a request & reads the whole response.
pub const Fetch = struct {
    ptr: *anyopaque,
    fetchFn: *const fn (ptr: *anyopaque, io: Io, arena: Allocator, request: Request) Error!Response,

    /// The response is allocated with `arena`.
    pub fn fetch(self: Fetch, io: Io, arena: Allocator, request: Request) Error!Response {
        return self.fetchFn(self.ptr, io, arena, request);
    }
};

/// Fetches straight from the network.
pub const DirectFetch = struct {
    upstream: *Upstream,
    resolver: policy.Resolver,

    pub fn fetcher(self: *DirectFetch) Fetch {
        return .{ .ptr = self, .fetchFn = fetch };
    }

    fn fetch(ptr: *anyopaque, io: Io, arena: Allocator, request: Request) Error!Response {
        const self: *DirectFetch = @ptrCast(@alignCast(ptr));
        const target = try Target.fromUrl(arena, request.url) orelse return error.InvalidUrl;
        const uri = std.Uri.parse(request.url) catch return error.InvalidUrl;
        const ip = rules.Ip.parse(target.host) orelse blk: {
            const ips = self.resolver.resolve(io, arena, target.host) catch |err| return switch (err) {
                error.OutOfMemory, error.Canceled => |e| e,
                else => error.ResolveFailed,
            };
            if (ips.len == 0) return error.ResolveFailed;
            break :blk ips[0];
        };

        var headers: std.ArrayList(Header) = .empty;
        try headers.append(arena, .{ .name = "host", .value = try target.authority(arena) });
        var has_user_agent = false;
        for (request.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "host")) continue;
            if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) has_user_agent = true;
            try headers.append(arena, header);
        }
        if (!has_user_agent) try headers.append(arena, .{ .name = "user-agent", .value = "doup-proxy/" ++ build_options.version });

        var path: Io.Writer.Allocating = .init(arena);
        uri.writeToStream(&path.writer, .{ .path = true, .query = true }) catch return error.OutOfMemory;
        const path_and_query = if (path.written().len == 0) "/" else path.written();
        var response = self.upstream.send(arena, target, ip, .{
            .method = request.method,
            .path = path_and_query,
            .headers = headers.items,
            .body = if (request.body.len > 0 or request.method.requestHasBody()) .{ .bytes = request.body } else .none,
        }, .{}, null) catch |err| return switch (err) {
            error.OutOfMemory, error.Canceled => |e| e,
            else => error.RequestFailed,
        };
        defer response.deinit();
        const body = response.body.allocRemaining(arena, .limited(max_body)) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => error.BodyTooLarge,
            error.ReadFailed => error.BodyFailed,
        };
        return .{ .status = response.status, .body = body };
    }
};

const testing = std.testing;

/// Answers one request with its target & user agent.
fn answerOnce(server: *Io.net.Server, io: Io) Io.Cancelable!void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var in_buf: [4096]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    var writer = stream.writer(io, &out_buf);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    var request = http.receiveHead() catch return;
    var it = request.iterateHeaders();
    var user_agent: []const u8 = "";
    while (it.next()) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) user_agent = header.value;
    }
    var buf: [512]u8 = undefined;
    const body = std.fmt.bufPrint(&buf, "{s} {s}", .{ request.head.target, user_agent }) catch return;
    request.respond(body, .{ .status = .created, .keep_alive = false }) catch return;
}

test "fetches the whole response with the proxy's user agent" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var answering = try io.concurrent(answerOnce, .{ &server, io });
    defer answering.cancel(io) catch {};

    const upstream: *Upstream = try .init(testing.allocator, io, &.{});
    defer upstream.deinit();
    var system: policy.SystemResolver = .{};
    var direct: DirectFetch = .{ .upstream = upstream, .resolver = system.resolver() };
    const fetcher = direct.fetcher();
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/token?a=1", .{server.socket.address.getPort()});
    const response = try fetcher.fetch(io, arena.allocator(), .{ .url = url });
    try testing.expectEqual(@as(u16, 201), response.status);
    try testing.expectEqualStrings("/token?a=1 doup-proxy/" ++ build_options.version, response.body);
    try testing.expectError(error.InvalidUrl, fetcher.fetch(io, arena.allocator(), .{ .url = "ftp://example.com/" }));
}
