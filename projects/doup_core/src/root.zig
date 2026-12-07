//! The doup-core library.
//!
//! Nothing much here yet, just structuring things similar to the rust version of doup.

const std = @import("std");

pub fn add(a: i32, b: i32) i32 {
    return a + b;
}

/// This function prints a message to the standard output.
/// Use it like you might `println!` in Rust.
pub fn println(io: std.Io, msg: []const u8) !void {
    // NB: "&.{}" is another little Zig trick to create an empty slice for the buffer.
    var stdout_file_writer: std.Io.File.Writer = .init(.stdout(), io, &.{});
    const stdout_writer = &stdout_file_writer.interface;
    try stdout_writer.print("{s}\n", .{msg});
    try stdout_writer.flush();
}

// Just like in rust I think we will place unit tests inline
// But integration & end to end tests will go into a tests/ dir.

test "basic add functionality" {
    try std.testing.expect(add(3, 7) == 10);
}
