//! The dates the proxy reads & writes, as unix milliseconds: HTTP-dates (RFC 9110, eg: `Expires`) & RFC 3339 (logs,
//! OIDC expiry times).

const std = @import("std");
const zeit = @import("zeit");

/// Now, from the real time clock.
pub fn nowMs(io: std.Io) i64 {
    return std.Io.Clock.real.now(io).toMilliseconds();
}

/// An HTTP-date (the preferred IMF-fixdate form, eg: `Sun, 06 Nov 1994 08:49:37 GMT`), `null` when it isn't one.
pub fn parseHttpDate(text: []const u8) ?i64 {
    const time = zeit.Time.fromRFC1123(std.mem.trim(u8, text, " \t")) catch return null;
    return @intCast(time.instant().milliTimestamp());
}

/// `ms` as an HTTP-date, eg: `Sun, 06 Nov 1994 08:49:37 GMT`.
pub fn formatHttpDate(allocator: std.mem.Allocator, ms: i64) std.mem.Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    toTime(ms).strftime(&out.writer, "%a, %d %b %Y %H:%M:%S GMT") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// `ms` as RFC 3339 in UTC, eg: `2025-01-02T03:04:05.678Z`.
pub fn formatRfc3339(allocator: std.mem.Allocator, ms: i64) std.mem.Allocator.Error![]const u8 {
    const t = toTime(ms);
    return std.fmt.allocPrint(allocator, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        @as(u32, @intCast(t.year)), @backingInt(t.month), t.day, t.hour, t.minute, t.second, t.millisecond,
    });
}

/// An RFC 3339 date-time, eg: `2025-01-02T03:04:05.678Z` or `2025-01-02T03:04:05+10:00`.
pub fn parseRfc3339(text: []const u8) error{InvalidFormat}!i64 {
    const instant = zeit.instantFromText(.rfc3339, text, &zeit.utc) catch return error.InvalidFormat;
    return @intCast(instant.milliTimestamp());
}

/// `ms` broken down in UTC, eg: for AWS SigV4's `x-amz-date`.
pub fn toTime(ms: i64) zeit.Time {
    return zeit.instant(.{ .unix_nano = @as(i128, ms) * std.time.ns_per_ms }, &zeit.utc).time();
}

const testing = std.testing;

test "http dates round trip" {
    const ms = parseHttpDate("Sun, 06 Nov 1994 08:49:37 GMT").?;
    try testing.expectEqual(@as(i64, 784111777000), ms);
    const text = try formatHttpDate(testing.allocator, ms);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Sun, 06 Nov 1994 08:49:37 GMT", text);
    try testing.expectEqual(@as(?i64, null), parseHttpDate("not a date"));
}

test "rfc 3339 dates round trip" {
    const text = try formatRfc3339(testing.allocator, 784111777250);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("1994-11-06T08:49:37.250Z", text);
    try testing.expectEqual(@as(i64, 784111777250), try parseRfc3339("1994-11-06T08:49:37.250Z"));
    try testing.expectEqual(@as(i64, 784111777000), try parseRfc3339("1994-11-06T18:49:37+10:00"));
    try testing.expectError(error.InvalidFormat, parseRfc3339("yesterday"));
}
