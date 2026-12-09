//! Bun-style test runner, opt in with `zig build test -Dtest-reporter=pretty`.
//!
//! Prints one line per test, grouped by the source file it lives in, followed by a summary:
//!
//!   projects/doup_core/src/root.zig:
//!   ✓ basic add functionality [0.02ms]
//!   ✓ Parser > handles empty input [0.01ms]
//!
//!    2 pass
//!    0 fail
//!   Ran 2 tests across 1 file. [0.05ms]
//!
//! Unlike Zig's default runner this one doesn't talk to the build runner over `std.zig.Server`,
//! so it can't fuzz, honour `--test-timeout` or report test counts in the `--summary` tree.
const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

comptime {
    if (builtin.fuzz) @compileError("fuzzing needs Zig's default test runner, drop -Dtest-reporter=pretty");
}

pub const std_options: std.Options = .{ .logFn = log };

const io = Io.Threaded.global_single_threaded.io();
var log_err_count: usize = 0;
var term_mode: Io.Terminal.Mode = .no_color;
var stderr_buffer: [4096]u8 = undefined;

const Status = enum { pass, skip, fail };

/// Where a test lives & what to call it, derived from its fully qualified name.
const Location = struct {
    /// Path of the source file shown in the group header, empty when unknown.
    file: []const u8,
    /// eg: `Parser > handles empty input`
    name: []const u8,
};

pub fn main(init: std.process.Init.Minimal) void {
    run(init) catch |err| std.debug.panic("test runner failure: {t}", .{err});
}

fn run(init: std.process.Init.Minimal) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // --root is the absolute path of the module's root source file, used to find the files tests live in.
    // --display is that same file as it should be shown to the user, eg: relative to the repo.
    var root: ?[]const u8 = null;
    var display: ?[]const u8 = null;
    const args = try init.args.toSlice(arena);
    for (args[1..]) |arg| {
        if (std.mem.cutPrefix(u8, arg, "--root=")) |value| {
            root = value;
        } else if (std.mem.cutPrefix(u8, arg, "--display=")) |value| {
            display = value;
        } else if (std.mem.cutPrefix(u8, arg, "--seed=")) |value| {
            testing.random_seed = try std.fmt.parseUnsigned(u32, value, 0);
        } else {
            std.process.fatal("unrecognized command line argument: {s}", .{arg});
        }
    }

    term_mode = try .detect(
        io,
        .stderr(),
        try init.environ.containsUnempty(arena, "NO_COLOR"),
        try init.environ.containsUnempty(arena, "CLICOLOR_FORCE"),
    );

    // Work out where every test lives, keeping files in the order they're first seen.
    // Zig also compiles in the tests of every other file the root file uses, but those files are test binaries of
    // their own (see build.zig), so only the root file's tests are run here, otherwise they'd run several times over.
    // build.zig usually filters them out already, but not when given a -Dtest-filter.
    const own_file = display orelse root;
    var test_fns: std.ArrayList(std.builtin.TestFn) = .empty;
    var located: std.ArrayList(Location) = .empty;
    for (builtin.test_functions) |test_fn| {
        const location = try locate(arena, test_fn.name, root, own_file);
        if (own_file) |own| if (!std.mem.eql(u8, location.file, own)) continue;
        try test_fns.append(arena, test_fn);
        try located.append(arena, location);
    }
    if (test_fns.items.len == 0) return;
    const locations = located.items;
    const file_indexes = try arena.alloc(usize, test_fns.items.len);
    var files: std.ArrayList([]const u8) = .empty;
    for (locations, file_indexes) |location, *file_index| {
        file_index.* = for (files.items, 0..) |file, i| {
            if (std.mem.eql(u8, file, location.file)) break i;
        } else i: {
            try files.append(arena, location.file);
            break :i files.items.len - 1;
        };
    }

    // Run the tests, one file at a time.
    var counts: std.EnumArray(Status, usize) = .initFill(0);
    const started: Io.Clock.Timestamp = .now(io, .awake);
    for (files.items, 0..) |file, file_index| {
        try printHeader(file);
        for (test_fns.items, locations, file_indexes) |test_fn, location, i| {
            if (i != file_index) continue;
            counts.getPtr(try runTest(init, test_fn, location)).* += 1;
        }
    }
    try printSummary(counts, files.items.len, started.untilNow(io).raw.nanoseconds);

    if (counts.get(.fail) != 0) std.process.exit(1);
}

fn runTest(init: std.process.Init.Minimal, test_fn: std.builtin.TestFn, location: Location) !Status {
    testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
    });
    testing.io_instance = .init(testing.allocator, .{
        .argv0 = .init(init.args),
        .environ = init.environ,
    });
    testing.environ = init.environ;
    testing.log_level = .warn;
    log_err_count = 0;

    const started: Io.Clock.Timestamp = .now(io, .awake);
    const result = test_fn.func();
    const elapsed_ns = started.untilNow(io).raw.nanoseconds;

    // Like Bun, any error output comes before the ✗ line.
    var status: Status = .pass;
    if (result) |_| {} else |err| switch (err) {
        error.SkipZigTest => status = .skip,
        else => {
            status = .fail;
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            try printError("{t}", .{err});
        },
    }

    testing.io_instance.deinit();
    const leak_count = testing.allocator_instance.deinit();
    if (status == .pass and leak_count != 0) {
        status = .fail;
        try printError("leaked {d} allocation(s)", .{leak_count});
    }
    if (status == .pass and log_err_count != 0) {
        status = .fail;
        try printError("logged {d} error(s)", .{log_err_count});
    }

    try printResult(status, location.name, elapsed_ns);
    return status;
}

/// Splits a fully qualified test name, eg: `eco.bun.lookup.Parser.test.handles empty input`,
/// into the file it lives in (`eco/bun/lookup.zig`) & a display name (`Parser > handles empty input`).
fn locate(arena: std.mem.Allocator, fq_name: []const u8, root: ?[]const u8, display: ?[]const u8) !Location {
    const unknown: Location = .{ .file = display orelse "", .name = fq_name };

    // Everything before `.test.` (or `.decltest.`) is the namespace, the test's own name may contain dots.
    // Unnamed `test {}` blocks have no marker, they're just `<namespace>.test_<n>`.
    const namespace: []const u8, const test_name: []const u8 = for ([_][]const u8{ ".test.", ".decltest." }) |marker| {
        if (std.mem.find(u8, fq_name, marker)) |i| break .{ fq_name[0..i], fq_name[i + marker.len ..] };
    } else unnamed: {
        const i = std.mem.findScalarLast(u8, fq_name, '.') orelse return unknown;
        const suffix = std.mem.cutPrefix(u8, fq_name[i + 1 ..], "test_") orelse return unknown;
        _ = std.fmt.parseUnsigned(usize, suffix, 10) catch return unknown;
        break :unnamed .{ fq_name[0..i], "(unnamed)" };
    };
    const root_path = root orelse return unknown;
    const display_path = display orelse root_path;

    var segments: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, namespace, '.');
    while (it.next()) |segment| try segments.append(arena, segment);

    // The longest run of leading segments that names a file wins, whatever's left are containers.
    const root_dir = std.fs.path.dirname(root_path) orelse ".";
    const display_dir = std.fs.path.dirname(display_path) orelse "";
    var file_segments = segments.items.len;
    const file = while (file_segments > 0) : (file_segments -= 1) {
        const parts = segments.items[0..file_segments];
        if (parts.len == 1 and std.mem.eql(u8, parts[0], std.fs.path.stem(root_path))) break display_path;
        const rel = try std.mem.concat(arena, u8, &.{
            try std.mem.join(arena, std.fs.path.sep_str, parts),
            ".zig",
        });
        if (Io.Dir.cwd().access(io, try std.fs.path.join(arena, &.{ root_dir, rel }), .{})) |_| {
            break try std.fs.path.join(arena, &.{ display_dir, rel });
        } else |_| {}
    } else return unknown;

    var name: std.ArrayList(u8) = .empty;
    for (segments.items[file_segments..]) |container| {
        try name.appendSlice(arena, container);
        try name.appendSlice(arena, " > ");
    }
    try name.appendSlice(arena, test_name);
    return .{ .file = file, .name = name.items };
}

fn lockStderr() Io.Terminal {
    const stderr = io.lockStderr(&stderr_buffer, term_mode) catch |err| switch (err) {
        error.Canceled => unreachable, // Nothing ever cancels the runner.
    };
    return stderr.terminal();
}

fn printHeader(file: []const u8) !void {
    if (file.len == 0) return;
    const t = lockStderr();
    defer io.unlockStderr();
    try t.writer.print("\n{s}:\n", .{file});
}

fn printResult(status: Status, name: []const u8, elapsed_ns: i96) !void {
    const t = lockStderr();
    defer io.unlockStderr();
    const color: Io.Terminal.Color, const symbol = switch (status) {
        .pass => .{ .green, "✓" },
        .skip => .{ .yellow, "»" },
        .fail => .{ .red, "✗" },
    };
    try t.setColor(color);
    try t.writer.print("{s} ", .{symbol});
    try t.setColor(.reset);
    if (status == .skip) {
        try t.setColor(.dim);
        try t.writer.writeAll(name);
        try t.setColor(.reset);
        try t.writer.writeAll("\n");
        return;
    }
    try t.writer.writeAll(name);
    try t.setColor(.dim);
    try t.writer.print(" [{d:.2}ms]", .{nsToMs(elapsed_ns)});
    try t.setColor(.reset);
    try t.writer.writeAll("\n");
}

fn printError(comptime fmt: []const u8, args: anytype) !void {
    const t = lockStderr();
    defer io.unlockStderr();
    try t.setColor(.red);
    try t.writer.writeAll("error");
    try t.setColor(.reset);
    try t.writer.print(": " ++ fmt ++ "\n", args);
}

fn printSummary(counts: std.EnumArray(Status, usize), file_count: usize, elapsed_ns: i96) !void {
    const t = lockStderr();
    defer io.unlockStderr();
    try t.writer.writeAll("\n");
    for ([_]Status{ .pass, .skip, .fail }) |status| {
        const count = counts.get(status);
        if (status == .skip and count == 0) continue;
        try t.setColor(if (count == 0) .dim else switch (status) {
            .pass => .green,
            .skip => .yellow,
            .fail => .red,
        });
        try t.writer.print(" {d} {t}", .{ count, status });
        try t.setColor(.reset);
        try t.writer.writeAll("\n");
    }

    const test_count = counts.get(.pass) + counts.get(.skip) + counts.get(.fail);
    try t.writer.print("Ran {d} test{s} across {d} file{s}. ", .{
        test_count,
        if (test_count == 1) "" else "s",
        file_count,
        if (file_count == 1) "" else "s",
    });
    try t.setColor(.dim);
    try t.writer.print("[{d:.2}ms]", .{nsToMs(elapsed_ns)});
    try t.setColor(.reset);
    try t.writer.writeAll("\n");
}

fn nsToMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / std.time.ns_per_ms;
}

/// Counts error logs so tests that log them fail, like Zig's default runner.
pub fn log(
    comptime message_level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime format: []const u8,
    args: anytype,
) void {
    if (@backingInt(message_level) <= @backingInt(std.log.Level.err)) {
        log_err_count +|= 1;
    }
    if (@backingInt(message_level) <= @backingInt(testing.log_level)) {
        std.log.defaultLog(message_level, scope, format, args);
    }
}

/// `std.testing.fuzz` calls back into the test runner, without a fuzzer just run the corpus.
pub fn fuzz(
    context: anytype,
    comptime testOne: fn (context: @TypeOf(context), *testing.Smith) anyerror!void,
    options: testing.FuzzInputOptions,
) anyerror!void {
    for (options.corpus) |input| {
        var smith: testing.Smith = .{ .in = input };
        try testOne(context, &smith);
    }
    var smith: testing.Smith = .{ .in = "" };
    try testOne(context, &smith);
}
