//! `Docker` against a real daemon: networks, containers, attach (with stdin), wait, logs & cleanup.
//!
//! Skipped when no daemon is reachable, or the `busybox` image can't be pulled.

const std = @import("std");
const testing = std.testing;
const doup_docker = @import("doup_docker");
const Docker = doup_docker.Docker;

const image = "docker.io/library/busybox:stable";
const label: doup_docker.Label = .{ .name = "dev.doup.test", .value = "doup_docker" };

/// A client for the local daemon with `image` present, or `SkipZigTest`.
fn connect() !Docker {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    var diag: doup_docker.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    var docker = Docker.connect(testing.allocator, testing.io, &env, &diag) catch {
        std.debug.print("skipped, docker is unavailable: {f}\n", .{diag});
        return error.SkipZigTest;
    };
    errdefer docker.deinit();
    if (!try docker.imageExists(image, null)) {
        docker.pullImage(image, &diag) catch {
            std.debug.print("skipped, {s} can't be pulled: {f}\n", .{ image, diag });
            return error.SkipZigTest;
        };
    }
    return docker;
}

fn randomName(buf: []u8, prefix: []const u8) []const u8 {
    var random: [6]u8 = undefined;
    testing.io.random(&random);
    return std.fmt.bufPrint(buf, "{s}{x}", .{ prefix, random }) catch @panic("buf is too small for the name");
}

test "a container runs with its mounts & env, its output is attached & its exit code waited for" {
    var docker = try connect();
    defer docker.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path_buf[0..try tmp.dir.realPath(testing.io, &path_buf)];
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "in.txt", .data = "from the host" });

    const id = try docker.createContainer(.{
        .image = image,
        .command = &.{ "sh", "-c", "cat /mnt/in.txt; echo \" $GREETING from $(pwd)\"; echo oops >&2; exit 3" },
        .env = &.{.{ .name = "GREETING", .value = "hello" }},
        .working_dir = "/tmp",
        .labels = &.{label},
        .mounts = &.{.{ .source = dir, .target = "/mnt", .read_only = true }},
        .network = "none",
    }, null);
    defer testing.allocator.free(id);
    defer docker.removeContainer(id, null) catch {};

    const attach = try docker.attach(id, false, null);
    defer attach.close();
    try docker.startContainer(id, null);
    var output: doup_docker.frames.Output = .{};
    defer output.deinit(testing.allocator);
    try doup_docker.frames.collect(attach.output(), testing.allocator, &output, null);
    try testing.expectEqualStrings("from the host hello from /tmp\n", output.stdout.items);
    try testing.expectEqualStrings("oops\n", output.stderr.items);
    try testing.expectEqual(@as(i64, 3), try docker.waitContainer(id, null));

    var logs: doup_docker.frames.Output = .{};
    defer logs.deinit(testing.allocator);
    try docker.containerLogs(id, &logs, null);
    try testing.expectEqualStrings(output.stdout.items, logs.stdout.items);

    try docker.removeContainer(id, null);
    var diag: doup_docker.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.NotFound, docker.removeContainer(id, &diag));
    try testing.expectEqual(@as(?u16, 404), diag.detail.status);
}

test "stdin is written to & closed through attach" {
    var docker = try connect();
    defer docker.deinit();
    const id = try docker.createContainer(.{
        .image = image,
        .command = &.{ "sh", "-c", "read line; echo \"got $line\"; cat" },
        .labels = &.{label},
        .network = "none",
        .open_stdin = true,
        .hardened = true,
    }, null);
    defer testing.allocator.free(id);
    defer docker.removeContainer(id, null) catch {};

    const attach = try docker.attach(id, true, null);
    defer attach.close();
    try docker.startContainer(id, null);
    try attach.stdin().writeAll("hello\nrest\n");
    try attach.stdin().flush();
    // `cat` only exits once stdin closes.
    attach.closeStdin();
    var output: doup_docker.frames.Output = .{};
    defer output.deinit(testing.allocator);
    try doup_docker.frames.collect(attach.output(), testing.allocator, &output, null);
    try testing.expectEqualStrings("got hello\nrest\n", output.stdout.items);
    try testing.expectEqual(@as(i64, 0), try docker.waitContainer(id, null));
}

test "containers join internal networks under an alias & get an address" {
    var docker = try connect();
    defer docker.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var name_buf: [64]u8 = undefined;
    const network_name = randomName(&name_buf, "doup-docker-test-");
    const network = try docker.createNetwork(.{ .name = network_name, .internal = true, .labels = &.{label} }, null);
    defer testing.allocator.free(network);
    var network_removed = false;
    defer if (!network_removed) docker.removeNetwork(network, null) catch {};

    const label_filter = try std.fmt.allocPrint(arena.allocator(), "{s}={s}", .{ label.name, label.value });
    const names = try docker.listNetworks(arena.allocator(), label_filter, null);
    var listed = false;
    for (names) |name| listed = listed or std.mem.eql(u8, name, network_name);
    try testing.expect(listed);

    const server = try docker.createContainer(.{
        .image = image,
        .command = &.{ "sleep", "30" },
        .labels = &.{label},
        .network = network_name,
        .network_aliases = &.{"the-server"},
    }, null);
    defer testing.allocator.free(server);
    defer docker.removeContainer(server, null) catch {};
    try docker.startContainer(server, null);
    const address = (try docker.containerAddress(arena.allocator(), server, network_name, null)).?;
    _ = try std.Io.net.IpAddress.parse(address, 0);

    // A second container on the same network resolves the alias to that address.
    const client = try docker.createContainer(.{
        .image = image,
        .command = &.{ "ping", "-c1", "-W1", "the-server" },
        .labels = &.{label},
        .network = network_name,
    }, null);
    defer testing.allocator.free(client);
    defer docker.removeContainer(client, null) catch {};
    const attach = try docker.attach(client, false, null);
    defer attach.close();
    try docker.startContainer(client, null);
    var output: doup_docker.frames.Output = .{};
    defer output.deinit(testing.allocator);
    try doup_docker.frames.collect(attach.output(), testing.allocator, &output, null);
    try testing.expect(std.mem.indexOf(u8, output.stdout.items, address) != null);

    try docker.removeContainer(client, null);
    try docker.removeContainer(server, null);
    try docker.removeNetwork(network, null);
    network_removed = true;
    try testing.expectError(error.NotFound, docker.removeNetwork(network, null));
}

test "the daemon's version & missing images" {
    var docker = try connect();
    defer docker.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const version = try docker.version(arena.allocator(), null);
    try testing.expect(version.major() != null);
    try testing.expect(version.api_version.len > 0);
    try testing.expect(!try docker.imageExists("doup.invalid/does-not-exist:never", null));

    var diag: doup_docker.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    if (docker.pullImage("doup.invalid/does-not-exist:never", &diag)) |_| return error.TestUnexpectedResult else |_| {}
    try testing.expect(diag.detail.message != null);
}
