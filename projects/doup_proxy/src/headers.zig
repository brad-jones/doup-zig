//! The headers of a request or response: an ordered list of names & values, compared ignoring case.
//!
//! It never copies a name or value, they must outlive it. The pipeline keeps them in a per-request arena.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Header = std.http.Header;

pub const Headers = struct {
    list: std.ArrayList(Header) = .empty,

    pub const empty: Headers = .{};

    /// Every header of an HTTP/1 head (eg: `std.http.Server.Request.head_buffer`), copied into `arena`.
    pub fn fromHead(arena: Allocator, head: []const u8) Allocator.Error!Headers {
        var headers: Headers = .empty;
        var it = std.http.HeaderIterator.init(head);
        while (it.next()) |header| {
            try headers.append(arena, try arena.dupe(u8, header.name), try arena.dupe(u8, header.value));
        }
        return headers;
    }

    /// From a list of name & value pairs, eg: `&.{ .{ .name = "accept", .value = "*/*" } }`.
    pub fn fromSlice(arena: Allocator, pairs: []const Header) Allocator.Error!Headers {
        var headers: Headers = .empty;
        try headers.list.appendSlice(arena, pairs);
        return headers;
    }

    pub fn deinit(self: *Headers, allocator: Allocator) void {
        self.list.deinit(allocator);
    }

    pub fn items(self: Headers) []const Header {
        return self.list.items;
    }

    pub fn len(self: Headers) usize {
        return self.list.items.len;
    }

    /// The value of the first header called `name`.
    pub fn get(self: Headers, name: []const u8) ?[]const u8 {
        for (self.list.items) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
        }
        return null;
    }

    /// How many headers are called `name`.
    pub fn count(self: Headers, name: []const u8) usize {
        var n: usize = 0;
        for (self.list.items) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) n += 1;
        }
        return n;
    }

    pub fn contains(self: Headers, name: []const u8) bool {
        return self.get(name) != null;
    }

    pub fn append(self: *Headers, allocator: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        try self.list.append(allocator, .{ .name = name, .value = value });
    }

    /// Replaces every header called `name` with the one.
    pub fn put(self: *Headers, allocator: Allocator, name: []const u8, value: []const u8) Allocator.Error!void {
        self.remove(name);
        try self.append(allocator, name, value);
    }

    /// Removes every header called `name`.
    pub fn remove(self: *Headers, name: []const u8) void {
        var i: usize = 0;
        while (i < self.list.items.len) {
            if (std.ascii.eqlIgnoreCase(self.list.items[i].name, name)) {
                _ = self.list.orderedRemove(i);
            } else i += 1;
        }
    }

    /// A copy of the list, sharing the names & values.
    pub fn clone(self: Headers, allocator: Allocator) Allocator.Error!Headers {
        return .{ .list = try self.list.clone(allocator) };
    }

    /// Without hop-by-hop headers, which are only meant for the connection they arrived on: the standard ones & any
    /// named by `Connection`.
    pub fn endToEnd(self: Headers, allocator: Allocator) Allocator.Error!Headers {
        var out: Headers = .empty;
        errdefer out.deinit(allocator);
        for (self.list.items) |header| {
            if (isHopByHop(header.name) or self.listedInConnection(header.name)) continue;
            try out.append(allocator, header.name, header.value);
        }
        return out;
    }

    fn listedInConnection(self: Headers, name: []const u8) bool {
        for (self.list.items) |header| {
            if (!std.ascii.eqlIgnoreCase(header.name, "connection")) continue;
            var it = std.mem.splitScalar(u8, header.value, ',');
            while (it.next()) |listed| {
                if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, listed, " \t"), name)) return true;
            }
        }
        return false;
    }
};

const hop_by_hop = [_][]const u8{
    "connection",
    "proxy-connection",
    "keep-alive",
    "proxy-authorization",
    "proxy-authenticate",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
    "expect",
};

pub fn isHopByHop(name: []const u8) bool {
    for (hop_by_hop) |hop| {
        if (std.ascii.eqlIgnoreCase(hop, name)) return true;
    }
    return false;
}

/// Whether `value` may be sent as a header's value: no control characters but tab.
pub fn isValidValue(value: []const u8) bool {
    for (value) |b| {
        if ((b < 0x20 and b != '\t') or b == 0x7f) return false;
    }
    return true;
}

const testing = std.testing;

test "headers are found ignoring case" {
    var headers: Headers = .empty;
    defer headers.deinit(testing.allocator);
    try headers.append(testing.allocator, "Content-Type", "text/plain");
    try headers.append(testing.allocator, "set-cookie", "a=1");
    try headers.append(testing.allocator, "Set-Cookie", "b=2");
    try testing.expectEqualStrings("text/plain", headers.get("content-type").?);
    try testing.expectEqual(@as(usize, 2), headers.count("SET-COOKIE"));
    try headers.put(testing.allocator, "set-cookie", "c=3");
    try testing.expectEqual(@as(usize, 1), headers.count("set-cookie"));
    headers.remove("content-type");
    try testing.expect(!headers.contains("Content-Type"));
}

test "hop by hop headers are dropped, including those named by connection" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const headers = try Headers.fromHead(arena.allocator(), "GET / HTTP/1.1\r\nHost: a\r\nConnection: keep-alive, X-Mine\r\n" ++
        "X-Mine: 1\r\nKeep-Alive: 5\r\nTransfer-Encoding: chunked\r\nAccept: */*\r\n\r\n");
    const out = try headers.endToEnd(arena.allocator());
    try testing.expectEqual(@as(usize, 2), out.len());
    try testing.expectEqualStrings("a", out.get("host").?);
    try testing.expectEqualStrings("*/*", out.get("accept").?);
}

test "values with control characters are invalid" {
    try testing.expect(isValidValue("Bearer abc\tdef"));
    try testing.expect(!isValidValue("a\nb"));
    try testing.expect(!isValidValue("a\x00b"));
}
