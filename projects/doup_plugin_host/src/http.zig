//! How a session's plugin's outbound `wasi:http` requests are sent, see `HttpPolicy` & `send`.
//!
//! The runtime hands each request it gets from a guest to `send`, & gives the guest back either the response or a
//! `wasi:http` `error-code` (`ErrorCode`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_proxy = @import("doup_proxy");
const Session = doup_proxy.Session;
const Timeouts = doup_proxy.upstream.Timeouts;

/// How a session's plugin's outbound `wasi:http` requests are sent.
pub const HttpPolicy = union(enum) {
    /// Every request is refused with `HTTP-request-denied`.
    denied,

    /// Sent through doup's proxy (see `network`): its rules decide where they may go, it swaps the placeholders of
    /// secrets for their real values & answers from the shared response cache. Borrowed.
    proxied: *Session,

    /// Sent straight to their destination: no rules, no secret swapping, no cache. Only for when the bot config has
    /// disabled the proxy.
    direct,

    pub fn eql(a: HttpPolicy, b: HttpPolicy) bool {
        return switch (a) {
            .denied => b == .denied,
            .direct => b == .direct,
            .proxied => |session| b == .proxied and b.proxied == session,
        };
    }
};

/// A request from a guest.
pub const Request = struct {
    method: std.http.Method,
    /// Absolute, eg: `https://api.github.com/repos/o/r?x=1`.
    url: []const u8,
    headers: []const std.http.Header = &.{},
    body: doup_proxy.upstream.Body = .none,
    /// The guest's own, where it gave any.
    timeouts: Timeouts = .{},
};

/// The `wasi:http` `error-code` a guest gets when its request isn't answered, named as in WIT.
pub const ErrorCode = union(enum) {
    @"HTTP-request-denied",
    @"HTTP-request-URI-invalid",
    @"connection-refused",
    @"connection-timeout",
    @"connection-read-timeout",
    @"TLS-protocol-error",
    @"HTTP-protocol-error",
    @"destination-not-found",
    @"internal-error": ?[]const u8,
};

/// A response for a guest. `deinit` it once its body has been read (or not).
pub const Response = struct {
    status: u16,
    headers: []const std.http.Header,
    body: *Io.Reader,
    source: Source,

    const Source = union(enum) {
        proxied: doup_proxy.session.Response,
        /// The proxy's own explanation of why it refused the request.
        fixed,
        direct: *Direct,
    };

    pub fn deinit(self: *Response) void {
        switch (self.source) {
            .proxied => |*response| response.deinit(),
            .fixed => {},
            .direct => |direct| direct.deinit(),
        }
    }
};

pub const Outcome = union(enum) {
    response: Response,
    failed: ErrorCode,
};

/// Sends `request` as `policy` says, everything allocated with `arena`, which must outlive the response.
pub fn send(arena: Allocator, io: Io, policy: HttpPolicy, request: Request) (Allocator.Error || Io.Cancelable)!Outcome {
    switch (policy) {
        .denied => return .{ .failed = .@"HTTP-request-denied" },
        .direct => return sendDirect(arena, io, request),
        .proxied => |session| {
            const target = try doup_proxy.upstream.Target.fromUrl(arena, request.url) orelse return .{ .failed = .@"HTTP-request-URI-invalid" };
            const uri = std.Uri.parse(request.url) catch return .{ .failed = .@"HTTP-request-URI-invalid" };
            switch (try session.send(arena, target, .{
                .method = request.method,
                .path = try originForm(arena, uri),
                .headers = try .fromSlice(arena, request.headers),
                .body = request.body,
            }, request.timeouts)) {
                .response => |response| return .{ .response = .{
                    .status = response.status,
                    .headers = response.headers.items(),
                    .body = response.body,
                    .source = .{ .proxied = response },
                } },
                // The guest gets the proxy's explanation, as it would through the sidecar proxy.
                .denied => |denied| {
                    const explained = try doup_proxy.session.errorResponse(arena, denied.status, denied.reason);
                    const body = try arena.create(Io.Reader);
                    body.* = .fixed(explained.body);
                    return .{ .response = .{ .status = @backingInt(explained.status), .headers = explained.headers, .body = body, .source = .fixed } };
                },
                .failed => |reason| return .{ .failed = errorCode(reason) },
            }
        },
    }
}

/// The `error-code` of a request the proxy failed to send, from its reason (see `doup_proxy.upstream.Failure`).
pub fn errorCode(reason: []const u8) ErrorCode {
    const prefixes = [_]struct { []const u8, ErrorCode }{
        .{ "failed to connect", .@"connection-refused" },
        .{ "timed out connecting", .@"connection-timeout" },
        .{ "the TLS handshake failed", .@"TLS-protocol-error" },
        .{ "timed out waiting for the response", .@"connection-read-timeout" },
        .{ "the HTTP exchange failed", .@"HTTP-protocol-error" },
    };
    for (prefixes) |entry| if (std.mem.startsWith(u8, reason, entry[0])) return entry[1];
    return .{ .@"internal-error" = reason };
}

/// `/path?query` of `uri`, `/` when it has no path.
fn originForm(arena: Allocator, uri: std.Uri) Allocator.Error![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    uri.writeToStream(&out.writer, .{ .path = true, .query = true }) catch return error.OutOfMemory;
    if (out.written().len == 0) return "/";
    return out.written();
}

/// A request sent straight to its destination with `std.http.Client`, kept alive while its body is read.
const Direct = struct {
    client: std.http.Client,
    request: std.http.Client.Request,
    transfer_buffer: [64 * 1024]u8,

    fn deinit(self: *Direct) void {
        self.request.deinit();
        self.client.deinit();
    }
};

fn sendDirect(arena: Allocator, io: Io, request: Request) (Allocator.Error || Io.Cancelable)!Outcome {
    const uri = std.Uri.parse(request.url) catch return .{ .failed = .@"HTTP-request-URI-invalid" };
    const direct = try arena.create(Direct);
    direct.client = .{ .allocator = arena, .io = io };
    errdefer direct.client.deinit();
    direct.request = direct.client.request(request.method, uri, .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        // Exactly what the guest sent, nothing added.
        .headers = .{ .user_agent = .omit, .accept_encoding = .omit, .connection = .omit },
        .extra_headers = request.headers,
    }) catch |err| return .{ .failed = directErrorCode(err) };
    errdefer direct.request.deinit();
    switch (request.body) {
        .none => direct.request.sendBodiless() catch |err| return .{ .failed = directErrorCode(err) },
        .bytes => |bytes| {
            direct.request.transfer_encoding = .{ .content_length = bytes.len };
            var body = direct.request.sendBodyUnflushed(&.{}) catch |err| return .{ .failed = directErrorCode(err) };
            body.writer.writeAll(bytes) catch return .{ .failed = .@"HTTP-protocol-error" };
            body.end() catch return .{ .failed = .@"HTTP-protocol-error" };
            direct.request.connection.?.flush() catch return .{ .failed = .@"HTTP-protocol-error" };
        },
        .reader => |r| {
            direct.request.transfer_encoding = if (r.length) |len| .{ .content_length = len } else .chunked;
            var body = direct.request.sendBodyUnflushed(&.{}) catch |err| return .{ .failed = directErrorCode(err) };
            _ = r.reader.streamRemaining(&body.writer) catch return .{ .failed = .@"HTTP-protocol-error" };
            body.end() catch return .{ .failed = .@"HTTP-protocol-error" };
            direct.request.connection.?.flush() catch return .{ .failed = .@"HTTP-protocol-error" };
        },
    }
    var response = direct.request.receiveHead(&.{}) catch |err| return .{ .failed = directErrorCode(err) };
    var headers: std.ArrayList(std.http.Header) = .empty;
    var it = response.head.iterateHeaders();
    while (it.next()) |header| try headers.append(arena, .{ .name = try arena.dupe(u8, header.name), .value = try arena.dupe(u8, header.value) });
    const status: u16 = @backingInt(response.head.status);
    return .{ .response = .{
        .status = status,
        .headers = headers.items,
        .body = response.reader(&direct.transfer_buffer),
        .source = .{ .direct = direct },
    } };
}

fn directErrorCode(err: anyerror) ErrorCode {
    return switch (err) {
        error.ConnectionRefused => .@"connection-refused",
        error.ConnectionTimedOut => .@"connection-timeout",
        error.UnknownHostName, error.HostLacksNetworkAddresses, error.NameServerFailure => .@"destination-not-found",
        error.TlsInitializationFailed, error.TlsFailure, error.TlsAlert, error.CertificateBundleLoadFailure => .@"TLS-protocol-error",
        error.UnsupportedUriScheme, error.UriMissingHost, error.UriHostTooLong => .@"HTTP-request-URI-invalid",
        else => .{ .@"internal-error" = @errorName(err) },
    };
}

const testing = std.testing;

/// Answers one request with the `Authorization` header it got.
const Echo = struct {
    server: Io.net.Server,

    fn start() !Echo {
        var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
        return .{ .server = try address.listen(testing.io, .{ .reuse_address = true }) };
    }

    fn port(self: *Echo) u16 {
        return self.server.socket.address.getPort();
    }

    fn answerOnce(self: *Echo) Io.Cancelable!void {
        const stream = self.server.accept(testing.io) catch return;
        defer stream.close(testing.io);
        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(testing.io, &in_buf);
        var writer = stream.writer(testing.io, &out_buf);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = http.receiveHead() catch return;
        var auth_buf: [256]u8 = undefined;
        var auth: []const u8 = "";
        var it = request.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) auth = std.fmt.bufPrint(&auth_buf, "{s}", .{header.value}) catch "";
        }
        request.respond(auth, .{}) catch return;
    }
};

const placeholder = "doup_0123456789abcdef0123456789abcdef01234567";

fn proxied(allow: []const []const u8) !*Session {
    return Session.create(testing.allocator, testing.io, .{
        .id = "test",
        .allow = allow,
        .secrets = &.{.{ .name = "token", .placeholder = placeholder, .hosts = &.{"127.0.0.1"}, .source = .{ .value = "real" } }},
    }, .{}, null);
}

fn sendTo(arena: Allocator, policy: HttpPolicy, url: []const u8) !Outcome {
    return send(arena, testing.io, policy, .{
        .method = .GET,
        .url = url,
        .headers = &.{.{ .name = "authorization", .value = "Bearer " ++ placeholder }},
    });
}

fn bodyOf(arena: Allocator, outcome: *Outcome) ![]u8 {
    defer outcome.response.deinit();
    return outcome.response.body.allocRemaining(arena, .unlimited);
}

test "requests are denied without a network" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expect((try sendTo(arena.allocator(), .denied, "https://example.com/")).failed == .@"HTTP-request-denied");
}

test "direct requests get no rules & no secrets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var echo: Echo = try .start();
    defer echo.server.deinit(testing.io);
    var answering = try testing.io.concurrent(Echo.answerOnce, .{&echo});
    defer answering.cancel(testing.io) catch {};
    // A loopback address, which the proxy would refuse.
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{echo.port()});
    var outcome = try sendTo(arena.allocator(), .direct, url);
    try testing.expectEqual(@as(u16, 200), outcome.response.status);
    try testing.expectEqualStrings("Bearer " ++ placeholder, try bodyOf(arena.allocator(), &outcome));
}

test "the proxy explains what it denies" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const session = try proxied(&.{});
    defer session.destroy();
    var outcome = try sendTo(arena.allocator(), .{ .proxied = session }, "http://127.0.0.2:1/");
    try testing.expectEqual(@as(u16, 403), outcome.response.status);
    var reason: ?[]const u8 = null;
    for (outcome.response.headers) |header| {
        if (std.ascii.eqlIgnoreCase(header.name, "x-doup-reason")) reason = header.value;
    }
    try testing.expect(reason != null);
    try testing.expect(std.mem.startsWith(u8, try bodyOf(arena.allocator(), &outcome), "doup proxy: "));
}

test "allowed requests get their secrets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const session = try proxied(&.{"127.0.0.1"});
    defer session.destroy();
    var echo: Echo = try .start();
    defer echo.server.deinit(testing.io);
    var answering = try testing.io.concurrent(Echo.answerOnce, .{&echo});
    defer answering.cancel(testing.io) catch {};
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{echo.port()});
    var outcome = try sendTo(arena.allocator(), .{ .proxied = session }, url);
    try testing.expectEqual(@as(u16, 200), outcome.response.status);
    try testing.expectEqualStrings("Bearer real", try bodyOf(arena.allocator(), &outcome));
}

test "failures are wasi:http error codes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const session = try proxied(&.{"127.0.0.1"});
    defer session.destroy();
    // A port nothing listens on.
    var echo: Echo = try .start();
    const unused = echo.port();
    echo.server.deinit(testing.io);
    const url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/", .{unused});
    try testing.expect((try sendTo(arena.allocator(), .{ .proxied = session }, url)).failed == .@"connection-refused");
    try testing.expect((try sendTo(arena.allocator(), .{ .proxied = session }, "not a url")).failed == .@"HTTP-request-URI-invalid");

    try testing.expect(errorCode("timed out connecting") == .@"connection-timeout");
    try testing.expectEqualStrings("could not resolve secret x: boom", errorCode("could not resolve secret x: boom").@"internal-error".?);
}
