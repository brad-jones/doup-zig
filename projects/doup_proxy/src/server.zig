//! The proxy server that the containers a plugin runs talk to, through `HTTP(S)_PROXY`.
//!
//! Plain HTTP requests arrive in absolute-form. HTTPS is intercepted: every `CONNECT` is answered with a certificate
//! minted by the proxy's `CertAuthority`, so that the requests within can be checked & have secrets injected exactly
//! like plain HTTP. Every request goes through the one `Session` the server was started with. Only HTTP/1.1 is spoken,
//! in & out of the tunnels, see the README.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const tls = @import("tls");
const rules = @import("rules.zig");
const Headers = @import("headers.zig").Headers;
const session_mod = @import("session.zig");
const Session = session_mod.Session;
const CertAuthority = @import("cert_authority.zig").CertAuthority;
const upstream_mod = @import("upstream.zig");
const Target = upstream_mod.Target;

/// Serves connections with a session & a CA, both borrowed.
pub const Server = struct {
    gpa: Allocator,
    io: Io,
    session: *Session,
    ca: *CertAuthority,
    timeouts: upstream_mod.Timeouts = .{},

    /// Serves every connection accepted by `listener` until canceled, which cancels every connection too.
    ///
    /// Fails when accepting a connection fails for a reason other than the client going away.
    pub fn serve(self: *Server, listener: *net.Server) net.Server.AcceptError!void {
        var group: Io.Group = .init;
        defer group.cancel(self.io);
        while (true) {
            const stream = listener.accept(self.io) catch |err| switch (err) {
                error.ConnectionAborted, error.WouldBlock, error.ProtocolFailure => continue,
                else => |e| return e,
            };
            group.concurrent(self.io, serveConnection, .{ self, stream }) catch stream.close(self.io);
        }
    }

    fn serveConnection(self: *Server, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        const buffers = self.gpa.create(Buffers) catch return;
        defer self.gpa.destroy(buffers);
        var reader = stream.reader(self.io, &buffers.in);
        var writer = stream.writer(self.io, &buffers.out);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            var request = http.receiveHead() catch return;
            if (request.head.method == .CONNECT) {
                // The connection is the tunnel's from now on.
                return self.connect(arena.allocator(), &request, &reader.interface, &writer.interface, buffers);
            }
            const keep_alive = self.outer(arena.allocator(), &request) catch return;
            if (!keep_alive) return;
        }
    }

    /// Handles a plain HTTP request to the proxy itself, in absolute-form. Returns whether the connection may be kept.
    fn outer(self: *Server, arena: Allocator, request: *std.http.Server.Request) !bool {
        const target = try Target.fromUrl(arena, request.head.target) orelse
            return respondError(arena, request, .bad_request, "expected a request in absolute-form, ie: through HTTP_PROXY");
        if (target.scheme != .http) {
            return respondError(arena, request, .bad_request, "https must be tunnelled with CONNECT, ie: through HTTPS_PROXY");
        }
        const uri = try std.Uri.parse(request.head.target);
        var path: Io.Writer.Allocating = .init(arena);
        try uri.writeToStream(&path.writer, .{ .path = true, .query = true });
        return self.forward(arena, request, target, if (path.written().len == 0) "/" else path.written());
    }

    /// Answers a `CONNECT` & intercepts the TLS connection within.
    fn connect(self: *Server, arena: Allocator, request: *std.http.Server.Request, in: *Io.Reader, out: *Io.Writer, buffers: *Buffers) Io.Cancelable!void {
        const target = parseAuthority(arena, request.head.target) catch null orelse
            return refuse(arena, request, .bad_request, "expected host:port");
        if (self.session.precheck(arena, target) catch return) |reason| return refuse(arena, request, .forbidden, reason);
        const leaf = self.ca.acquire(target.host) catch |err| return refuse(arena, request, .bad_gateway, @errorName(err));
        out.writeAll("HTTP/1.1 200 OK\r\n\r\n") catch return self.ca.release(leaf);
        out.flush() catch return self.ca.release(leaf);

        const rng_source: std.Random.IoSource = .{ .io = self.io };
        const conn = tls.server(in, out, .{
            .rng = rng_source.interface(),
            .auth = &leaf.identity,
            .alpn_protocols = &.{"http/1.1"},
            .now = std.Io.Clock.real.now(self.io),
        });
        // The leaf is only needed for the handshake.
        self.ca.release(leaf);
        var tunnel = conn catch return;
        // Only tells the client the tunnel is closing, which closing the connection does anyway.
        defer if (tunnel.close()) |_| {} else |_| {};
        var tls_reader = tunnel.reader(&buffers.tunnel_in);
        var tls_writer = tunnel.writer(&buffers.tunnel_out);
        var http: std.http.Server = .init(&tls_reader.interface, &tls_writer.interface);
        while (true) {
            var request_arena: std.heap.ArenaAllocator = .init(self.gpa);
            defer request_arena.deinit();
            var inner_request = http.receiveHead() catch return;
            const keep_alive = self.inner(request_arena.allocator(), &inner_request, target) catch return;
            if (!keep_alive) return;
        }
    }

    /// Handles a request within an intercepted `CONNECT` tunnel to `target`.
    fn inner(self: *Server, arena: Allocator, request: *std.http.Server.Request, target: Target) !bool {
        if (!std.mem.startsWith(u8, request.head.target, "/")) {
            return respondError(arena, request, .bad_request, "expected a request in origin-form");
        }
        var it = request.iterateHeaders();
        while (it.next()) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "host")) continue;
            const host = stripPort(header.value);
            const normalized = try rules.normalizeHostAlloc(arena, host);
            if (!std.mem.eql(u8, normalized, target.host)) {
                return respondError(arena, request, .misdirected_request, try std.fmt.allocPrint(arena, "{s} is not {s}", .{ host, target.host }));
            }
        }
        return self.forward(arena, request, target, try arena.dupe(u8, request.head.target));
    }

    /// Sends `request` through the session & answers it. Returns whether the connection may be kept.
    fn forward(self: *Server, arena: Allocator, request: *std.http.Server.Request, target: Target, path: []const u8) !bool {
        // Read before the body, which invalidates the head.
        const headers: Headers = try .fromHead(arena, request.head_buffer);
        const method = request.head.method;
        const has_body = request.head.content_length != null or request.head.transfer_encoding != .none;
        var keep_alive = request.head.keep_alive;
        const length = request.head.content_length;
        const body_reader: ?*Io.Reader = if (has_body) try request.readerExpectContinue(try arena.alloc(u8, 16 * 1024)) else blk: {
            request.server.reader.state = .ready;
            break :blk null;
        };
        // Whatever of the body the upstream didn't read must go, so the next request can be read.
        defer if (body_reader) |body| {
            _ = body.discardRemaining() catch {
                keep_alive = false;
            };
        };

        const outcome = try self.session.send(arena, target, .{
            .method = method,
            .path = path,
            .headers = headers,
            .body = if (body_reader) |body| .{ .reader = .{ .reader = body, .length = length } } else .none,
        }, self.timeouts);
        const out = request.server.out;
        switch (outcome) {
            .denied => |denied| return writeError(arena, out, keep_alive, denied.status, denied.reason),
            .failed => |reason| return writeError(arena, out, keep_alive, .bad_gateway, reason),
            .response => |response_value| {
                var response = response_value;
                // Done with before the last flush, so its upstream connection is back in the pool & a cached body is
                // stored by the time the plugin has the whole response, eg: ready for its next request.
                var done = false;
                defer if (!done) response.deinit();
                const no_body = method == .HEAD or response.status == 204 or response.status == 304 or (response.status >= 100 and response.status < 200);
                const content_length: ?u64 = if (response.headers.get("content-length")) |text| std.fmt.parseInt(u64, std.mem.trim(u8, text, " "), 10) catch null else null;
                try out.print("HTTP/1.1 {d} {s}\r\n", .{ response.status, (@as(std.http.Status, @fromBackingInt(@intCast(response.status)))).phrase() orelse "" });
                for (response.headers.items()) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, "content-length")) continue;
                    try out.print("{s}: {s}\r\n", .{ header.name, header.value });
                }
                if (!keep_alive) try out.writeAll("connection: close\r\n");
                if (no_body) {
                    if (content_length) |len| try out.print("content-length: {d}\r\n", .{len});
                    try out.writeAll("\r\n");
                } else if (content_length) |len| {
                    try out.print("content-length: {d}\r\n\r\n", .{len});
                    var remaining = len;
                    while (remaining > 0) {
                        const data = response.body.peekGreedy(1) catch return false;
                        const n: usize = @intCast(@min(remaining, data.len));
                        try out.writeAll(data[0..n]);
                        response.body.toss(n);
                        remaining -= n;
                        if (remaining > 0) try out.flush();
                    }
                    // Reaching the end of the body is what finishes it, eg: stores it in the cache. When it fails the
                    // response is abandoned the same.
                    if (response.body.discardRemaining()) |_| {} else |_| {}
                } else {
                    try out.writeAll("transfer-encoding: chunked\r\n\r\n");
                    while (true) {
                        const data = response.body.peekGreedy(1) catch |err| switch (err) {
                            error.EndOfStream => break,
                            // Without the last chunk the client knows the response is incomplete.
                            error.ReadFailed => return false,
                        };
                        try out.print("{x}\r\n", .{data.len});
                        try out.writeAll(data);
                        try out.writeAll("\r\n");
                        response.body.toss(data.len);
                        try out.flush();
                    }
                    try out.writeAll("0\r\n\r\n");
                }
                done = true;
                response.deinit();
                try out.flush();
                return keep_alive;
            },
        }
    }
};

/// The buffers of one client connection, & of its tunnel when it's a `CONNECT`.
const Buffers = struct {
    in: [tls.input_buffer_len]u8,
    out: [tls.output_buffer_len]u8,
    tunnel_in: [64 * 1024]u8,
    tunnel_out: [16 * 1024]u8,
};

/// `respondError` for a `CONNECT`, after which the connection is closed whatever happens.
fn refuse(arena: Allocator, request: *std.http.Server.Request, status: std.http.Status, reason: []const u8) void {
    if (respondError(arena, request, status, reason)) |_| {} else |_| {}
}

/// Answers with an error from the proxy itself, for requests whose body was never read. Returns false: the connection
/// is not kept, as the body may still be on its way.
fn respondError(arena: Allocator, request: *std.http.Server.Request, status: std.http.Status, reason: []const u8) !bool {
    const response = try session_mod.errorResponse(arena, status, reason);
    try request.respond(response.body, .{ .status = status, .keep_alive = false, .extra_headers = response.headers });
    return false;
}

fn writeError(arena: Allocator, out: *Io.Writer, keep_alive: bool, status: std.http.Status, reason: []const u8) !bool {
    const response = try session_mod.errorResponse(arena, status, reason);
    try out.print("HTTP/1.1 {d} {s}\r\n", .{ @backingInt(status), status.phrase() orelse "" });
    for (response.headers) |header| try out.print("{s}: {s}\r\n", .{ header.name, header.value });
    if (!keep_alive) try out.writeAll("connection: close\r\n");
    try out.print("content-length: {d}\r\n\r\n{s}", .{ response.body.len, response.body });
    try out.flush();
    return keep_alive;
}

/// The target of a `CONNECT`'s authority-form, eg: `example.com:443` or `[::1]:8443`.
fn parseAuthority(arena: Allocator, authority: []const u8) !?Target {
    const colon = std.mem.lastIndexOfScalar(u8, authority, ':') orelse return null;
    const host = authority[0..colon];
    const port = std.fmt.parseInt(u16, authority[colon + 1 ..], 10) catch return null;
    if (host.len == 0 or port == 0) return null;
    if (std.mem.indexOfScalar(u8, host, ':') != null and !std.mem.startsWith(u8, host, "[")) return null;
    return try Target.init(arena, .https, host, port);
}

/// A `Host` header's host, without its port.
fn stripPort(host: []const u8) []const u8 {
    const colon = std.mem.lastIndexOfScalar(u8, host, ':') orelse return host;
    const port = host[colon + 1 ..];
    if (port.len == 0) return host;
    for (port) |b| if (!std.ascii.isDigit(b)) return host;
    // `::1` without brackets has no port.
    if (std.mem.indexOfScalar(u8, host[0..colon], ':') != null and !std.mem.endsWith(u8, host[0..colon], "]")) return host;
    return host[0..colon];
}

const testing = std.testing;

test "connect targets are host & port" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try parseAuthority(a, "Example.com:443")).?.eql(.{ .scheme = .https, .host = "example.com", .port = 443 }));
    try testing.expect((try parseAuthority(a, "[::1]:8443")).?.eql(.{ .scheme = .https, .host = "::1", .port = 8443 }));
    for ([_][]const u8{ "example.com", "example.com:", ":443", "example.com:x", "::1:443" }) |bad| {
        try testing.expectEqual(@as(?Target, null), try parseAuthority(a, bad));
    }
}

test "hosts lose their port" {
    try testing.expectEqualStrings("example.com", stripPort("example.com:8443"));
    try testing.expectEqualStrings("example.com", stripPort("example.com"));
    try testing.expectEqualStrings("[::1]", stripPort("[::1]:8443"));
    try testing.expectEqualStrings("::1", stripPort("::1"));
}
