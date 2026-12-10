//! Where a package is & how to get it: an OCI registry (through oci.zig) or a local dir, as wasm-pkg-client's two
//! backends that doup supports.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const oci = @import("oci");
const semver = @import("semver");
const config_mod = @import("config.zig");
const Config = config_mod.Config;
const Metadata = config_mod.Metadata;
const credentials = @import("credentials.zig");
const cache_mod = @import("cache.zig");
const Digest = cache_mod.Digest;

const log = std.log.scoped(.doup_wkg);

/// A package name, eg: `doup:ecosystem-plugin-cargo`.
pub const PackageName = struct {
    namespace: []const u8,
    name: []const u8,

    /// Parses `namespace:name`, where both are lower case kebab case (eg: `ecosystem-plugin-cargo`).
    pub fn parse(text: []const u8) error{InvalidReference}!PackageName {
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidReference;
        const self: PackageName = .{ .namespace = text[0..colon], .name = text[colon + 1 ..] };
        if (!isLabel(self.namespace) or !isLabel(self.name)) return error.InvalidReference;
        return self;
    }

    fn isLabel(label: []const u8) bool {
        if (label.len == 0 or label[0] == '-' or label[label.len - 1] == '-') return false;
        for (label) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
        return true;
    }
};

/// A published version.
pub const VersionInfo = struct {
    /// As published, eg: `0.1.0`.
    version: []const u8,
    yanked: bool = false,
};

/// Where a package comes from, see `resolve`.
pub const Source = union(enum) {
    oci: Oci,
    /// A local registry's root dir, with packages at `<root>/<namespace>/<name>/<version>.wasm`.
    local: []const u8,

    pub const Oci = struct {
        /// The OCI registry, eg: `ghcr.io`.
        registry: []const u8,
        /// What the package's repository starts with, eg: `brad-jones/`.
        prefix: []const u8,
        auth: credentials.Auth,
        protocol: oci.client.ClientProtocol,
    };

    /// The registry, for messages.
    pub fn name(self: Source) []const u8 {
        return switch (self) {
            .oci => |o| o.registry,
            .local => |root| root,
        };
    }
};

pub const ResolveError = error{ OutOfMemory, Canceled, NoRegistry, UnsupportedProtocol, InvalidConfig };

/// Fetches a registry's metadata, see `Metadata`. `null` when it has none.
pub const MetadataFetcher = struct {
    context: ?*anyopaque,
    fetch: *const fn (context: ?*anyopaque, arena: Allocator, registry: []const u8) ?Metadata,
};

/// Where `package`'s releases come from under `config`, allocated with `arena`. `reason` is set to why it can't be.
pub fn resolve(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    config: *const Config,
    package: PackageName,
    fetcher: MetadataFetcher,
    reason: *[]const u8,
) ResolveError!Source {
    const mapping = config.resolve(package.namespace) orelse return error.NoRegistry;
    const registry_config = config.registryConfig(mapping.registry);
    const configured_backend = registry_config.backend();
    const local_backend = configured_backend != null and std.mem.eql(u8, configured_backend.?, "local");
    const metadata: Metadata = mapping.metadata orelse if (local_backend) .{} else fetcher.fetch(fetcher.context, arena, mapping.registry) orelse .{};

    const backend = configured_backend orelse blk: {
        const preferred = metadata.protocol() orelse break :blk "oci";
        // Only the user's own config may point at a local dir.
        if (std.mem.eql(u8, preferred, "local")) {
            reason.* = "registry metadata may not use the local protocol";
            return error.InvalidConfig;
        }
        break :blk preferred;
    };
    if (std.mem.eql(u8, backend, "local")) {
        return .{ .local = registry_config.local_root orelse {
            reason.* = "a local registry needs a root";
            return error.InvalidConfig;
        } };
    }
    if (!std.mem.eql(u8, backend, "oci")) {
        reason.* = try std.fmt.allocPrint(arena, "its protocol is {s}", .{backend});
        return error.UnsupportedProtocol;
    }
    const registry = metadata.oci_registry orelse mapping.registry;
    const protocol: oci.client.ClientProtocol = if (registry_config.oci_protocol) |p|
        if (std.mem.eql(u8, p, "http")) .http else .https
    else
        .https;
    return .{ .oci = .{
        .registry = registry,
        .prefix = metadata.oci_namespace_prefix orelse "",
        .auth = try credentials.find(arena, io, env, registry, registry_config.oci_auth),
        .protocol = protocol,
    } };
}

/// Fetches `https://<registry>/.well-known/wasm-pkg/registry.json` (plain HTTP for `localhost` & `127.0.0.1`), as
/// wasm-pkg-client does. Any failure is logged & treated as no metadata, falling back to OCI at the registry itself.
pub fn fetchMetadata(gpa: Allocator, io: Io, arena: Allocator, registry: []const u8) ?Metadata {
    const host = if (std.mem.findScalarLast(u8, registry, ':')) |colon| registry[0..colon] else registry;
    const scheme = if (std.mem.eql(u8, host, "localhost") or std.mem.eql(u8, host, "127.0.0.1")) "http" else "https";
    const url = std.fmt.allocPrint(arena, "{s}://{s}/.well-known/wasm-pkg/registry.json", .{ scheme, registry }) catch return null;
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var body: Io.Writer.Allocating = .init(arena);
    const result = client.fetch(.{ .location = .{ .url = url }, .response_writer = &body.writer }) catch |err| {
        log.warn("failed to fetch the metadata of registry '{s}': {t}", .{ registry, err });
        return null;
    };
    if (result.status == .not_found) return null;
    if (result.status.class() != .success) {
        log.warn("failed to fetch the metadata of registry '{s}': {d}", .{ registry, @backingInt(result.status) });
        return null;
    }
    return Metadata.parseJson(arena, body.written()) catch |err| {
        log.warn("the metadata of registry '{s}' is invalid: {t}", .{ registry, err });
        return null;
    };
}

/// Operations on a `Source`, mapping their failures to `Failure`s.
pub const Failure = error{ OutOfMemory, Canceled, PackageNotFound, Registry, Download };

/// Every version of `package` published at `source`, allocated with `arena`. Tags that aren't semver (eg: signature
/// tags) are skipped. `cause` is set to the underlying error of a failure.
pub fn listVersions(arena: Allocator, io: Io, source: Source, package: PackageName, cause: *anyerror) Failure![]VersionInfo {
    var versions: std.ArrayList(VersionInfo) = .empty;
    switch (source) {
        .local => |root| {
            const dir_path = try std.fs.path.join(arena, &.{ root, package.namespace, package.name });
            var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
                error.FileNotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Registry),
            };
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch |err| return failed(cause, err, error.Registry)) |entry| {
                if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".wasm")) continue;
                const version = entry.name[0 .. entry.name.len - ".wasm".len];
                _ = semver.Version.parse(version, .{}) catch continue;
                try versions.append(arena, .{ .version = try arena.dupe(u8, version) });
            }
        },
        .oci => |o| {
            var client = oci.client.Client.init(arena, .{ .protocol = o.protocol, .user_agent = "doup" });
            defer client.deinit();
            const reference = try ociReference(arena, o, package, null);
            const tags = client.listTags(io, reference, o.auth, null, null) catch |err| switch (err) {
                error.NotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Registry),
            };
            for (tags) |tag| {
                _ = semver.Version.parse(tag, .{}) catch {
                    if (!std.mem.startsWith(u8, tag, "sha256-")) log.debug("ignoring the tag '{s}' of {s}:{s}, it isn't a version", .{ tag, package.namespace, package.name });
                    continue;
                };
                try versions.append(arena, .{ .version = tag });
            }
        },
    }
    return versions.items;
}

/// The digest of `version`'s content.
pub fn releaseDigest(arena: Allocator, io: Io, source: Source, package: PackageName, version: []const u8, cause: *anyerror) Failure!Digest {
    switch (source) {
        .local => |root| {
            const path = try localPath(arena, root, package, version);
            const bytes = Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
                error.FileNotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Registry),
            };
            return Digest.ofBytes(bytes);
        },
        .oci => |o| {
            var client = oci.client.Client.init(arena, .{ .protocol = o.protocol, .user_agent = "doup" });
            defer client.deinit();
            const reference = try ociReference(arena, o, package, version);
            var pulled = client.pullManifest(io, reference, o.auth) catch |err| switch (err) {
                error.NotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Registry),
            };
            defer pulled.deinit();
            const manifest = switch (pulled.manifest) {
                .manifest => |m| m,
                .index => return failed(cause, error.UnexpectedImageIndex, error.Registry),
            };
            if (manifest.layers.len == 0) return failed(cause, error.ManifestHasNoLayers, error.Registry);
            return Digest.parse(manifest.layers[0].digest) catch failed(cause, error.InvalidDigest, error.Registry);
        },
    }
}

/// Streams the content with `digest` of `package` into `sink`, failing with `Download` if it's larger than `max_size`.
/// The sink verifies the digest.
pub fn download(
    arena: Allocator,
    io: Io,
    source: Source,
    package: PackageName,
    version: []const u8,
    digest: Digest,
    max_size: ?u64,
    sink: anytype,
    cause: *anyerror,
) Failure!void {
    var buffer: [64 * 1024]u8 = undefined;
    var total: u64 = 0;
    switch (source) {
        .local => |root| {
            const path = try localPath(arena, root, package, version);
            const file = Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Download),
            };
            defer file.close(io);
            var reader = file.reader(io, &.{});
            while (true) {
                const n = reader.interface.readSliceShort(&buffer) catch return failed(cause, reader.err orelse error.ReadFailed, error.Download);
                if (n == 0) break;
                total += n;
                if (max_size) |max| if (total > max) return failed(cause, error.LargerThanLocked, error.Download);
                sink.write(buffer[0..n]) catch |err| return failed(cause, err, error.Download);
            }
        },
        .oci => |o| {
            var client = oci.client.Client.init(arena, .{ .protocol = o.protocol, .user_agent = "doup" });
            defer client.deinit();
            const reference = try ociReference(arena, o, package, null);
            // oci.zig's blob fetch has two attempts, & both a 401 (to get a token) & a redirect (ghcr.io's blobs are on
            // a CDN) use one up, so the token is fetched first, leaving the second attempt for the redirect.
            if (client.auth(io, reference, o.auth, .pull)) |token| {
                if (token) |t| client.allocator.free(t);
            } else |err| return failed(cause, err, error.Download);
            var digest_buf: [80]u8 = undefined;
            const digest_text = std.fmt.bufPrint(&digest_buf, "{f}", .{digest}) catch @panic("a digest is 71 bytes");
            var result = client.pullBlobStream(io, reference, o.auth, digest_text) catch |err| switch (err) {
                error.NotFound => return error.PackageNotFound,
                else => return failed(cause, err, error.Download),
            };
            defer result.deinit();
            while (true) {
                const n = result.stream.read(&buffer) catch |err| return failed(cause, err, error.Download);
                if (n == 0) break;
                total += n;
                if (max_size) |max| if (total > max) return failed(cause, error.LargerThanLocked, error.Download);
                sink.write(buffer[0..n]) catch |err| return failed(cause, err, error.Download);
            }
            result.stream.finish() catch |err| return failed(cause, err, error.Download);
        },
    }
}

fn failed(cause: *anyerror, err: anyerror, failure: Failure) Failure {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    if (err == error.Canceled) return error.Canceled;
    cause.* = err;
    return failure;
}

fn localPath(arena: Allocator, root: []const u8, package: PackageName, version: []const u8) Allocator.Error![]u8 {
    const file = try std.fmt.allocPrint(arena, "{s}.wasm", .{version});
    return std.fs.path.join(arena, &.{ root, package.namespace, package.name, file });
}

/// `<registry>/<prefix><namespace>/<name>[:<version>]`, as wasm-pkg-client names a package in an OCI registry.
fn ociReference(arena: Allocator, source: Source.Oci, package: PackageName, version: ?[]const u8) Allocator.Error!oci.reference.Reference {
    return .{
        .registry = source.registry,
        .repository = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ source.prefix, package.namespace, package.name }),
        .tag = version orelse "latest",
    };
}

const testing = std.testing;

test "package names are namespace:name" {
    const name = try PackageName.parse("doup:ecosystem-plugin-cargo");
    try testing.expectEqualStrings("doup", name.namespace);
    try testing.expectEqualStrings("ecosystem-plugin-cargo", name.name);
    for ([_][]const u8{ "doup", ":x", "x:", "Doup:x", "a:b:c", "a:-b", "a b:c" }) |bad| {
        try testing.expectError(error.InvalidReference, PackageName.parse(bad));
    }
}

fn noMetadata(_: ?*anyopaque, _: Allocator, _: []const u8) ?Metadata {
    return null;
}

fn wargMetadata(_: ?*anyopaque, _: Allocator, _: []const u8) ?Metadata {
    return .{ .preferred_protocol = "warg" };
}

test "packages resolve to their namespace's registry" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("DOCKER_CONFIG", "/does/not/exist");
    var config: Config = try .init(testing.allocator);
    defer config.deinit();
    try config.mergeToml(config_mod.builtin_toml ++
        \\
        \\[namespace_registries]
        \\plain = "example.com"
        \\test = "local.test"
        \\[registry."local.test".local]
        \\root = "/tmp/registry"
        \\[registry."ghcr.io".oci]
        \\protocol = "http"
    , "test", null);
    var reason: []const u8 = "";
    const none: MetadataFetcher = .{ .context = null, .fetch = noMetadata };

    const doup = (try resolve(a, testing.io, &env, &config, try .parse("doup:cargo"), none, &reason)).oci;
    try testing.expectEqualStrings("ghcr.io", doup.registry);
    try testing.expectEqualStrings("brad-jones/", doup.prefix);
    try testing.expectEqual(credentials.Auth.anonymous, doup.auth);
    // The protocol is the registry's own, found by the mapping's name (`doup`), not the OCI registry's.
    try testing.expectEqual(oci.client.ClientProtocol.https, doup.protocol);
    try testing.expectEqualStrings("brad-jones/doup/cargo", (try ociReference(a, doup, try .parse("doup:cargo"), null)).repository);

    // Without metadata it's OCI at the registry itself.
    const plain = (try resolve(a, testing.io, &env, &config, try .parse("plain:x"), none, &reason)).oci;
    try testing.expectEqualStrings("example.com", plain.registry);
    try testing.expectEqualStrings("", plain.prefix);

    try testing.expectEqualStrings("/tmp/registry", (try resolve(a, testing.io, &env, &config, try .parse("test:x"), none, &reason)).local);
    try testing.expectError(error.NoRegistry, resolve(a, testing.io, &env, &config, try .parse("acme:x"), none, &reason));
    try testing.expectError(error.UnsupportedProtocol, resolve(a, testing.io, &env, &config, try .parse("plain:x"), .{ .context = null, .fetch = wargMetadata }, &reason));
}

test "local registries list, digest & stream their packages" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = buf[0..try tmp.dir.realPath(testing.io, &buf)];
    try tmp.dir.createDirPath(testing.io, "test/plugin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "test/plugin/0.1.0.wasm", .data = "hello" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "test/plugin/not-a-version.wasm", .data = "" });
    const source: Source = .{ .local = root };
    const package = try PackageName.parse("test:plugin");
    var cause: anyerror = error.Unexpected;

    const versions = try listVersions(a, testing.io, source, package, &cause);
    try testing.expectEqual(@as(usize, 1), versions.len);
    try testing.expectEqualStrings("0.1.0", versions[0].version);
    try testing.expectError(error.PackageNotFound, listVersions(a, testing.io, source, try .parse("test:other"), &cause));

    const digest = try releaseDigest(a, testing.io, source, package, "0.1.0", &cause);
    try testing.expect(digest.eql(Digest.ofBytes("hello")));

    const Sink = struct {
        out: std.ArrayList(u8) = .empty,
        fn write(self: *@This(), bytes: []const u8) !void {
            try self.out.appendSlice(testing.allocator, bytes);
        }
    };
    var sink: Sink = .{};
    defer sink.out.deinit(testing.allocator);
    try download(a, testing.io, source, package, "0.1.0", digest, 5, &sink, &cause);
    try testing.expectEqualStrings("hello", sink.out.items);
    try testing.expectError(error.Download, download(a, testing.io, source, package, "0.1.0", digest, 4, &sink, &cause));
    try testing.expectEqual(error.LargerThanLocked, cause);
}
