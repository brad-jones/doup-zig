//! Docker's multiplexed stream, what `attach` & `logs` answer with for a container without a TTY: every frame is an
//! 8 byte header (the stream, 3 zero bytes & the payload's length as a big endian u32) & the payload.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Stream = enum(u8) { stdin = 0, stdout = 1, stderr = 2, _ };

pub const Header = struct { stream: Stream, len: u32 };

pub const Error = error{ ReadFailed, Protocol };

/// The next frame's header, `null` once `in` ends between frames.
pub fn next(in: *Io.Reader) Error!?Header {
    const bytes = in.takeArray(8) catch |err| switch (err) {
        error.EndOfStream => return if (in.bufferedLen() == 0) null else error.Protocol,
        error.ReadFailed => return error.ReadFailed,
    };
    return .{ .stream = @fromBackingInt(@intCast(bytes[0])), .len = std.mem.readInt(u32, bytes[4..8], .big) };
}

/// Told about every complete line of output as it arrives, eg: to log it.
pub const LineSink = struct {
    context: ?*anyopaque,
    onLine: *const fn (context: ?*anyopaque, stream: Stream, line: []const u8) void,
};

/// What a container wrote, see `collect`.
pub const Output = struct {
    stdout: std.ArrayList(u8) = .empty,
    stderr: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Output, gpa: Allocator) void {
        self.stdout.deinit(gpa);
        self.stderr.deinit(gpa);
    }
};

/// Reads every frame from `in` until it ends, appending each payload to `output`. `sink`, if given, is told about every
/// line as it completes (& the last, unterminated, one of each stream at the end).
pub fn collect(in: *Io.Reader, gpa: Allocator, output: *Output, sink: ?LineSink) (Error || Allocator.Error)!void {
    var line_starts = [2]usize{ output.stdout.items.len, output.stderr.items.len };
    while (try next(in)) |header| {
        const list, const index: usize = switch (header.stream) {
            .stderr => .{ &output.stderr, 1 },
            else => .{ &output.stdout, 0 },
        };
        const start = list.items.len;
        try list.ensureUnusedCapacity(gpa, header.len);
        list.items.len += header.len;
        in.readSliceAll(list.items[start..]) catch |err| switch (err) {
            error.EndOfStream => return error.Protocol,
            error.ReadFailed => return error.ReadFailed,
        };
        if (sink) |s| {
            while (std.mem.findScalarPos(u8, list.items, line_starts[index], '\n')) |end| {
                s.onLine(s.context, header.stream, list.items[line_starts[index]..end]);
                line_starts[index] = end + 1;
            }
        }
    }
    if (sink) |s| {
        if (line_starts[0] < output.stdout.items.len) s.onLine(s.context, .stdout, output.stdout.items[line_starts[0]..]);
        if (line_starts[1] < output.stderr.items.len) s.onLine(s.context, .stderr, output.stderr.items[line_starts[1]..]);
    }
}

const testing = std.testing;

fn frame(comptime stream: u8, comptime payload: []const u8) []const u8 {
    return [_]u8{ stream, 0, 0, 0 } ++ std.mem.toBytes(std.mem.nativeToBig(u32, payload.len)) ++ payload;
}

test "frames are split into stdout & stderr, & lines reported as they complete" {
    var in: Io.Reader = .fixed(comptime frame(1, "hel") ++ frame(2, "oops\n") ++ frame(1, "lo\nwor") ++ frame(1, "ld"));
    var output: Output = .{};
    defer output.deinit(testing.allocator);

    const Lines = struct {
        list: std.ArrayList(u8) = .empty,
        fn onLine(context: ?*anyopaque, stream: Stream, line: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context.?));
            self.list.print(testing.allocator, "{t}:{s};", .{ stream, line }) catch unreachable;
        }
    };
    var lines: Lines = .{};
    defer lines.list.deinit(testing.allocator);

    try collect(&in, testing.allocator, &output, .{ .context = &lines, .onLine = Lines.onLine });
    try testing.expectEqualStrings("hello\nworld", output.stdout.items);
    try testing.expectEqualStrings("oops\n", output.stderr.items);
    try testing.expectEqualStrings("stderr:oops;stdout:hello;stdout:world;", lines.list.items);
}

test "a truncated frame is a protocol error" {
    var in: Io.Reader = .fixed(comptime frame(1, "hello")[0..10]);
    var output: Output = .{};
    defer output.deinit(testing.allocator);
    try testing.expectError(error.Protocol, collect(&in, testing.allocator, &output, null));

    var half_header: Io.Reader = .fixed("\x01\x00\x00");
    try testing.expectError(error.Protocol, next(&half_header));
    var empty: Io.Reader = .fixed("");
    try testing.expectEqual(null, try next(&empty));
}
