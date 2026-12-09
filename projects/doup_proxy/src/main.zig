//! The sidecar proxy run beside every container a plugin runs, see `doup_proxy.spec.ProxyConfig` for how it's driven:
//! one line of JSON config on stdin, `ProxyEvent`s as lines of JSON on stdout, until stdin is closed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;

/// The longest config read from stdin.
const max_config = 16 * 1024 * 1024;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    var stdin_buf: [64 * 1024]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &stdin_buf);
    var stdout_buf: [16 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &stdout_buf);
    var events: Events = .{ .io = io, .out = &stdout.interface };
    var message: []const u8 = "";
    run(init.gpa, io, &stdin.interface, &events, doup_proxy.cache_dir, &message) catch |err| {
        events.emit(.{ .@"error" = .{ .message = if (message.len > 0) message else @errorName(err) } });
        init.gpa.free(message);
        return 1;
    };
    return 0;
}

/// Writes events to stdout, one line of JSON each. Safe to use from many threads at once.
const Events = struct {
    io: Io,
    out: *Io.Writer,
    mutex: Io.Mutex = .init,

    fn emit(self: *Events, event: spec.ProxyEvent) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        std.json.Stringify.value(event, .{}, self.out) catch return;
        self.out.writeAll("\n") catch return;
        self.out.flush() catch return;
    }

    fn sink(self: *Events) doup_proxy.session.LogSink {
        return .{ .ptr = self, .logFn = struct {
            fn logFn(ptr: ?*anyopaque, entry: spec.LogEntry) void {
                const events: *Events = @ptrCast(@alignCast(ptr.?));
                events.emit(.{ .log = entry });
            }
        }.logFn };
    }
};

/// Reads the config from `stdin`, emits `ready` once listening & serves until `stdin` is closed. On failure `message`
/// says why, allocated with `gpa` (it's only ever set when the process is about to exit).
fn run(gpa: Allocator, io: Io, stdin: *Io.Reader, events: *Events, cache_path: []const u8, message: *[]const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // The config holds secrets, so it only ever arrives on stdin, never in the env or args.
    var line: Io.Writer.Allocating = .init(a);
    _ = try stdin.streamDelimiterLimit(&line.writer, '\n', .limited(max_config));
    const config = std.json.parseFromSliceLeaky(spec.ProxyConfig, a, line.written(), .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
        message.* = try std.fmt.allocPrint(gpa, "invalid config: {t}", .{err});
        return error.InvalidConfig;
    };
    std.crypto.secureZero(u8, line.written());
    var address = Io.net.IpAddress.parse(config.listen_address, config.port) catch {
        message.* = try std.fmt.allocPrint(gpa, "invalid config: listen_address {s} is not an IP address", .{config.listen_address});
        return error.InvalidConfig;
    };

    const ca: *doup_proxy.CertAuthority = try .init(gpa, io);
    defer ca.deinit();
    const cache: ?*doup_proxy.ResponseCache = if (config.cache) |options|
        doup_proxy.ResponseCache.open(gpa, io, Io.Dir.cwd(), cache_path, options) catch |err| blk: {
            std.log.warn("the response cache is off, {s} can't be used: {t}", .{ cache_path, err });
            break :blk null;
        }
    else
        null;
    defer if (cache) |c| c.close();

    const upstream: *doup_proxy.Upstream = try .init(gpa, io, &.{});
    defer upstream.deinit();
    var system: doup_proxy.policy.SystemResolver = .{};
    var resolver: doup_proxy.policy.CachingResolver = .init(gpa, system.resolver(), doup_proxy.policy.dns_cache_ttl);
    defer resolver.deinit();
    var direct: doup_proxy.fetch.DirectFetch = .{ .upstream = upstream, .resolver = resolver.resolver() };
    var github: ?doup_proxy.oidc.GithubActions = if (config.id_token) |id_token| .{ .config = id_token, .fetch = direct.fetcher() } else null;

    var diag: doup_proxy.session.Diagnostic = .{};
    const session = doup_proxy.Session.create(gpa, io, config.session, .{
        .cache = cache,
        .resolver = resolver.resolver(),
        .upstream = upstream,
        .id_tokens = if (github) |*source| source.source() else null,
        .fetch = direct.fetcher(),
        .log = events.sink(),
    }, &diag) catch |err| {
        message.* = try gpa.dupe(u8, diag.message);
        return err;
    };
    defer session.destroy();

    var listener = try address.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    var server: doup_proxy.Server = .{ .gpa = gpa, .io = io, .session = session, .ca = ca };
    events.emit(.{ .ready = .{ .version = doup_proxy.version, .ca_cert_pem = ca.certPem() } });

    // Runs until the host closes stdin, so the proxy never outlives it.
    const Done = union(enum) {
        served: Io.net.Server.AcceptError!void,
        closed: Io.Cancelable!void,
    };
    var buffer: [2]Done = undefined;
    var select: Io.Select(Done) = .init(io, &buffer);
    defer select.cancelDiscard();
    try select.concurrent(.served, doup_proxy.Server.serve, .{ &server, &listener });
    try select.concurrent(.closed, waitForEnd, .{stdin});
    switch (try select.await()) {
        .served => |served| try served,
        .closed => {},
    }
}

fn waitForEnd(stdin: *Io.Reader) Io.Cancelable!void {
    // Failing to read stdin ends it just the same.
    if (stdin.discardRemaining()) |_| {} else |_| {}
}

const testing = std.testing;

fn testRun(config: []const u8, out: *Io.Writer.Allocating) !void {
    var stdin: Io.Reader = .fixed(config);
    var events: Events = .{ .io = testing.io, .out = &out.writer };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache_path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(cache_path);
    var message: []const u8 = "";
    defer testing.allocator.free(message);
    run(testing.allocator, testing.io, &stdin, &events, cache_path, &message) catch |err| {
        events.emit(.{ .@"error" = .{ .message = message } });
        return err;
    };
}

test "it is ready once listening & stops when stdin closes" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testRun("{\"listen_address\":\"127.0.0.1\",\"port\":0,\"session\":{\"id\":\"s\",\"cache\":true},\"cache\":{}}\n", &out);
    const event = try std.json.parseFromSlice(spec.ProxyEvent, testing.allocator, std.mem.trimEnd(u8, out.written(), "\n"), .{});
    defer event.deinit();
    try testing.expectEqualStrings(doup_proxy.version, event.value.ready.version);
    try testing.expect(std.mem.startsWith(u8, event.value.ready.ca_cert_pem, "-----BEGIN CERTIFICATE-----"));
}

test "invalid configs are reported" {
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidConfig, testRun("{\"session\":{}}\n", &out));
    try testing.expectEqualStrings("{\"error\":{\"message\":\"invalid config: MissingField\"}}\n", out.written());

    out.clearRetainingCapacity();
    try testing.expectError(error.InvalidRule, testRun("{\"listen_address\":\"127.0.0.1\",\"port\":0,\"session\":{\"id\":\"s\",\"allow\":[\"a b\"]}}", &out));
    try testing.expectEqualStrings("{\"error\":{\"message\":\"invalid network rule \\\"a b\\\": is not a host, IP address or CIDR range\"}}\n", out.written());
}
