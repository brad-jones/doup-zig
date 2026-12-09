//! What the integration tests run against & talk through the proxy with: an upstream that echoes what it got, & a
//! client that speaks HTTP/1.1 through `HTTP_PROXY` & `CONNECT` tunnels.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const Allocator = std.mem.Allocator;
const tls = @import("tls");
const doup_proxy = @import("doup_proxy");
const Headers = doup_proxy.headers.Headers;

/// An upstream that echoes the `Authorization` it got in a header & its body, & counts its requests & connections.
///
/// - `/cached` is cacheable.
/// - `/revalidate` is always stale, & its `304` doesn't repeat `Last-Modified`, so the cached response can't be reused.
pub const Echo = struct {
    io: Io,
    server: net.Server,
    group: Io.Group = .init,
    /// Serves HTTPS (TLS 1.3, `http/1.1`) with this when set.
    identity: ?*tls.config.CertKeyPair,
    hits: std.atomic.Value(u32) = .init(0),
    connections: std.atomic.Value(u32) = .init(0),

    /// Listens on 127.0.0.1, `identity` makes it HTTPS. Stop it with `stop`.
    pub fn start(gpa: Allocator, io: Io, identity: ?*tls.config.CertKeyPair) !*Echo {
        var address: net.IpAddress = try .parse("127.0.0.1", 0);
        const self = try gpa.create(Echo);
        errdefer gpa.destroy(self);
        self.* = .{ .io = io, .server = try address.listen(io, .{ .reuse_address = true }), .identity = identity };
        try self.group.concurrent(io, acceptLoop, .{self});
        return self;
    }

    pub fn stop(self: *Echo, gpa: Allocator) void {
        self.group.cancel(self.io);
        self.server.deinit(self.io);
        gpa.destroy(self);
    }

    pub fn port(self: *Echo) u16 {
        return self.server.socket.address.getPort();
    }

    pub fn hitCount(self: *Echo) u32 {
        return self.hits.load(.seq_cst);
    }

    pub fn connectionCount(self: *Echo) u32 {
        return self.connections.load(.seq_cst);
    }

    fn acceptLoop(self: *Echo) Io.Cancelable!void {
        while (true) {
            const stream = self.server.accept(self.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => continue,
            };
            _ = self.connections.fetchAdd(1, .seq_cst);
            self.group.concurrent(self.io, serve, .{ self, stream }) catch stream.close(self.io);
        }
    }

    fn serve(self: *Echo, stream: net.Stream) Io.Cancelable!void {
        defer stream.close(self.io);
        var in_buf: [tls.input_buffer_len]u8 = undefined;
        var out_buf: [tls.output_buffer_len]u8 = undefined;
        var reader = stream.reader(self.io, &in_buf);
        var writer = stream.writer(self.io, &out_buf);
        var plain_in: [16 * 1024]u8 = undefined;
        var plain_out: [16 * 1024]u8 = undefined;
        // SAFETY: the TLS ones are only set & used when serving HTTPS.
        var conn: tls.Connection = undefined;
        // SAFETY: as above.
        var tls_reader: tls.Connection.Reader = undefined;
        // SAFETY: as above.
        var tls_writer: tls.Connection.Writer = undefined;
        var in: *Io.Reader = &reader.interface;
        var out: *Io.Writer = &writer.interface;
        if (self.identity) |identity| {
            const rng_source: std.Random.IoSource = .{ .io = self.io };
            conn = tls.server(in, out, .{
                .rng = rng_source.interface(),
                .auth = identity,
                .alpn_protocols = &.{"http/1.1"},
                .now = Io.Clock.real.now(self.io),
            }) catch return;
            tls_reader = conn.reader(&plain_in);
            tls_writer = conn.writer(&plain_out);
            in = &tls_reader.interface;
            out = &tls_writer.interface;
        }
        var http: std.http.Server = .init(in, out);
        while (true) {
            var request = http.receiveHead() catch return;
            self.answer(&request) catch return;
        }
    }

    fn answer(self: *Echo, request: *std.http.Server.Request) !void {
        _ = self.hits.fetchAdd(1, .seq_cst);
        var auth_buf: [256]u8 = undefined;
        var host_buf: [256]u8 = undefined;
        var auth: []const u8 = "";
        var host: []const u8 = "";
        var conditional = false;
        var it = request.iterateHeaders();
        while (it.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "authorization")) auth = try std.fmt.bufPrint(&auth_buf, "{s}", .{header.value});
            if (std.ascii.eqlIgnoreCase(header.name, "host")) host = try std.fmt.bufPrint(&host_buf, "{s}", .{header.value});
            if (std.ascii.eqlIgnoreCase(header.name, "if-modified-since")) conditional = true;
        }
        var body_buf: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "auth={s};host={s}", .{ auth, host });
        const target = request.head.target;
        if (std.mem.eql(u8, target, "/revalidate")) {
            if (conditional) return request.respond("", .{ .status = .not_modified });
            return request.respond(body, .{ .extra_headers = &.{
                .{ .name = "x-echo", .value = auth },
                .{ .name = "cache-control", .value = "public, no-cache" },
                .{ .name = "last-modified", .value = "Mon, 01 Jan 2024 00:00:00 GMT" },
            } });
        }
        if (std.mem.eql(u8, target, "/cached")) {
            return request.respond(body, .{ .extra_headers = &.{
                .{ .name = "x-echo", .value = auth },
                .{ .name = "cache-control", .value = "public, max-age=60" },
            } });
        }
        return request.respond(body, .{ .extra_headers = &.{.{ .name = "x-echo", .value = auth }} });
    }
};

/// A response the client read, allocated in its arena.
pub const Response = struct {
    status: u16,
    headers: Headers,
    body: []const u8,
};

/// A connection to the proxy, plain or (once `tunnel` has been called) TLS within a `CONNECT` tunnel.
pub const Client = struct {
    io: Io,
    arena: Allocator,
    stream: net.Stream,
    reader: net.Stream.Reader,
    writer: net.Stream.Writer,
    conn: ?tls.Connection = null,
    tls_reader: tls.Connection.Reader,
    tls_writer: tls.Connection.Writer,
    buffers: struct {
        in: [tls.input_buffer_len]u8,
        out: [tls.output_buffer_len]u8,
        plain_in: [16 * 1024]u8,
        plain_out: [16 * 1024]u8,
    },

    /// Connects to the proxy at `address`. Everything is allocated in `arena`, close it with `close`.
    pub fn open(io: Io, arena: Allocator, address: net.IpAddress) !*Client {
        const stream = try address.connect(io, .{ .mode = .stream });
        const self = try arena.create(Client);
        // SAFETY: the readers & writers point into `self`, so are set once it has its address: the plain ones just
        // below & the TLS ones by `tunnel`.
        self.* = .{ .io = io, .arena = arena, .stream = stream, .reader = undefined, .writer = undefined, .tls_reader = undefined, .tls_writer = undefined, .buffers = undefined };
        self.reader = stream.reader(io, &self.buffers.in);
        self.writer = stream.writer(io, &self.buffers.out);
        return self;
    }

    pub fn close(self: *Client) void {
        self.stream.close(self.io);
    }

    fn in(self: *Client) *Io.Reader {
        return if (self.conn != null) &self.tls_reader.interface else &self.reader.interface;
    }

    fn out(self: *Client) *Io.Writer {
        return if (self.conn != null) &self.tls_writer.interface else &self.writer.interface;
    }

    /// Sends a request & reads its response.
    pub fn request(self: *Client, method: []const u8, target: []const u8, headers: []const std.http.Header) !Response {
        const w = self.out();
        try w.print("{s} {s} HTTP/1.1\r\n", .{ method, target });
        for (headers) |header| try w.print("{s}: {s}\r\n", .{ header.name, header.value });
        try w.writeAll("\r\n");
        try w.flush();
        if (self.conn != null) try self.writer.interface.flush();
        return self.readResponse(!std.mem.eql(u8, method, "CONNECT") and !std.mem.eql(u8, method, "HEAD"));
    }

    fn readResponse(self: *Client, has_body: bool) !Response {
        const r = self.in();
        // SAFETY: `interface` is set by `bodyReader`, before it's used.
        var http: std.http.Reader = .{ .in = r, .interface = undefined, .state = .ready, .max_head_len = r.buffer.len, .side = .response };
        const head = try std.http.Client.Response.Head.parse(try http.receiveHead());
        const status: u16 = @backingInt(head.status);
        const headers: Headers = try .fromHead(self.arena, head.bytes);
        // A tunnel's 200 has no body, whatever follows is the tunnel's.
        if (!has_body or status == 304 or status == 204) return .{ .status = status, .headers = headers, .body = "" };
        const transfer = try self.arena.alloc(u8, 16 * 1024);
        const body = http.bodyReader(transfer, head.transfer_encoding, head.content_length);
        return .{ .status = status, .headers = headers, .body = try body.allocRemaining(self.arena, .unlimited) };
    }

    /// Opens a `CONNECT` tunnel to `authority`, returning the proxy's answer.
    pub fn connect(self: *Client, authority: []const u8) !Response {
        return self.request("CONNECT", authority, &.{.{ .name = "host", .value = authority }});
    }

    /// Completes a TLS handshake within the tunnel, trusting `ca_pem` & offering `alpn`. Returns the protocol agreed.
    pub fn tunnel(self: *Client, host: []const u8, ca_pem: []const u8, alpn: []const []const u8) !?[]const u8 {
        const roots = try tls.config.cert.fromSlice(self.arena, self.io, ca_pem);
        const rng_source: std.Random.IoSource = .{ .io = self.io };
        self.conn = try tls.client(&self.reader.interface, &self.writer.interface, .{
            .rng = rng_source.interface(),
            .now = Io.Clock.real.now(self.io),
            .host = host,
            .root_ca = roots,
            .alpn_protocols = alpn,
        });
        self.tls_reader = self.conn.?.reader(&self.buffers.plain_in);
        self.tls_writer = self.conn.?.writer(&self.buffers.plain_out);
        return self.conn.?.alpn_protocol;
    }
};
