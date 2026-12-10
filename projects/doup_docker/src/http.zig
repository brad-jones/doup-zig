//! Just enough HTTP/1.1 for the Docker Engine API: requests with an optional JSON body, responses read with
//! `std.http.Reader` (Content-Length, chunked, or until the daemon closes), & hijacking a connection for `attach`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Request = struct {
    method: std.http.Method,
    /// The request target, with the API version prefix & any query, eg: `/v1.44/containers/create?name=x`.
    target: []const u8,
    /// Sent as `application/json`.
    body: ?[]const u8 = null,
    /// Asks the daemon to hand over the raw connection once it answers, as `attach` needs.
    upgrade: bool = false,
};

/// Writes `request` to `out` & flushes it. Every request asks for the connection to be closed afterwards, so a
/// response without a length ends with the connection.
pub fn writeRequest(out: *Io.Writer, request: Request) Io.Writer.Error!void {
    try out.print("{s} {s} HTTP/1.1\r\nHost: docker\r\nUser-Agent: doup\r\n", .{ @tagName(request.method), request.target });
    if (request.upgrade) {
        try out.writeAll("Connection: Upgrade\r\nUpgrade: tcp\r\n");
    } else {
        try out.writeAll("Connection: close\r\n");
    }
    if (request.body) |body| {
        try out.print("Content-Type: application/json\r\nContent-Length: {d}\r\n\r\n", .{body.len});
        try out.writeAll(body);
    } else {
        try out.writeAll("\r\n");
    }
    try out.flush();
}

pub const ReceiveError = error{ ReadFailed, Protocol };

/// A response being read. It must not move once `receive`d, as `body` may point into it.
pub const Response = struct {
    status: u16,
    /// The daemon's `Api-Version` header, eg: `1.47`, empty when it sent none.
    api_version: []const u8,
    /// Every byte of the body, decoded from chunked when it was.
    body: *Io.Reader,

    http: std.http.Reader,
    /// The body of a response that has none. Not `Io.Reader.ending`, which is constant, as reading moves a reader.
    empty: Io.Reader,
    transfer_buffer: [4 * 1024]u8,
    api_version_buffer: [16]u8,

    /// Reads the head of the response from `in`.
    pub fn receive(self: *Response, in: *Io.Reader) ReceiveError!void {
        // SAFETY: filled in below, before anything reads them.
        self.* = .{
            .status = undefined,
            .api_version = "",
            .body = undefined,
            .http = .{ .in = in, .interface = undefined, .state = .ready, .max_head_len = 64 * 1024, .side = .response },
            .empty = .fixed(&.{}),
            .transfer_buffer = undefined,
            .api_version_buffer = undefined,
        };
        const bytes = self.http.receiveHead() catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
            else => return error.Protocol,
        };
        const head = std.http.Client.Response.Head.parse(bytes) catch return error.Protocol;
        self.status = @backingInt(head.status);
        var headers = head.iterateHeaders();
        while (headers.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "api-version") and header.value.len <= self.api_version_buffer.len) {
                @memcpy(self.api_version_buffer[0..header.value.len], header.value);
                self.api_version = self.api_version_buffer[0..header.value.len];
            }
        }
        self.body = switch (self.status) {
            204, 304 => &self.empty,
            else => self.http.bodyReader(&self.transfer_buffer, head.transfer_encoding, head.content_length),
        };
    }

    pub fn isSuccess(self: *const Response) bool {
        return self.status >= 200 and self.status < 300 or self.status == 101;
    }

    /// The whole body, up to `limit` bytes.
    pub fn readAll(self: *Response, gpa: Allocator, limit: Io.Limit) error{ ReadFailed, OutOfMemory, StreamTooLong }![]u8 {
        return self.body.allocRemaining(gpa, limit);
    }

    /// Reads & drops the rest of the body.
    pub fn discard(self: *Response) error{ReadFailed}!void {
        _ = self.body.discardRemaining() catch |err| switch (err) {
            error.ReadFailed => return error.ReadFailed,
        };
    }
};

/// The `message` of the JSON body of an unsuccessful response, eg: `{"message":"No such container: x"}`, or the whole
/// body when it isn't that. Allocated with `arena`.
pub fn errorMessage(arena: Allocator, body: []const u8) []const u8 {
    const Body = struct { message: []const u8 = "" };
    const parsed = std.json.parseFromSliceLeaky(Body, arena, body, .{ .ignore_unknown_fields = true }) catch
        return std.mem.trim(u8, body, " \r\n");
    return if (parsed.message.len > 0) parsed.message else std.mem.trim(u8, body, " \r\n");
}

/// Appends `value` percent-encoded for a query string to `out`.
pub fn appendQueryValue(out: *std.ArrayList(u8), gpa: Allocator, value: []const u8) Allocator.Error!void {
    for (value) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~') {
            try out.append(gpa, c);
        } else {
            try out.print(gpa, "%{X:0>2}", .{c});
        }
    }
}

const testing = std.testing;

test "requests carry their body as JSON & close the connection" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeRequest(&out.writer, .{ .method = .POST, .target = "/v1.44/networks/create", .body = "{\"Name\":\"x\"}" });
    try testing.expectEqualStrings(
        "POST /v1.44/networks/create HTTP/1.1\r\nHost: docker\r\nUser-Agent: doup\r\nConnection: close\r\n" ++
            "Content-Type: application/json\r\nContent-Length: 12\r\n\r\n{\"Name\":\"x\"}",
        out.written(),
    );

    out.clearRetainingCapacity();
    try writeRequest(&out.writer, .{ .method = .POST, .target = "/v1.44/containers/x/attach?stream=1", .upgrade = true });
    try testing.expect(std.mem.indexOf(u8, out.written(), "Connection: Upgrade\r\nUpgrade: tcp\r\n\r\n") != null);
}

test "responses are read whatever their framing" {
    var in: Io.Reader = .fixed("HTTP/1.1 200 OK\r\nApi-Version: 1.47\r\nContent-Length: 5\r\n\r\nhello");
    var response: Response = undefined;
    try response.receive(&in);
    try testing.expectEqual(@as(u16, 200), response.status);
    try testing.expectEqualStrings("1.47", response.api_version);
    const body = try response.readAll(testing.allocator, .unlimited);
    defer testing.allocator.free(body);
    try testing.expectEqualStrings("hello", body);

    in = .fixed("HTTP/1.1 404 Not Found\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n{\"mess\r\n15\r\nage\":\"No such thing\"}\r\n0\r\n\r\n");
    try response.receive(&in);
    try testing.expect(!response.isSuccess());
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const chunked = try response.readAll(arena.allocator(), .unlimited);
    try testing.expectEqualStrings("No such thing", errorMessage(arena.allocator(), chunked));

    in = .fixed("HTTP/1.1 204 No Content\r\n\r\n");
    try response.receive(&in);
    try testing.expect(response.isSuccess());
    try response.discard();

    // A hijacked connection is raw bytes after the head.
    in = .fixed("HTTP/1.1 101 UPGRADED\r\nConnection: Upgrade\r\nUpgrade: tcp\r\n\r\n\x01\x00\x00\x00\x00\x00\x00\x02hi");
    try response.receive(&in);
    try testing.expect(response.isSuccess());
    const raw = try response.readAll(testing.allocator, .unlimited);
    defer testing.allocator.free(raw);
    try testing.expectEqualSlices(u8, "\x01\x00\x00\x00\x00\x00\x00\x02hi", raw);

    in = .fixed("not http\r\n\r\n");
    try testing.expectError(error.Protocol, response.receive(&in));
}

test "error messages & query values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("plain text", errorMessage(arena.allocator(), "plain text\n"));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendQueryValue(&out, testing.allocator, "{\"label\":[\"a=b\"]}");
    try testing.expectEqualStrings("%7B%22label%22%3A%5B%22a%3Db%22%5D%7D", out.items);
}
