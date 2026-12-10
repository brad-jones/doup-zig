//! A content addressed cache of downloaded packages, shared by every doup process on the machine.
//!
//! Packages are stored at `<root>/sha256/<hex>.wasm`. Every entry is re-hashed when it's used, so a corrupt one is
//! never used (it's deleted, so it's downloaded again), & written to a temp file that's renamed into place, so a
//! concurrent reader never sees half a file. wasm-pkg's own cache isn't used, as it writes in place, never re-checks
//! what it has cached & names files `sha256:<hex>`, which isn't a valid Windows file name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const known_folders = @import("known-folders");
const Sha256 = std.crypto.hash.sha2.Sha256;

const log = std.log.scoped(.doup_wkg);

/// Names doup's cache dir, plugins are cached in its `plugins` subdir.
pub const cache_dir_env = "DOUP_CACHE_DIR";

/// A sha256 content digest, eg: `sha256:2cf24dba...`.
pub const Digest = struct {
    hex: [64]u8,

    pub fn parse(text: []const u8) error{InvalidDigest}!Digest {
        const prefix = "sha256:";
        if (!std.mem.startsWith(u8, text, prefix) or text.len != prefix.len + 64) return error.InvalidDigest;
        // SAFETY: every byte is set by the loop below.
        var self: Digest = .{ .hex = undefined };
        for (text[prefix.len..], &self.hex) |c, *h| {
            if (!std.ascii.isHex(c)) return error.InvalidDigest;
            h.* = std.ascii.toLower(c);
        }
        return self;
    }

    pub fn ofHasher(hasher: *Sha256) Digest {
        return .{ .hex = std.fmt.bytesToHex(hasher.finalResult(), .lower) };
    }

    pub fn ofBytes(bytes: []const u8) Digest {
        var hasher: Sha256 = .init(.{});
        hasher.update(bytes);
        return ofHasher(&hasher);
    }

    pub fn eql(a: Digest, b: Digest) bool {
        return std.mem.eql(u8, &a.hex, &b.hex);
    }

    pub fn format(self: Digest, writer: *Io.Writer) Io.Writer.Error!void {
        try writer.print("sha256:{s}", .{&self.hex});
    }
};

/// A cached package.
pub const Cached = struct {
    /// Allocated with the allocator given to `PluginCache.get`.
    path: []u8,
    size: u64,
};

pub const PluginCache = struct {
    /// Borrowed.
    root: []const u8,

    /// `$DOUP_CACHE_DIR/plugins`, else `<the OS's cache dir>/doup/plugins`, eg: `~/.cache/doup/plugins`. `null` when
    /// there's neither.
    pub fn defaultRoot(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) !?[]u8 {
        if (env.get(cache_dir_env)) |dir| {
            if (dir.len > 0) return try std.fs.path.join(gpa, &.{ dir, "plugins" });
        }
        const cache = try known_folders.getPath(io, gpa, env, .cache) orelse return null;
        defer gpa.free(cache);
        return try std.fs.path.join(gpa, &.{ cache, "doup", "plugins" });
    }

    /// Where the content with `digest` is (or would be) cached.
    pub fn path(self: PluginCache, gpa: Allocator, digest: Digest) Allocator.Error![]u8 {
        const name = try std.fmt.allocPrint(gpa, "{s}.wasm", .{&digest.hex});
        defer gpa.free(name);
        return std.fs.path.join(gpa, &.{ self.root, "sha256", name });
    }

    /// The cached content with `digest`, re-hashed first. A corrupt entry is deleted & `null` returned.
    pub fn get(self: PluginCache, gpa: Allocator, io: Io, digest: Digest) !?Cached {
        const entry_path = try self.path(gpa, digest);
        errdefer gpa.free(entry_path);
        const file = Io.Dir.cwd().openFile(io, entry_path, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                gpa.free(entry_path);
                return null;
            },
            else => return err,
        };
        var hasher: Sha256 = .init(.{});
        var size: u64 = 0;
        {
            defer file.close(io);
            var buffer: [64 * 1024]u8 = undefined;
            var reader = file.reader(io, &buffer);
            while (true) {
                const chunk = reader.interface.peekGreedy(1) catch |err| switch (err) {
                    error.EndOfStream => break,
                    error.ReadFailed => return reader.err.?,
                };
                hasher.update(chunk);
                size += chunk.len;
                reader.interface.toss(chunk.len);
            }
        }
        const actual = Digest.ofHasher(&hasher);
        if (!actual.eql(digest)) {
            log.warn("discarding a corrupt cached plugin '{s}', expected {f} but it is {f}", .{ entry_path, digest, actual });
            try Io.Dir.cwd().deleteFile(io, entry_path);
            gpa.free(entry_path);
            return null;
        }
        return .{ .path = entry_path, .size = size };
    }

    /// Starts writing the content with `digest`, which only appears in the cache once `CacheWriter.finish`ed.
    pub fn writer(self: PluginCache, gpa: Allocator, io: Io, digest: Digest) !*CacheWriter {
        const entry_path = try self.path(gpa, digest);
        errdefer gpa.free(entry_path);
        const w = try gpa.create(CacheWriter);
        errdefer gpa.destroy(w);
        // SAFETY: the buffer is only read up to what the writer wrote into it.
        w.* = .{ .gpa = gpa, .io = io, .path = entry_path, .digest = digest, .atomic = undefined, .file_writer = undefined, .buffer = undefined };
        w.atomic = try Io.Dir.cwd().createFileAtomic(io, entry_path, .{ .replace = true, .make_path = true });
        w.file_writer = w.atomic.file.writer(io, &w.buffer);
        return w;
    }
};

/// Writes content into the cache, see `PluginCache.writer`. Either `finish` or `abort` it.
pub const CacheWriter = struct {
    gpa: Allocator,
    io: Io,
    path: []u8,
    digest: Digest,
    atomic: Io.File.Atomic,
    file_writer: Io.File.Writer,
    buffer: [64 * 1024]u8,
    hasher: Sha256 = .init(.{}),
    size: u64 = 0,

    pub fn write(self: *CacheWriter, chunk: []const u8) !void {
        self.hasher.update(chunk);
        self.size += chunk.len;
        self.file_writer.interface.writeAll(chunk) catch return self.file_writer.err.?;
    }

    /// Moves the content into place, returning its path in the cache (owned by the caller) & size. Fails with
    /// `DigestMismatch`, discarding it, when the content isn't what it was meant to be.
    pub fn finish(self: *CacheWriter) !Cached {
        defer self.destroy();
        errdefer self.gpa.free(self.path);
        if (!Digest.ofHasher(&self.hasher).eql(self.digest)) return error.DigestMismatch;
        self.file_writer.interface.flush() catch return self.file_writer.err.?;
        try self.atomic.file.sync(self.io);
        try self.atomic.replace(self.io);
        return .{ .path = self.path, .size = self.size };
    }

    /// Discards what was written.
    pub fn abort(self: *CacheWriter) void {
        self.gpa.free(self.path);
        self.destroy();
    }

    fn destroy(self: *CacheWriter) void {
        self.atomic.deinit(self.io);
        self.gpa.destroy(self);
    }
};

const testing = std.testing;

test "digests parse & format" {
    const digest = try Digest.parse("sha256:2CF24DBA5FB0A30E26E83B2AC5B9E29E1B161E5C1FA7425E73043362938B9824");
    try testing.expect(digest.eql(Digest.ofBytes("hello")));
    var buf: [80]u8 = undefined;
    try testing.expectEqualStrings("sha256:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824", try std.fmt.bufPrint(&buf, "{f}", .{digest}));
    for ([_][]const u8{ "", "not-a-digest", "sha256:abc", "sha512:2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824" }) |bad| {
        try testing.expectError(error.InvalidDigest, Digest.parse(bad));
    }
}

test "content is cached by digest & corrupt entries are discarded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const cache: PluginCache = .{ .root = buf[0..try tmp.dir.realPath(testing.io, &buf)] };
    const digest = Digest.ofBytes("hello");
    try testing.expectEqual(null, try cache.get(testing.allocator, testing.io, digest));

    const w = try cache.writer(testing.allocator, testing.io, digest);
    try w.write("hel");
    try w.write("lo");
    try testing.expectEqual(null, try cache.get(testing.allocator, testing.io, digest));
    const written = try w.finish();
    defer testing.allocator.free(written.path);
    try testing.expect(std.mem.endsWith(u8, written.path, "sha256" ++ std.fs.path.sep_str ++ "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824.wasm"));

    const cached = (try cache.get(testing.allocator, testing.io, digest)).?;
    defer testing.allocator.free(cached.path);
    try testing.expectEqualStrings(written.path, cached.path);
    try testing.expectEqual(@as(u64, 5), cached.size);

    try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = cached.path, .data = "tampered" });
    try testing.expectEqual(null, try cache.get(testing.allocator, testing.io, digest));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, cached.path, .{}));

    // Content that doesn't match its digest never makes it in.
    const bad = try cache.writer(testing.allocator, testing.io, digest);
    try bad.write("not hello");
    try testing.expectError(error.DigestMismatch, bad.finish());
    try testing.expectEqual(null, try cache.get(testing.allocator, testing.io, digest));

    const aborted = try cache.writer(testing.allocator, testing.io, digest);
    try aborted.write("hello");
    aborted.abort();
    try testing.expectEqual(null, try cache.get(testing.allocator, testing.io, digest));
}

test "the default root is under DOUP_CACHE_DIR" {
    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put(cache_dir_env, "/tmp/doup-cache");
    const root = (try PluginCache.defaultRoot(testing.allocator, testing.io, &env)).?;
    defer testing.allocator.free(root);
    try testing.expectEqualStrings("/tmp/doup-cache" ++ std.fs.path.sep_str ++ "plugins", root);
}
