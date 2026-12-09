//! Sends a request on to where it's going, connecting to exactly the IP address the policy allowed.
//!
//! Connections are kept & reused, per destination (the target & the IP address), as a new one costs a TCP & a TLS
//! handshake, often more than the request itself. Only HTTP/1.1 is spoken, see the README.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const tls = @import("tls");
const mozilla_roots = @import("mozilla_roots");
const rules = @import("rules.zig");
const Ip = rules.Ip;
const headers_mod = @import("headers.zig");
const Header = headers_mod.Header;
const Headers = headers_mod.Headers;

/// How long a connection may sit idle before it's no longer reused. Servers close idle connections too, usually after
/// a minute or more.
const idle_timeout: Io.Duration = .fromSeconds(30);

/// The most idle connections kept per destination.
const max_idle = 32;

/// The largest response head read.
const max_head_len = 64 * 1024;

/// Whether a request is sent over TLS.
pub const Scheme = enum {
    http,
    https,

    pub fn defaultPort(self: Scheme) u16 {
        return switch (self) {
            .http => 80,
            .https => 443,
        };
    }
};

/// Where a request is going.
pub const Target = struct {
    scheme: Scheme,
    /// Lower case, without IPv6 brackets or a trailing dot.
    host: []const u8,
    port: u16,

    /// Copies `host` into `allocator`, normalized.
    pub fn init(allocator: Allocator, scheme: Scheme, host: []const u8, port: u16) Allocator.Error!Target {
        return .{ .scheme = scheme, .host = try rules.normalizeHostAlloc(allocator, host), .port = port };
    }

    /// The target of an absolute URL, eg: `https://example.com/a`. `null` for any other scheme, or no host.
    pub fn fromUrl(allocator: Allocator, text: []const u8) Allocator.Error!?Target {
        const uri = std.Uri.parse(text) catch return null;
        const scheme: Scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
            .http
        else if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
            .https
        else
            return null;
        const component = uri.host orelse return null;
        const host = component.toRawMaybeAlloc(allocator) catch return error.OutOfMemory;
        if (host.len == 0) return null;
        return try init(allocator, scheme, host, uri.port orelse scheme.defaultPort());
    }

    /// `host[:port]`, the port only when it isn't the scheme's default. An IPv6 host is put in brackets.
    pub fn authority(self: Target, allocator: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "{f}", .{Authority{ .target = self }});
    }

    /// The absolute URL of `path_and_query` at this target.
    pub fn url(self: Target, allocator: Allocator, path_and_query: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(allocator, "{f}{s}", .{ self, path_and_query });
    }

    /// eg: `https://example.com`.
    pub fn format(self: Target, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("{t}://{f}", .{ self.scheme, Authority{ .target = self } });
    }

    pub fn eql(a: Target, b: Target) bool {
        return a.scheme == b.scheme and a.port == b.port and std.mem.eql(u8, a.host, b.host);
    }
};

const Authority = struct {
    target: Target,

    pub fn format(self: Authority, writer: *Io.Writer) Io.Writer.Error!void {
        const t = self.target;
        if (std.mem.indexOfScalar(u8, t.host, ':') != null) {
            try writer.print("[{s}]", .{t.host});
        } else {
            try writer.writeAll(t.host);
        }
        if (t.port != t.scheme.defaultPort()) try writer.print(":{d}", .{t.port});
    }
};

/// How long each part of a request may take.
pub const Timeouts = struct {
    /// Up to a usable connection: the TCP connect & the TLS handshake.
    connect: Io.Duration = .fromSeconds(30),
    /// Until the response's headers.
    first_byte: Io.Duration = .fromSeconds(300),
    /// Between each part of the response's body.
    between_bytes: Io.Duration = .fromSeconds(300),
};

/// What a request sends after its head.
pub const Body = union(enum) {
    none,
    bytes: []const u8,
    /// Streamed from `reader`, in full. Without a `length` it's sent chunked.
    reader: struct { reader: *Io.Reader, length: ?u64 },
};

pub const Request = struct {
    method: std.http.Method,
    /// Origin-form, eg: `/a?b`.
    path: []const u8,
    /// End to end headers only, including `Host`. The body's framing (`Content-Length` or `Transfer-Encoding`) is
    /// set from `body`, any given are ignored.
    headers: []const Header,
    body: Body = .none,
};

/// Every way sending a request upstream can fail, see `Failure` for the details.
pub const SendError = error{
    ConnectFailed,
    ConnectTimeout,
    TlsFailed,
    ResponseTimeout,
    /// The exchange failed, eg: the connection was closed or the response was not HTTP/1.
    HttpFailed,
    OutOfMemory,
    Canceled,
};

/// Why `Upstream.send` failed, beyond its error.
pub const Failure = struct {
    /// What failed underneath, eg: `error.ConnectionRefused`.
    cause: ?anyerror = null,

    /// eg: `failed to connect: ConnectionRefused`.
    pub fn describe(self: Failure, allocator: Allocator, err: SendError) Allocator.Error![]const u8 {
        const what = switch (err) {
            error.ConnectFailed => "failed to connect",
            error.ConnectTimeout => "timed out connecting",
            error.TlsFailed => "the TLS handshake failed",
            error.ResponseTimeout => "timed out waiting for the response",
            error.HttpFailed => "the HTTP exchange failed",
            error.OutOfMemory => "out of memory",
            error.Canceled => "canceled",
        };
        if (self.cause) |cause| return std.fmt.allocPrint(allocator, "{s}: {t}", .{ what, cause });
        return allocator.dupe(u8, what);
    }
};

/// A response from upstream, its body still to be read. `deinit` it once done, which puts the connection back in the
/// pool when its body was read to the end.
pub const Response = struct {
    status: u16,
    /// Allocated in the `arena` given to `send`.
    headers: Headers,
    /// Fails with `error.ReadFailed` when the upstream goes away or stops sending for `between_bytes`, see `bodyError`.
    body: *Io.Reader,
    conn: *Conn,
    keep_alive: bool,

    /// Why reading `body` failed.
    pub fn bodyError(self: *const Response) ?anyerror {
        if (self.conn.tcp_reader.err) |err| return if (err == error.Timeout) error.BodyTimeout else err;
        if (self.conn.http.body_err) |err| return err;
        if (self.conn.tls_conn != null) if (self.conn.tls_reader.err) |err| return err;
        return null;
    }

    pub fn deinit(self: *Response) void {
        const conn = self.conn;
        const reusable = self.keep_alive and conn.http.state == .ready and self.bodyError() == null;
        conn.upstream.done(conn, reusable);
    }
};

/// Sends requests on, trusting Mozilla's roots (plus any given to `init`). Safe to use from many threads at once.
pub const Upstream = struct {
    gpa: Allocator,
    io: Io,
    roots: std.crypto.Certificate.Bundle,
    mutex: Io.Mutex = .init,
    /// Idle connections, least recently used first.
    idle: std.ArrayList(*Conn) = .empty,

    /// Also trusts the PEM certificates in `extra_roots`, eg: a test server's. Free it with `deinit`.
    pub fn init(gpa: Allocator, io: Io, extra_roots: []const []const u8) !*Upstream {
        var pem: std.ArrayList(u8) = .empty;
        defer pem.deinit(gpa);
        try pem.appendSlice(gpa, mozilla_roots.contents);
        for (extra_roots) |extra| {
            try pem.append(gpa, '\n');
            try pem.appendSlice(gpa, extra);
        }
        var roots = try tls.config.cert.fromSlice(gpa, io, pem.items);
        errdefer roots.deinit(gpa);
        const self = try gpa.create(Upstream);
        self.* = .{ .gpa = gpa, .io = io, .roots = roots };
        return self;
    }

    /// Closes every idle connection. Asserts no response is still being read.
    pub fn deinit(self: *Upstream) void {
        for (self.idle.items) |conn| conn.destroy();
        self.idle.deinit(self.gpa);
        self.roots.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    /// Sends `request` to `target`, connecting to `ip`, on a connection that's reused when there's one. The response's
    /// head is allocated with `arena`. On failure `failure`, when given, says why.
    pub fn send(self: *Upstream, arena: Allocator, target: Target, ip: Ip, request: Request, timeouts: Timeouts, failure: ?*Failure) SendError!Response {
        var fail: Failure = .{};
        defer if (failure) |f| {
            f.* = fail;
        };
        const replayable = request.body != .reader;
        while (true) {
            const conn, const reused = if (self.checkout(target, ip)) |conn| .{ conn, true } else .{ try self.connect(target, ip, timeouts, &fail), false };
            if (conn.exchange(arena, request, timeouts, &fail)) |response| {
                return response;
            } else |err| {
                conn.destroy();
                // A reused connection may have been closed by the server while it sat idle, before it got the request,
                // so it's safe to send it again. Each attempt takes another connection out of the pool, until a new one
                // is made.
                if (err == error.StaleConnection and reused and replayable) continue;
                return switch (err) {
                    error.StaleConnection => error.HttpFailed,
                    else => |e| e,
                };
            }
        }
    }

    fn connect(self: *Upstream, target: Target, ip: Ip, timeouts: Timeouts, fail: *Failure) SendError!*Conn {
        const stream = connectTimeout(self.io, ip.toAddress(target.port), timeouts.connect) catch |err| {
            fail.cause = err;
            return switch (err) {
                error.Canceled => error.Canceled,
                error.Timeout => error.ConnectTimeout,
                else => error.ConnectFailed,
            };
        };
        errdefer stream.close(self.io);
        const conn = try self.gpa.create(Conn);
        errdefer self.gpa.destroy(conn);
        // SAFETY: the readers & writers point into `conn`, so are set once it has its address, just below. `http` is
        // set by every `exchange` & the TLS ones only for HTTPS.
        conn.* = .{ .upstream = self, .target = target, .host = undefined, .ip = ip, .stream = stream, .tcp_reader = undefined, .tcp_writer = undefined, .tls_conn = null, .tls_reader = undefined, .tls_writer = undefined, .http = undefined, .buffers = undefined };
        conn.host = try self.gpa.dupe(u8, target.host);
        conn.target.host = conn.host;
        errdefer self.gpa.free(conn.host);
        conn.tcp_reader = .init(self.io, stream, &conn.buffers.in);
        conn.tcp_writer = stream.writer(self.io, &conn.buffers.out);
        if (target.scheme == .https) {
            conn.tcp_reader.timeout = timeouts.connect;
            const rng_source: std.Random.IoSource = .{ .io = self.io };
            conn.tls_conn = tls.client(&conn.tcp_reader.interface, &conn.tcp_writer.interface, .{
                .rng = rng_source.interface(),
                .now = std.Io.Clock.real.now(self.io),
                .host = target.host,
                .root_ca = self.roots,
                .alpn_protocols = &.{"http/1.1"},
            }) catch |err| {
                if (conn.tcp_reader.err) |read_err| {
                    fail.cause = read_err;
                    if (read_err == error.Timeout) return error.ConnectTimeout;
                    if (read_err == error.Canceled) return error.Canceled;
                } else fail.cause = err;
                return error.TlsFailed;
            };
            conn.tls_reader = conn.tls_conn.?.reader(&conn.buffers.plain_in);
            conn.tls_writer = conn.tls_conn.?.writer(&conn.buffers.plain_out);
        }
        return conn;
    }

    /// An idle connection to `target` at `ip`, if there's one.
    fn checkout(self: *Upstream, target: Target, ip: Ip) ?*Conn {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.prune();
        var i = self.idle.items.len;
        while (i > 0) {
            i -= 1;
            const conn = self.idle.items[i];
            if (conn.target.eql(target) and conn.ip.eql(ip)) return self.idle.orderedRemove(i);
        }
        return null;
    }

    /// A connection is done with its request.
    fn done(self: *Upstream, conn: *Conn, reusable: bool) void {
        if (!reusable) return conn.destroy();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.prune();
        var same: usize = 0;
        for (self.idle.items) |other| {
            if (other.target.eql(conn.target) and other.ip.eql(conn.ip)) same += 1;
        }
        if (same >= max_idle) return conn.destroy();
        conn.since = Io.Clock.awake.now(self.io);
        self.idle.append(self.gpa, conn) catch conn.destroy();
    }

    /// Closes connections that have been idle too long.
    fn prune(self: *Upstream) void {
        const now = Io.Clock.awake.now(self.io);
        var i: usize = 0;
        while (i < self.idle.items.len) {
            const conn = self.idle.items[i];
            if (conn.since.durationTo(now).nanoseconds >= idle_timeout.nanoseconds) {
                _ = self.idle.orderedRemove(i);
                conn.destroy();
            } else i += 1;
        }
    }
};

/// Connects to `address`, failing with `error.Timeout` after `timeout`.
fn connectTimeout(io: Io, address: net.IpAddress, timeout: Io.Duration) (net.IpAddress.ConnectError || error{Timeout})!net.Stream {
    // `std.Io.Threaded` can't connect with a timeout yet, so the connect races a sleep.
    const Raced = union(enum) {
        connected: net.IpAddress.ConnectError!net.Stream,
        slept: Io.Cancelable!void,
    };
    var buffer: [2]Raced = undefined;
    var select: Io.Select(Raced) = .init(io, &buffer);
    select.concurrent(.connected, net.IpAddress.connect, .{ &address, io, .{ .mode = .stream } }) catch
        return address.connect(io, .{ .mode = .stream });
    select.concurrent(.slept, Io.sleep, .{ io, timeout, .awake }) catch {
        const first = try select.await();
        return first.connected;
    };
    const first = select.await() catch |err| {
        while (select.cancel()) |rest| closeRaced(io, rest);
        return err;
    };
    while (select.cancel()) |rest| closeRaced(io, rest);
    return switch (first) {
        .connected => |connected| connected,
        .slept => error.Timeout,
    };
}

fn closeRaced(io: Io, raced: anytype) void {
    switch (raced) {
        .connected => |connected| if (connected) |stream| stream.close(io) else |_| {},
        .slept => {},
    }
}

/// A connection to an upstream, & the buffers its readers & writers use.
pub const Conn = struct {
    upstream: *Upstream,
    target: Target,
    /// Owns `target.host`.
    host: []u8,
    ip: Ip,
    stream: net.Stream,
    since: Io.Timestamp = .zero,
    tcp_reader: TimedReader,
    tcp_writer: net.Stream.Writer,
    tls_conn: ?tls.Connection,
    tls_reader: tls.Connection.Reader,
    tls_writer: tls.Connection.Writer,
    http: std.http.Reader,
    buffers: struct {
        in: [tls.input_buffer_len]u8,
        out: [tls.output_buffer_len]u8,
        plain_in: [max_head_len]u8,
        plain_out: [4096]u8,
        transfer: [16 * 1024]u8,
    },

    fn reader(self: *Conn) *Io.Reader {
        return if (self.tls_conn != null) &self.tls_reader.interface else &self.tcp_reader.interface;
    }

    fn writer(self: *Conn) *Io.Writer {
        return if (self.tls_conn != null) &self.tls_writer.interface else &self.tcp_writer.interface;
    }

    fn destroy(self: *Conn) void {
        const upstream = self.upstream;
        self.stream.close(upstream.io);
        upstream.gpa.free(self.host);
        upstream.gpa.destroy(self);
    }

    /// Sends `request` & reads the head of its response.
    fn exchange(self: *Conn, arena: Allocator, request: Request, timeouts: Timeouts, fail: *Failure) (SendError || error{StaleConnection})!Response {
        self.tcp_reader.err = null;
        self.tcp_reader.timeout = timeouts.first_byte;
        self.writeRequest(request) catch |err| {
            const cause: anyerror = if (self.tcp_writer.err) |write_err| write_err else err;
            fail.cause = cause;
            if (cause == error.Canceled) return error.Canceled;
            if (cause == error.OutOfMemory) return error.OutOfMemory;
            return error.StaleConnection;
        };

        const in = self.reader();
        // SAFETY: `interface` is set by `bodyReader`, before it's used.
        self.http = .{ .in = in, .interface = undefined, .state = .ready, .max_head_len = in.buffer.len, .side = .response };
        var head: std.http.Client.Response.Head = while (true) {
            const bytes = self.http.receiveHead() catch |err| return self.readFailed(err, fail);
            const head = std.http.Client.Response.Head.parse(bytes) catch |err| {
                fail.cause = err;
                return error.HttpFailed;
            };
            // Interim responses (eg: 103 Early Hints) are skipped, a proxy can't pass them on through std.http.
            const status = @backingInt(head.status);
            if (status >= 100 and status < 200 and status != 101) {
                self.http.state = .ready;
                continue;
            }
            break head;
        };
        const status: u16 = @backingInt(head.status);
        if (status == 101) {
            fail.cause = error.UnexpectedUpgrade;
            return error.HttpFailed;
        }
        const response_headers = try Headers.fromHead(arena, head.bytes);
        self.tcp_reader.timeout = timeouts.between_bytes;
        const no_body = request.method == .HEAD or status == 204 or status == 304;
        const body = if (no_body) blk: {
            self.http.state = .ready;
            break :blk Io.Reader.ending;
        } else self.http.bodyReader(&self.buffers.transfer, head.transfer_encoding, head.content_length);
        head.keep_alive = head.keep_alive and head.version == .@"HTTP/1.1";
        return .{ .status = status, .headers = response_headers, .body = body, .conn = self, .keep_alive = head.keep_alive };
    }

    fn readFailed(self: *Conn, err: std.http.Reader.HeadError, fail: *Failure) (SendError || error{StaleConnection}) {
        const cause = self.tcp_reader.err orelse if (self.tls_conn != null) self.tls_reader.err orelse err else err;
        fail.cause = cause;
        if (cause == error.Canceled) return error.Canceled;
        if (cause == error.Timeout) return error.ResponseTimeout;
        return switch (err) {
            // Nothing came back at all, the server may have closed the connection before it got the request.
            error.HttpConnectionClosing => error.StaleConnection,
            error.ReadFailed => if (cause == error.ConnectionResetByPeer) error.StaleConnection else error.HttpFailed,
            else => error.HttpFailed,
        };
    }

    fn writeRequest(self: *Conn, request: Request) !void {
        const w = self.writer();
        try w.print("{t} {s} HTTP/1.1\r\n", .{ request.method, request.path });
        for (request.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "content-length") or std.ascii.eqlIgnoreCase(header.name, "transfer-encoding")) continue;
            try w.print("{s}: {s}\r\n", .{ header.name, header.value });
        }
        switch (request.body) {
            .none => {
                if (request.method.requestHasBody()) try w.writeAll("content-length: 0\r\n");
                try w.writeAll("\r\n");
            },
            .bytes => |bytes| {
                try w.print("content-length: {d}\r\n\r\n", .{bytes.len});
                try w.writeAll(bytes);
            },
            .reader => |body| if (body.length) |length| {
                try w.print("content-length: {d}\r\n\r\n", .{length});
                try body.reader.streamExact64(w, length);
            } else {
                try w.writeAll("transfer-encoding: chunked\r\n\r\n");
                while (true) {
                    const chunk = body.reader.peekGreedy(1) catch |err| switch (err) {
                        error.EndOfStream => break,
                        else => |e| return e,
                    };
                    try w.print("{x}\r\n", .{chunk.len});
                    try w.writeAll(chunk);
                    try w.writeAll("\r\n");
                    body.reader.toss(chunk.len);
                }
                try w.writeAll("0\r\n\r\n");
            },
        }
        try w.flush();
        if (self.tls_conn != null) try self.tcp_writer.interface.flush();
    }
};

/// Reads a socket, failing with `error.Timeout` (in `err`) when a read takes longer than `timeout`.
const TimedReader = struct {
    io: Io,
    stream: net.Stream,
    timeout: ?Io.Duration = null,
    err: ?anyerror = null,
    interface: Io.Reader,

    fn init(io: Io, stream: net.Stream, buffer: []u8) TimedReader {
        return .{
            .io = io,
            .stream = stream,
            .interface = .{ .vtable = &.{ .stream = streamImpl }, .buffer = buffer, .seek = 0, .end = 0 },
        };
    }

    fn streamImpl(r: *Io.Reader, w: *Io.Writer, limit: Io.Limit) Io.Reader.StreamError!usize {
        const self: *TimedReader = @alignCast(@fieldParentPtr("interface", r));
        const dest = limit.slice(try w.writableSliceGreedy(1));
        var data: [1][]u8 = .{dest};
        const timeout: Io.Timeout = if (self.timeout) |d| .{ .duration = .{ .raw = d, .clock = .awake } } else .none;
        const operation: Io.Operation = .{ .net_read = .{ .socket_handle = self.stream.socket.handle, .data = &data } };
        const result = self.io.operateTimeout(operation, timeout) catch |err| switch (err) {
            // Without concurrency there are no timeouts, rather than no reads.
            error.ConcurrencyUnavailable => self.io.operate(operation) catch |cancel| {
                self.err = cancel;
                return error.ReadFailed;
            },
            else => {
                self.err = err;
                return error.ReadFailed;
            },
        };
        const read = result.net_read catch |err| {
            self.err = err;
            return error.ReadFailed;
        };
        if (read.data_len == 0) return error.EndOfStream;
        w.advance(read.data_len);
        return read.data_len;
    }
};

const testing = std.testing;
const CertAuthority = @import("cert_authority.zig").CertAuthority;

test "targets come from absolute urls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const target = (try Target.fromUrl(a, "https://Example.COM/a?b")).?;
    try testing.expect(target.eql(.{ .scheme = .https, .host = "example.com", .port = 443 }));
    try testing.expectEqualStrings("example.com", try target.authority(a));
    try testing.expectEqualStrings("https://example.com/a?b", try target.url(a, "/a?b"));

    const ipv6 = (try Target.fromUrl(a, "http://[::1]:8080/")).?;
    try testing.expectEqualStrings("::1", ipv6.host);
    try testing.expectEqualStrings("[::1]:8080", try ipv6.authority(a));

    try testing.expectEqual(@as(?Target, null), try Target.fromUrl(a, "ftp://example.com/"));
    try testing.expectEqual(@as(?Target, null), try Target.fromUrl(a, "/relative"));
}

/// A plain HTTP server for tests: `/slow` waits 300ms before answering, `/chunked` answers in chunks, anything else
/// echoes the request's body. Counts the connections it accepts.
const TestServer = struct {
    server: net.Server,
    group: Io.Group = .init,
    connections: std.atomic.Value(u32) = .init(0),

    fn start(self: *TestServer, io: Io) !void {
        var address: net.IpAddress = try .parse("127.0.0.1", 0);
        self.* = .{ .server = try address.listen(io, .{ .reuse_address = true }) };
        try self.group.concurrent(io, acceptLoop, .{ self, io });
    }

    fn stop(self: *TestServer, io: Io) void {
        self.group.cancel(io);
        self.server.deinit(io);
    }

    fn port(self: *TestServer) u16 {
        return self.server.socket.address.getPort();
    }

    fn acceptLoop(self: *TestServer, io: Io) Io.Cancelable!void {
        while (true) {
            const stream = self.server.accept(io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            _ = self.connections.fetchAdd(1, .seq_cst);
            self.group.concurrent(io, serve, .{ stream, io }) catch stream.close(io);
        }
    }

    fn serve(stream: net.Stream, io: Io) Io.Cancelable!void {
        defer stream.close(io);
        var in_buf: [4096]u8 = undefined;
        var out_buf: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buf);
        var writer = stream.writer(io, &out_buf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        while (true) {
            var request = server.receiveHead() catch return;
            const target = request.head.target;
            if (std.mem.eql(u8, target, "/slow")) try io.sleep(.fromMilliseconds(300), .awake);
            if (std.mem.eql(u8, target, "/chunked")) {
                var buf: [64]u8 = undefined;
                var body = request.respondStreaming(&buf, .{}) catch return;
                body.writer.writeAll("one,") catch return;
                body.flush() catch return;
                body.writer.writeAll("two") catch return;
                body.end() catch return;
                continue;
            }
            var body_buf: [1024]u8 = undefined;
            const body_reader = request.readerExpectContinue(&body_buf) catch return;
            var echo: [1024]u8 = undefined;
            const n = body_reader.readSliceShort(&echo) catch return;
            request.respond(echo[0..n], .{ .extra_headers = &.{.{ .name = "x-path", .value = "echo" }} }) catch return;
        }
    }
};

fn readAll(arena: Allocator, response: *Response) ![]const u8 {
    return response.body.allocRemaining(arena, .unlimited);
}

test "connections are reused & requests are sent as asked" {
    const io = testing.io;
    var server: TestServer = undefined;
    try server.start(io);
    defer server.stop(io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *Upstream = try .init(testing.allocator, io, &.{});
    defer upstream.deinit();
    const target: Target = .{ .scheme = .http, .host = "localhost", .port = server.port() };
    const ip = Ip.parse("127.0.0.1").?;
    const host = try target.authority(a);

    for (0..3) |_| {
        var response = try upstream.send(a, target, ip, .{ .method = .POST, .path = "/", .headers = &.{.{ .name = "host", .value = host }}, .body = .{ .bytes = "hello" } }, .{}, null);
        defer response.deinit();
        try testing.expectEqual(@as(u16, 200), response.status);
        try testing.expectEqualStrings("echo", response.headers.get("x-path").?);
        try testing.expectEqualStrings("hello", try readAll(a, &response));
    }
    var chunked = try upstream.send(a, target, ip, .{ .method = .GET, .path = "/chunked", .headers = &.{.{ .name = "host", .value = host }} }, .{}, null);
    try testing.expectEqualStrings("one,two", try readAll(a, &chunked));
    chunked.deinit();
    try testing.expectEqual(@as(u32, 1), server.connections.load(.seq_cst));

    // A streamed body of unknown length is sent chunked.
    var source: Io.Reader = .fixed("streamed");
    var streamed = try upstream.send(a, target, ip, .{ .method = .PUT, .path = "/", .headers = &.{.{ .name = "host", .value = host }}, .body = .{ .reader = .{ .reader = &source, .length = null } } }, .{}, null);
    defer streamed.deinit();
    try testing.expectEqualStrings("streamed", try readAll(a, &streamed));
}

test "slow & unreachable upstreams fail" {
    const io = testing.io;
    var server: TestServer = undefined;
    try server.start(io);
    defer server.stop(io);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const upstream: *Upstream = try .init(testing.allocator, io, &.{});
    defer upstream.deinit();
    const target: Target = .{ .scheme = .http, .host = "localhost", .port = server.port() };
    const ip = Ip.parse("127.0.0.1").?;
    const request: Request = .{ .method = .GET, .path = "/slow", .headers = &.{.{ .name = "host", .value = "localhost" }} };

    var failure: Failure = .{};
    try testing.expectError(error.ResponseTimeout, upstream.send(a, target, ip, request, .{ .first_byte = .fromMilliseconds(50) }, &failure));
    try testing.expectEqualStrings("timed out waiting for the response: Timeout", try failure.describe(a, error.ResponseTimeout));

    // Nothing listens on the port the server had before it.
    var closed: net.IpAddress = try .parse("127.0.0.1", 0);
    var listener = try closed.listen(io, .{});
    const free_port = listener.socket.address.getPort();
    listener.deinit(io);
    try testing.expectError(error.ConnectFailed, upstream.send(a, .{ .scheme = .http, .host = "localhost", .port = free_port }, ip, request, .{}, &failure));
}

/// Serves one HTTPS request with `leaf`, answering `secure`.
fn serveTlsOnce(server: *net.Server, io: Io, leaf: *CertAuthority.Leaf) Io.Cancelable!void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var in_buf: [tls.input_buffer_len]u8 = undefined;
    var out_buf: [tls.output_buffer_len]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    var writer = stream.writer(io, &out_buf);
    const rng_source: std.Random.IoSource = .{ .io = io };
    var conn = tls.server(&reader.interface, &writer.interface, .{
        .rng = rng_source.interface(),
        .auth = &leaf.identity,
        .now = std.Io.Clock.real.now(io),
    }) catch return;
    var plain_in: [4096]u8 = undefined;
    var plain_out: [4096]u8 = undefined;
    var tls_reader = conn.reader(&plain_in);
    var tls_writer = conn.writer(&plain_out);
    var http: std.http.Server = .init(&tls_reader.interface, &tls_writer.interface);
    var request = http.receiveHead() catch return;
    request.respond("secure", .{ .keep_alive = false }) catch return;
}

test "https upstreams must present a trusted certificate" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ca: *CertAuthority = try .init(testing.allocator, io);
    defer ca.deinit();
    const leaf = try ca.acquire("localhost");
    defer ca.release(leaf);
    var address: net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const target: Target = .{ .scheme = .https, .host = "localhost", .port = server.socket.address.getPort() };
    const request: Request = .{ .method = .GET, .path = "/", .headers = &.{.{ .name = "host", .value = "localhost" }} };

    const untrusting: *Upstream = try .init(testing.allocator, io, &.{});
    defer untrusting.deinit();
    try testing.expect(untrusting.roots.map.count() > 100);
    var rejected = try io.concurrent(serveTlsOnce, .{ &server, io, leaf });
    var failure: Failure = .{};
    try testing.expectError(error.TlsFailed, untrusting.send(arena.allocator(), target, Ip.parse("127.0.0.1").?, request, .{}, &failure));
    try testing.expectEqualStrings("the TLS handshake failed: CertificateIssuerNotFound", try failure.describe(arena.allocator(), error.TlsFailed));
    rejected.cancel(io) catch {};

    const trusting: *Upstream = try .init(testing.allocator, io, &.{ca.certPem()});
    defer trusting.deinit();
    var accepted = try io.concurrent(serveTlsOnce, .{ &server, io, leaf });
    defer accepted.cancel(io) catch {};
    var response = try trusting.send(arena.allocator(), target, Ip.parse("127.0.0.1").?, request, .{}, null);
    defer response.deinit();
    try testing.expectEqualStrings("secure", try readAll(arena.allocator(), &response));
}
