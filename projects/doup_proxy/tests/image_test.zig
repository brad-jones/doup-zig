//! Smoke tests the proxy's image, as a plugin host would run it: config on stdin, events on stdout, until stdin closes.
//!
//! Skipped unless `DOUP_TEST_PROXY_IMAGE` names the image, eg: `task test:proxy:image` builds it & sets it. Needs docker,
//! but not the network: it only checks what the proxy decides itself.

const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const doup_proxy = @import("doup_proxy");
const spec = doup_proxy.spec;
const support = @import("support/http.zig");

test "the image proxies as configured over stdin & stops when it closes" {
    const io = testing.io;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const image = testing.environ.getAlloc(a, "DOUP_TEST_PROXY_IMAGE") catch return error.SkipZigTest;
    if (image.len == 0) return error.SkipZigTest;

    var suffix: [4]u8 = undefined;
    io.random(&suffix);
    const name = try std.fmt.allocPrint(a, "doup-proxy-test-{x}", .{suffix});
    var child = try std.process.spawn(io, .{
        .argv = &.{ "docker", "run", "-i", "--rm", "--name", name, "--publish", "127.0.0.1::3128", image },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .inherit,
    });
    defer child.kill(io);

    // The config holds secrets, so only ever arrives on stdin.
    const config = try std.json.Stringify.valueAlloc(a, spec.ProxyConfig{
        .listen_address = "0.0.0.0",
        .session = .{ .id = "smoke", .allow = &.{"example.com"} },
    }, .{});
    var stdin_writer = child.stdin.?.writerStreaming(io, &.{});
    try stdin_writer.interface.print("{s}\n", .{config});

    var stdout_buf: [64 * 1024]u8 = undefined;
    var stdout = child.stdout.?.readerStreaming(io, &stdout_buf);
    const ready = try std.json.parseFromSliceLeaky(spec.ProxyEvent, a, (try stdout.interface.takeDelimiter('\n')).?, .{ .allocate = .alloc_always });
    try testing.expectEqualStrings(doup_proxy.version, ready.ready.version);
    const ca_pem = ready.ready.ca_cert_pem;

    const port = try std.process.run(a, io, .{ .argv = &.{ "docker", "port", name, "3128/tcp" } });
    const published = std.mem.trim(u8, port.stdout, " \r\n");
    const colon = std.mem.lastIndexOfScalar(u8, published, ':').?;
    const address: Io.net.IpAddress = try .parse(published[0..colon], try std.fmt.parseInt(u16, published[colon + 1 ..], 10));

    // A destination outside the allow list is refused, & logged.
    const plain = try support.Client.open(io, a, address);
    defer plain.close();
    const refused = try plain.request("GET", "http://10.0.0.1/", &.{.{ .name = "host", .value = "10.0.0.1" }});
    try testing.expectEqual(@as(u16, 403), refused.status);
    try testing.expectEqualStrings("10.0.0.1:80 is not in the allow list", refused.headers.get("x-doup-reason").?);
    const logged = try std.json.parseFromSliceLeaky(spec.ProxyEvent, a, (try stdout.interface.takeDelimiter('\n')).?, .{ .allocate = .alloc_always });
    try testing.expectEqual(spec.Decision.denied, logged.log.decision);
    try testing.expectEqualStrings("http://10.0.0.1/", logged.log.url);

    // HTTPS to an allowed host is intercepted with a certificate from the CA it gave.
    const tunnel = try support.Client.open(io, a, address);
    defer tunnel.close();
    try testing.expectEqual(@as(u16, 200), (try tunnel.connect("example.com:443")).status);
    try testing.expectEqualStrings("http/1.1", (try tunnel.tunnel("example.com", ca_pem, &.{ "h2", "http/1.1" })).?);

    child.stdin.?.close(io);
    child.stdin = null;
    const term = try child.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
}
