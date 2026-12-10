//! The host side of one session, see `HostState`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const build_options = @import("build_options");
const errors = @import("errors.zig");
const wit = @import("wit.zig");
const http = @import("http.zig");
const container_runner = @import("container_runner.zig");
const SessionPolicy = @import("policy.zig").SessionPolicy;

/// What `host-api.host-version` returns.
pub const host_version = "host-" ++ build_options.version;

/// The host side of one session: what its guest is allowed, & the `doup:plugin/host-api` functions it may call.
///
/// It starts with no I/O at all, not even stdout or stderr, until `grant` is called, so that a guest's `configure`
/// export runs with nothing but its own memory, whatever the policy otherwise allows. The runtime must ask it for the
/// guest's capabilities on every use, never caching them, as they change once granted.
pub const HostState = struct {
    /// What will be granted.
    pending: SessionPolicy,
    granted: bool = false,
    /// What containers are run with.
    context: container_runner.Context,

    /// Checks the policy can be applied (eg: every dir to preopen exists), failing with `Sandbox`.
    pub fn init(context: container_runner.Context, plugin: []const u8, session_policy: SessionPolicy, diag: ?*errors.Diagnostics) errors.Error!HostState {
        for (session_policy.preopens) |preopen| {
            var dir = Io.Dir.cwd().openDir(context.io, preopen.host_path, .{}) catch |err|
                return errors.wrap(diag, err, error.Sandbox, .{ .plugin = plugin, .path = preopen.host_path, .message = "a dir to preopen can't be opened" });
            dir.close(context.io);
        }
        return .{ .pending = session_policy, .context = context };
    }

    /// Installs what the policy grants. Does nothing if already granted.
    pub fn grant(self: *HostState) void {
        self.granted = true;
    }

    /// What's granted right now.
    pub fn policy(self: *const HostState) SessionPolicy {
        return if (self.granted) self.pending else .{};
    }

    pub fn httpPolicy(self: *const HostState) http.HttpPolicy {
        return self.policy().http;
    }

    /// `host-api.host-version`.
    pub fn hostVersion(_: *const HostState) []const u8 {
        return host_version;
    }

    /// `host-api.run`, as the session's container policy permits.
    pub fn run(self: *const HostState, arena: Allocator, request: wit.RunRequest) (Allocator.Error || Io.Cancelable)!wit.RunResult {
        return container_runner.run(self.context, arena, self.policy().containers, request);
    }
};

const testing = std.testing;

test "nothing is granted until asked for" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const context: container_runner.Context = .{ .gpa = testing.allocator, .io = testing.io, .env = &env };
    var state = try HostState.init(context, "p", .{ .http = .direct, .inherit_stdout = true }, null);
    try testing.expect(state.httpPolicy() == .denied);
    try testing.expect(state.policy().isPure());
    state.grant();
    try testing.expect(state.httpPolicy() == .direct);
    try testing.expect(state.policy().inherit_stdout);
    try testing.expect(std.mem.startsWith(u8, state.hostVersion(), "host-"));

    // A container run before the grant is never permitted.
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const ungranted = try HostState.init(context, "p", .{ .containers = .{ .allowed = .{ .plugin = "p", .mounts = .{ .workspace = "/w", .workspace_read_only = true, .init = "/i", .cache = "/c" }, .network = .none } } }, null);
    const result = try ungranted.run(arena.allocator(), .{ .image = "busybox", .command = &.{"true"} });
    try testing.expect(result.err == .not_permitted);
}

test "a dir to preopen must exist" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.Sandbox, HostState.init(.{ .gpa = testing.allocator, .io = testing.io, .env = &env }, "p", .{ .preopens = &.{.{ .host_path = "/does/not/exist", .guest_path = "/workspace" }} }, &diag));
    try testing.expectEqualStrings("/does/not/exist", diag.detail.path.?);
}
