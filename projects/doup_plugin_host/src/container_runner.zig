//! Runs the short lived containers that plugins request through `doup:plugin/host-api.run`, with Docker (or anything
//! compatible), found the way the docker CLI finds it (`DOCKER_HOST`, the current context, the default socket).
//!
//! A container never reaches the network directly, unless the bot config has disabled the proxy
//! (`ContainerNetwork.direct`). With `ContainerNetwork.proxied` a sidecar proxy is started first, on a new internal
//! network only the container & the proxy are on, & the container reaches everything through it (see `sidecar`).
//! Otherwise the container has no network at all.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_docker = @import("doup_docker");
const doup_proxy = @import("doup_proxy");
const wit = @import("wit.zig");
const sidecar_mod = @import("sidecar.zig");
const tmp_dir = @import("tmp_dir.zig");

const log = std.log.scoped(.doup_plugin_host);

pub const Sidecar = sidecar_mod.Sidecar;
pub const managed_label = sidecar_mod.managed_label;

/// Where the guest's workspace is mounted inside the container.
pub const workspace_dir = "/workspace";
/// Where the guest's `/container-init` dir is mounted inside the container.
pub const init_dir = "/container-init";
/// Where the plugin's cache dir is mounted inside the container.
pub const cache_dir = "/container-cache";

/// The longest a container may take, including pulling its image, before it's killed.
pub const run_timeout: Io.Duration = .fromSeconds(30 * 60);

/// How much of a failed command's stderr is given back to the guest.
pub const max_error_stderr = 4096;

/// The host dirs mounted into every container a guest runs.
pub const ContainerMounts = struct {
    /// Mounted at `/workspace`, the same dir the guest sees as `/workspace`.
    workspace: []const u8,
    /// Should match the guest's own access to `/workspace`.
    workspace_read_only: bool,
    /// Mounted at `/container-init`, the same dir the guest sees as `/container-init`.
    init: []const u8,
    /// Usually read-only, it only holds what the guest hands to its containers.
    init_read_only: bool = true,
    /// Mounted read-write at `/container-cache`. The guest has no view of it, only its containers do, so whatever one
    /// writes (eg: downloads) is there for the next. How long it lives is up to whoever made it.
    cache: []const u8,
};

/// How a container reaches the network.
pub const ContainerNetwork = union(enum) {
    /// Not at all.
    none,
    /// Only through a sidecar proxy, borrowed.
    proxied: *const Sidecar,
    /// Straight onto Docker's default network, no rules enforced. Only for when the bot config disabled the proxy.
    direct,
};

/// Whether a session's guest may run containers.
pub const ContainerPolicy = union(enum) {
    /// Every `run` is refused with `not-permitted`.
    denied,
    allowed: Allowed,

    pub const Allowed = struct {
        /// The plugin running the containers, attached to the log output of each.
        plugin: []const u8,
        mounts: ContainerMounts,
        network: ContainerNetwork,
    };
};

/// What `run` needs beyond the request.
pub const Context = struct {
    gpa: Allocator,
    io: Io,
    /// To find Docker with, see `doup_docker.host`.
    env: *const std.process.Environ.Map,
};

/// Runs `request` to completion, as `policy` permits, the result allocated with `arena`.
pub fn run(ctx: Context, arena: Allocator, policy: ContainerPolicy, request: wit.RunRequest) (Allocator.Error || Io.Cancelable)!wit.RunResult {
    const allowed = switch (policy) {
        .denied => return .{ .err = .not_permitted },
        .allowed => |allowed| allowed,
    };
    if (request.command.len == 0) return .{ .err = .{ .invalid_request = "a container command must be given" } };

    var diag: doup_docker.Diagnostics = .init(ctx.gpa);
    defer diag.deinit();
    var docker = doup_docker.Docker.connect(ctx.gpa, ctx.io, ctx.env, &diag) catch |err| return runtimeError(arena, err, request.image, diag);
    defer docker.deinit();

    var proxy: ?*sidecar_mod.Running = null;
    defer if (proxy) |p| p.stop();
    switch (allowed.network) {
        .proxied => |sidecar| {
            var reason: []const u8 = "";
            proxy = sidecar_mod.Running.start(ctx.gpa, ctx.io, ctx.env, arena, &docker, sidecar, &reason) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |e| return e,
                else => return .{ .err = .{ .runtime = try std.fmt.allocPrint(arena, "failed to start the proxy for {s}: {s}", .{ request.image, if (reason.len > 0) reason else @errorName(err) }) } },
            };
        },
        .none, .direct => {},
    }

    if (!(docker.imageExists(request.image, &diag) catch |err| return runtimeError(arena, err, request.image, diag))) {
        docker.pullImage(request.image, &diag) catch |err| return runtimeError(arena, err, request.image, diag);
    }

    var env: std.ArrayList(doup_docker.Label) = .empty;
    for (request.env) |entry| try env.append(arena, .{ .name = entry[0], .value = entry[1] });
    var mounts: std.ArrayList(doup_docker.Mount) = .empty;
    try mounts.appendSlice(arena, &.{
        .{ .source = allowed.mounts.workspace, .target = workspace_dir, .read_only = allowed.mounts.workspace_read_only },
        .{ .source = allowed.mounts.init, .target = init_dir, .read_only = allowed.mounts.init_read_only },
        .{ .source = allowed.mounts.cache, .target = cache_dir },
    });
    const network: ?[]const u8 = if (proxy) |p| blk: {
        // Its only route anywhere is the proxy, set last so the plugin can't point the container elsewhere.
        for (doup_proxy.proxy_env) |entry| try env.append(arena, .{ .name = entry.name, .value = entry.value });
        try mounts.append(arena, .{ .source = p.ca_path, .target = doup_proxy.ca_cert_path, .read_only = true });
        break :blk p.network;
    } else switch (allowed.network) {
        .direct => null,
        else => "none",
    };

    const id = docker.createContainer(.{
        .image = request.image,
        .entrypoint = request.entrypoint,
        .command = request.command,
        .env = env.items,
        .working_dir = request.working_dir orelse workspace_dir,
        .user = try tmp_dir.owner(arena, allowed.mounts.workspace),
        .labels = &.{managed_label},
        .mounts = mounts.items,
        .network = network,
    }, &diag) catch |err| return runtimeError(arena, err, request.image, diag);
    defer {
        // Removed even when the run has been canceled.
        const protection = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(protection);
        docker.removeContainer(id, null) catch |err| log.warn("failed to remove container {s} of {s}: {t}", .{ id, request.image, err });
        ctx.gpa.free(id);
    }

    const attach = docker.attach(id, false, &diag) catch |err| return runtimeError(arena, err, request.image, diag);
    defer attach.close();
    docker.startContainer(id, &diag) catch |err| return runtimeError(arena, err, request.image, diag);

    var output: doup_docker.frames.Output = .{};
    defer output.deinit(ctx.gpa);
    var lines: LogLines = .{ .plugin = allowed.plugin, .image = request.image };
    const collected = try collectWithTimeout(ctx, &docker, id, attach, &output, &lines);
    if (!collected) return .{ .err = .{ .runtime = try std.fmt.allocPrint(arena, "{s} timed out after {d} minutes", .{ request.image, @divTrunc(run_timeout.toSeconds(), 60) }) } };
    const code = docker.waitContainer(id, &diag) catch |err| return runtimeError(arena, err, request.image, diag);

    const stdout = try arena.dupe(u8, output.stdout.items);
    const stderr = try arena.dupe(u8, output.stderr.items);
    if (code == 0) return .{ .ok = .{ .stdout = stdout, .stderr = stderr } };
    log.debug("plugin={s} `{s}` in {s} exited with code {d}", .{ allowed.plugin, request.command[0], request.image, code });
    return .{ .err = .{ .exited = .{
        .code = if (code < 0) null else code,
        .stdout = stdout,
        .stderr = tail(std.mem.trimEnd(u8, stderr, &std.ascii.whitespace), max_error_stderr),
    } } };
}

/// Reads the container's output until it exits, `false` if that took longer than `run_timeout` (it's then killed).
fn collectWithTimeout(ctx: Context, docker: *doup_docker.Docker, id: []const u8, attach: *doup_docker.Attach, output: *doup_docker.frames.Output, lines: *LogLines) (Allocator.Error || Io.Cancelable)!bool {
    const Raced = union(enum) {
        collected: CollectError!void,
        slept: Io.Cancelable!void,
    };
    var buffer: [2]Raced = undefined;
    var select: Io.Select(Raced) = .init(ctx.io, &buffer);
    defer select.cancelDiscard();
    select.concurrent(.collected, collect, .{ attach, ctx.gpa, output, lines }) catch {
        // Without concurrency there's no timeout, rather than a failure.
        collect(attach, ctx.gpa, output, lines) catch |err| return collectFailed(err);
        return true;
    };
    select.concurrent(.slept, Io.sleep, .{ ctx.io, run_timeout, .awake }) catch |err|
        log.debug("container {s} has no timeout: {t}", .{ id, err });
    switch (try select.await()) {
        .collected => |collected| {
            collected catch |err| return collectFailed(err);
            return true;
        },
        .slept => {
            // Killing it ends its output, so the collect can finish.
            docker.removeContainer(id, null) catch |err| log.warn("failed to kill timed out container {s}: {t}", .{ id, err });
            return false;
        },
    }
}

const CollectError = doup_docker.frames.Error || Allocator.Error;

fn collect(attach: *doup_docker.Attach, gpa: Allocator, output: *doup_docker.frames.Output, lines: *LogLines) CollectError!void {
    return doup_docker.frames.collect(attach.output(), gpa, output, lines.sink());
}

fn collectFailed(err: CollectError) Allocator.Error!bool {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    // The output is incomplete, but the container's exit code still says how it went.
    log.warn("failed to read a container's output: {t}", .{err});
    return true;
}

/// Logs a container's output as it arrives, at `debug`.
const LogLines = struct {
    plugin: []const u8,
    image: []const u8,

    fn sink(self: *LogLines) doup_docker.frames.LineSink {
        return .{ .context = self, .onLine = onLine };
    }

    fn onLine(context: ?*anyopaque, stream: doup_docker.frames.Stream, line: []const u8) void {
        const self: *LogLines = @ptrCast(@alignCast(context.?));
        if (std.mem.trim(u8, line, &std.ascii.whitespace).len == 0) return;
        log.debug("plugin={s} image={s} {t}: {s}", .{ self.plugin, self.image, stream, line });
    }
};

/// The guest only sees `run-error`, which can't nest, so a failure's details are flattened into its message.
fn runtimeError(arena: Allocator, err: anyerror, image: []const u8, diag: doup_docker.Diagnostics) (Allocator.Error || Io.Cancelable)!wit.RunResult {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.Canceled) return error.Canceled;
    return .{ .err = .{ .runtime = try std.fmt.allocPrint(arena, "{s}: {f}", .{ image, diag }) } };
}

/// The last `max` bytes of `text`, adjusted to a UTF-8 boundary.
pub fn tail(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var start = text.len - max;
    while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
    return text[start..];
}

const testing = std.testing;

test "tail keeps the end on a char boundary" {
    try testing.expectEqualStrings("hello", tail("hello", 10));
    try testing.expectEqualStrings("llo", tail("hello", 3));
    try testing.expectEqualStrings("", tail("aé", 1));
}

test "runs are denied by default, & a command is needed" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    const ctx: Context = .{ .gpa = testing.allocator, .io = testing.io, .env = &env };
    const request: wit.RunRequest = .{ .image = "busybox", .command = &.{"true"} };
    try testing.expect((try run(ctx, arena.allocator(), .denied, request)).err == .not_permitted);

    const allowed: ContainerPolicy = .{ .allowed = .{ .plugin = "p", .mounts = .{ .workspace = "/w", .workspace_read_only = true, .init = "/i", .cache = "/c" }, .network = .none } };
    const empty: wit.RunRequest = .{ .image = "busybox", .command = &.{} };
    try testing.expectEqualStrings("a container command must be given", (try run(ctx, arena.allocator(), allowed, empty)).err.invalid_request);
}
