//! The sidecar proxy run beside every container a plugin runs (see `network` & doup_proxy's README): on a new internal
//! network that only the two of them are on, so the proxy is the container's only route anywhere.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doup_docker = @import("doup_docker");
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;
const tmp_dir = @import("tmp_dir.zig");

const log = std.log.scoped(.doup_plugin_host);

/// Isolated bridge gateways, which keep a plugin's network from reaching the host, came with Docker Engine 28.
pub const min_docker_major = 28;

/// Everything doup creates in docker is labelled with this.
pub const managed_label: doup_docker.Label = .{ .name = "dev.doup.managed", .value = "true" };

/// The longest a sidecar may take to start, including pulling its image.
pub const start_timeout: Io.Duration = .fromSeconds(5 * 60);

/// What a plugin's sidecar proxies run with, see `network.PluginNetwork`.
pub const Sidecar = struct {
    /// The plugin running the containers, attached to the proxy's logs.
    plugin: []const u8,
    /// The proxy's image.
    image: []const u8,
    /// The plugin's view of the network.
    session: spec.SessionSpec,
    /// The shared response cache's dir on the host & its limits, `null` when it's off.
    cache: ?struct { dir: []const u8, options: spec.CacheOptions } = null,
    /// For OIDC secrets.
    id_token: ?spec.GithubIdToken = null,
};

/// A sidecar that's running. Must be `stop`ped, which removes everything it made.
pub const Running = struct {
    gpa: Allocator,
    io: Io,
    docker: *doup_docker.Docker,
    plugin: []const u8,
    /// The internal network the proxy & the container it serves are on.
    network: []u8,
    network_id: ?[]u8 = null,
    container: ?[]u8 = null,
    attach: ?*doup_docker.Attach = null,
    /// Holds `ca_path`, the proxy's CA certificate, mounted into the container it serves.
    ca_dir: tmp_dir.TmpDir,
    ca_path: []u8,
    events: ?Io.Future(void) = null,

    ready: Io.Event = .unset,
    /// The CA (or why it didn't start), set once `ready`. Owned by `gpa`.
    ready_result: union(enum) { pending, ca: []u8, failed: []u8 } = .pending,

    /// Starts `sidecar`, returning once it's ready. On failure `reason` is set to why (allocated with `arena`).
    pub fn start(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, arena: Allocator, docker: *doup_docker.Docker, sidecar: *const Sidecar, reason: *[]const u8) !*Running {
        var diag: doup_docker.Diagnostics = .init(gpa);
        defer diag.deinit();
        try checkDockerVersion(arena, docker, reason);

        // Everything that can fail without leaving anything behind comes before the network is made.
        const ca_dir = try tmp_dir.TmpDir.create(gpa, io, env, "doup-proxy-ca-", true);
        errdefer ca_dir.deinit(gpa, io);
        const self = try gpa.create(Running);
        errdefer gpa.destroy(self);
        var random: [6]u8 = undefined;
        io.random(&random);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .docker = docker,
            .plugin = sidecar.plugin,
            .network = try std.fmt.allocPrint(gpa, "doup-{x}", .{&random}),
            .ca_dir = ca_dir,
            .ca_path = try ca_dir.join(gpa, "ca.pem"),
        };

        self.run(arena, sidecar, &diag, reason) catch |err| {
            self.stop();
            return err;
        };
        return self;
    }

    /// Runs the proxy, returning once it's ready.
    fn run(self: *Running, arena: Allocator, sidecar: *const Sidecar, diag: *doup_docker.Diagnostics, reason: *[]const u8) !void {
        const docker = self.docker;
        self.network_id = docker.createNetwork(.{
            .name = self.network,
            .internal = true,
            .labels = &.{managed_label},
            // Otherwise the host has an address on the network & the container could reach its services directly.
            .options = &.{
                .{ .name = "com.docker.network.bridge.gateway_mode_ipv4", .value = "isolated" },
                .{ .name = "com.docker.network.bridge.gateway_mode_ipv6", .value = "isolated" },
            },
        }, diag) catch |err| return dockerFailed(arena, err, diag, reason);

        if (!(docker.imageExists(sidecar.image, diag) catch |err| return dockerFailed(arena, err, diag, reason))) {
            docker.pullImage(sidecar.image, diag) catch |err| return dockerFailed(arena, err, diag, reason);
        }

        const cache_mounts: []const doup_docker.Mount = if (sidecar.cache) |cache| &.{.{ .source = cache.dir, .target = doup_proxy.cache_dir }} else &.{};
        // As the cache's owner, so what it writes there stays theirs.
        const user = if (sidecar.cache) |cache| try tmp_dir.owner(arena, cache.dir) else null;
        self.container = docker.createContainer(.{
            .image = sidecar.image,
            .labels = &.{managed_label},
            .user = user orelse "65534:65534",
            .mounts = cache_mounts,
            .network = self.network,
            .network_aliases = &.{doup_proxy.proxy_alias},
            .open_stdin = true,
            .hardened = true,
        }, diag) catch |err| return dockerFailed(arena, err, diag, reason);
        const id = self.container.?;
        // Its route to the internet.
        docker.connectNetwork("bridge", id, diag) catch |err| return dockerFailed(arena, err, diag, reason);
        self.attach = docker.attach(id, true, diag) catch |err| return dockerFailed(arena, err, diag, reason);
        docker.startContainer(id, diag) catch |err| return dockerFailed(arena, err, diag, reason);
        self.events = try self.io.concurrent(readEvents, .{self});

        const address = (docker.containerAddress(arena, id, self.network, diag) catch |err| return dockerFailed(arena, err, diag, reason)) orelse {
            reason.* = "the proxy has no address on its network";
            return error.ProxyFailed;
        };

        // The config holds secrets, so it only ever goes over stdin, never in the env or args.
        const config: spec.ProxyConfig = .{
            .listen_address = address,
            .session = sidecar.session,
            .cache = if (sidecar.cache) |cache| cache.options else null,
            .id_token = sidecar.id_token,
        };
        const line = try std.json.Stringify.valueAlloc(arena, config, .{});
        const stdin = self.attach.?.stdin();
        stdin.writeAll(line) catch return failed(reason, "failed to write the proxy's config");
        stdin.writeByte('\n') catch return failed(reason, "failed to write the proxy's config");
        stdin.flush() catch return failed(reason, "failed to write the proxy's config");

        try self.waitReady(reason, arena);
    }

    fn waitReady(self: *Running, reason: *[]const u8, arena: Allocator) !void {
        const Raced = union(enum) { ready: Io.Cancelable!void, slept: Io.Cancelable!void };
        var buffer: [2]Raced = undefined;
        var select: Io.Select(Raced) = .init(self.io, &buffer);
        defer select.cancelDiscard();
        const waited = blk: {
            select.concurrent(.ready, Io.Event.wait, .{ &self.ready, self.io }) catch {
                try self.ready.wait(self.io);
                break :blk Raced{ .ready = {} };
            };
            select.concurrent(.slept, Io.sleep, .{ self.io, start_timeout, .awake }) catch |err|
                log.debug("the proxy of {s} has no start timeout: {t}", .{ self.network, err });
            break :blk try select.await();
        };
        switch (waited) {
            .ready => |r| try r,
            .slept => return failed(reason, "timed out starting the proxy"),
        }
        switch (self.ready_result) {
            .pending => unreachable,
            .failed => |message| {
                reason.* = try std.fmt.allocPrint(arena, "the proxy did not start: {s}", .{message});
                return error.ProxyFailed;
            },
            .ca => |ca| {
                var atomic = try Io.Dir.cwd().createFileAtomic(self.io, self.ca_path, .{ .replace = true, .permissions = tmp_dir.readable_by_all_file });
                defer atomic.deinit(self.io);
                try atomic.file.writeStreamingAll(self.io, ca);
                try atomic.replace(self.io);
            },
        }
    }

    /// Reads the proxy's events: its CA certificate (or why it failed) once it's ready, then its logs.
    fn readEvents(self: *Running) void {
        defer self.setReady(.{ .failed = self.gpa.dupe(u8, "it exited before it was ready") catch "" });
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.gpa);
        const in = self.attach.?.output();
        while (doup_docker.frames.next(in) catch null) |header| {
            const offset = line.items.len;
            line.ensureUnusedCapacity(self.gpa, header.len) catch return;
            line.items.len += header.len;
            in.readSliceAll(line.items[offset..]) catch return;
            if (header.stream == .stderr) {
                var it = std.mem.tokenizeScalar(u8, line.items[offset..], '\n');
                while (it.next()) |text| log.debug("plugin={s} proxy: {s}", .{ self.plugin, text });
                line.items.len = offset;
                continue;
            }
            while (std.mem.findScalar(u8, line.items, '\n')) |end| {
                self.handleEvent(line.items[0..end]);
                line.replaceRangeAssumeCapacity(0, end + 1, &.{});
            }
        }
    }

    fn handleEvent(self: *Running, text: []const u8) void {
        var arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const event = std.json.parseFromSliceLeaky(spec.ProxyEvent, arena.allocator(), text, .{ .ignore_unknown_fields = true }) catch {
            log.debug("plugin={s} proxy: {s}", .{ self.plugin, std.mem.trimEnd(u8, text, "\r") });
            return;
        };
        switch (event) {
            .ready => |ready| self.setReady(.{ .ca = self.gpa.dupe(u8, ready.ca_cert_pem) catch return }),
            .log => |entry| doup_proxy.session.trace(self.plugin, entry),
            .@"error" => |err| {
                if (self.ready.isSet()) {
                    log.warn("plugin={s} the proxy failed: {s}", .{ self.plugin, err.message });
                } else self.setReady(.{ .failed = self.gpa.dupe(u8, err.message) catch return });
            },
        }
    }

    fn setReady(self: *Running, result: @FieldType(Running, "ready_result")) void {
        if (self.ready.isSet()) {
            switch (result) {
                .ca, .failed => |owned| if (owned.len > 0) self.gpa.free(owned),
                .pending => {},
            }
            return;
        }
        self.ready_result = result;
        self.ready.set(self.io);
    }

    /// Stops & removes the proxy & its network, & deletes its CA, even when the task has been canceled. Never fails,
    /// what can't be removed is logged.
    pub fn stop(self: *Running) void {
        const gpa = self.gpa;
        // `self` is destroyed before this is restored.
        const io = self.io;
        const protection = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(protection);
        if (self.attach) |attach| attach.closeStdin();
        if (self.container) |id| {
            self.docker.removeContainer(id, null) catch |err| log.warn("failed to remove the proxy container {s}: {t}", .{ id, err });
            gpa.free(id);
        }
        if (self.events) |*events| events.await(self.io);
        if (self.attach) |attach| attach.close();
        if (self.network_id) |id| {
            self.docker.removeNetwork(id, null) catch |err| log.warn("failed to remove the plugin network {s}: {t}", .{ self.network, err });
            gpa.free(id);
        }
        switch (self.ready_result) {
            .ca, .failed => |owned| if (owned.len > 0) gpa.free(owned),
            .pending => {},
        }
        self.ca_dir.deinit(gpa, self.io);
        gpa.free(self.ca_path);
        gpa.free(self.network);
        gpa.destroy(self);
    }
};

/// Whether the Docker Engine is new enough, checked once per process.
var docker_checked: std.atomic.Value(bool) = .init(false);

fn checkDockerVersion(arena: Allocator, docker: *doup_docker.Docker, reason: *[]const u8) !void {
    if (docker_checked.load(.acquire)) return;
    const version = docker.version(arena, null) catch |err| {
        reason.* = try std.fmt.allocPrint(arena, "failed to get the docker version: {t}", .{err});
        return error.ProxyFailed;
    };
    const major = version.major() orelse 0;
    if (major < min_docker_major) {
        reason.* = try std.fmt.allocPrint(arena, "Docker Engine {d} or newer is needed to isolate plugin containers from the host, found {s}", .{ min_docker_major, version.version });
        return error.ProxyFailed;
    }
    docker_checked.store(true, .release);
}

fn dockerFailed(arena: Allocator, err: anyerror, diag: *doup_docker.Diagnostics, reason: *[]const u8) anyerror {
    if (err == error.OutOfMemory or err == error.Canceled) return err;
    reason.* = std.fmt.allocPrint(arena, "{f}", .{diag.*}) catch "docker failed";
    return error.ProxyFailed;
}

fn failed(reason: *[]const u8, message: []const u8) error{ProxyFailed} {
    reason.* = message;
    return error.ProxyFailed;
}
