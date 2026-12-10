//! What a session's guest is granted: its WASI context plus the capabilities beyond WASI, see `SessionPolicy`.

const std = @import("std");
const HttpPolicy = @import("http.zig").HttpPolicy;
const ContainerPolicy = @import("container_runner.zig").ContainerPolicy;

/// A host dir the guest sees at `guest_path`.
pub const Preopen = struct {
    host_path: []const u8,
    guest_path: []const u8,
    writable: bool = false,
};

/// What a session's guest is granted. The default denies everything & leaves the WASI context bare. Everything it
/// points at is borrowed & must outlive the session.
///
/// Callers start from their world's default (see `world.defaultPolicy`) & build on it:
///
/// ```zig
/// var policy = world.defaultPolicy(.ecosystem, network);
/// policy.http = network.http;
/// policy.preopens = &.{.{ .host_path = dir, .guest_path = "/workspace" }};
/// ```
pub const SessionPolicy = struct {
    /// How outbound `wasi:http` requests are sent.
    http: HttpPolicy = .denied,
    /// Whether containers may be run with `doup:plugin/host-api.run`.
    containers: ContainerPolicy = .denied,
    /// The dirs the guest may see.
    preopens: []const Preopen = &.{},
    /// So plugin output is visible to the user.
    inherit_stdout: bool = false,
    inherit_stderr: bool = false,
    /// Env vars, as `NAME`, `value`.
    env: []const struct { []const u8, []const u8 } = &.{},

    /// Whether any I/O at all is granted.
    pub fn isPure(self: SessionPolicy) bool {
        return self.http == .denied and self.containers == .denied and self.preopens.len == 0 and
            !self.inherit_stdout and !self.inherit_stderr and self.env.len == 0;
    }
};

const testing = std.testing;

test "the default grants nothing" {
    const policy: SessionPolicy = .{};
    try testing.expect(policy.isPure());
    try testing.expect(!(SessionPolicy{ .inherit_stderr = true }).isPure());
    try testing.expect(!(SessionPolicy{ .http = .direct }).isPure());
}
