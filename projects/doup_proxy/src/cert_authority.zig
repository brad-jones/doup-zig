//! A throwaway certificate authority that lives only in the sidecar proxy, used to mint a certificate for every host a
//! plugin connects to. Only the CA's certificate ever leaves the process.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const tls = @import("tls");
const x509 = @import("x509.zig");
const rules = @import("rules.zig");

const day_s: i64 = 24 * 60 * 60;
const leaf_lifetime_s: i64 = 7 * day_s;
const max_leaves = 1000;

pub const Error = error{
    /// The host can't be put in a certificate, eg: it has a character a DNS name can't.
    InvalidHost,
    OutOfMemory,
    /// Minting the certificate or loading it into a TLS identity failed.
    MintFailed,
};

/// See the module docs. Safe to use from many threads at once.
pub const CertAuthority = struct {
    gpa: Allocator,
    io: Io,
    key: x509.KeyPair,
    name: x509.Name,
    key_id: [20]u8,
    cert_pem: []u8,
    /// One key for every leaf is enough, they're all only trusted through the CA.
    leaf_key: x509.KeyPair,
    leaf_key_pem: []u8,
    mutex: Io.Mutex = .init,
    leaves: std.StringHashMapUnmanaged(*Leaf) = .empty,
    /// Least recently used first.
    order: std.ArrayList(*Leaf) = .empty,

    /// A host's certificate (chained to the CA) & key, to serve TLS with, see `acquire`.
    pub const Leaf = struct {
        /// The CA's reference while it remembers the leaf, plus one for every `acquire`.
        refs: usize,
        host: []u8,
        /// Unix seconds.
        expires: i64,
        identity: tls.config.CertKeyPair,
    };

    /// Creates a new CA, valid for a year. Free it with `deinit`.
    pub fn init(gpa: Allocator, io: Io) !*CertAuthority {
        const self = try gpa.create(CertAuthority);
        errdefer gpa.destroy(self);
        const now = std.Io.Clock.real.now(io).toSeconds();
        const key: x509.KeyPair = .generate(io);

        var suffix: [2]u8 = undefined;
        io.random(&suffix);
        const common_name = try std.fmt.allocPrint(gpa, "doup proxy CA {x}", .{suffix});
        errdefer gpa.free(common_name);
        const name: x509.Name = .{ .common_name = common_name, .organization = "doup" };
        const der = try x509.create(gpa, .{
            .serial = serial(io),
            .subject = name,
            .issuer = name,
            .not_before = now - day_s,
            .not_after = now + 365 * day_s,
            .public_key = key.public_key,
            .is_ca = true,
        }, key);
        defer gpa.free(der);
        const cert_pem = try x509.pem(gpa, "CERTIFICATE", der);
        errdefer gpa.free(cert_pem);

        const leaf_key: x509.KeyPair = .generate(io);
        const leaf_key_der = try x509.privateKeyDer(gpa, leaf_key);
        defer {
            std.crypto.secureZero(u8, leaf_key_der);
            gpa.free(leaf_key_der);
        }
        self.* = .{
            .gpa = gpa,
            .io = io,
            .key = key,
            .name = name,
            .key_id = x509.keyId(key.public_key),
            .cert_pem = cert_pem,
            .leaf_key = leaf_key,
            .leaf_key_pem = try x509.pem(gpa, "EC PRIVATE KEY", leaf_key_der),
        };
        return self;
    }

    /// Asserts no leaf is still acquired.
    pub fn deinit(self: *CertAuthority) void {
        for (self.order.items) |leaf| {
            std.debug.assert(leaf.refs == 1);
            self.free(leaf);
        }
        self.order.deinit(self.gpa);
        self.leaves.deinit(self.gpa);
        std.crypto.secureZero(u8, self.leaf_key_pem);
        self.gpa.free(self.leaf_key_pem);
        self.gpa.free(self.cert_pem);
        self.gpa.free(self.name.common_name);
        self.gpa.destroy(self);
    }

    /// The CA's certificate, which plugins must trust, as PEM.
    pub fn certPem(self: *const CertAuthority) []const u8 {
        return self.cert_pem;
    }

    /// The leaf for `host`, minted on first use & reused until it's close to expiring. Give it back with `release`.
    pub fn acquire(self: *CertAuthority, host: []const u8) Error!*Leaf {
        const normalized = try rules.normalizeHostAlloc(self.gpa, host);
        defer self.gpa.free(normalized);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const now = std.Io.Clock.real.now(self.io).toSeconds();
        if (self.leaves.get(normalized)) |leaf| {
            if (leaf.expires > now + day_s) {
                leaf.refs += 1;
                self.forgetOrder(leaf);
                self.order.appendAssumeCapacity(leaf);
                return leaf;
            }
            _ = self.leaves.remove(leaf.host);
            self.forgetOrder(leaf);
            self.unref(leaf);
        }

        const leaf = try self.mint(normalized, now);
        errdefer self.free(leaf);
        try self.order.ensureUnusedCapacity(self.gpa, 1);
        try self.leaves.put(self.gpa, leaf.host, leaf);
        self.order.appendAssumeCapacity(leaf);
        while (self.order.items.len > max_leaves) {
            const oldest = self.order.orderedRemove(0);
            _ = self.leaves.remove(oldest.host);
            self.unref(oldest);
        }
        return leaf;
    }

    pub fn release(self: *CertAuthority, leaf: *Leaf) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.unref(leaf);
    }

    fn mint(self: *CertAuthority, host: []const u8, now: i64) Error!*Leaf {
        const target: x509.Host = if (rules.Ip.parse(host)) |ip| .{ .ip = ip } else blk: {
            if (host.len == 0) return error.InvalidHost;
            for (host) |b| {
                if (!std.ascii.isAlphanumeric(b) and b != '.' and b != '-' and b != '_') return error.InvalidHost;
            }
            break :blk .{ .dns = host };
        };
        const plain = host.len <= 64 and std.mem.indexOfAny(u8, host, ",=+<>#;\"\\") == null;
        const expires = now + leaf_lifetime_s;
        const der = x509.create(self.gpa, .{
            .serial = serial(self.io),
            .subject = .{ .common_name = if (plain) host else "doup proxy" },
            .issuer = self.name,
            .not_before = now - day_s,
            .not_after = expires,
            .public_key = self.leaf_key.public_key,
            .issuer_key_id = self.key_id,
            .host = target,
        }, self.key) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else error.MintFailed;
        defer self.gpa.free(der);
        const leaf_pem = try x509.pem(self.gpa, "CERTIFICATE", der);
        defer self.gpa.free(leaf_pem);
        const chain = try std.mem.concat(self.gpa, u8, &.{ leaf_pem, self.cert_pem });
        defer self.gpa.free(chain);

        const leaf = try self.gpa.create(Leaf);
        errdefer self.gpa.destroy(leaf);
        const owned_host = try self.gpa.dupe(u8, host);
        errdefer self.gpa.free(owned_host);
        leaf.* = .{
            .refs = 2,
            .host = owned_host,
            .expires = expires,
            .identity = tls.config.CertKeyPair.fromSlice(self.gpa, self.io, chain, self.leaf_key_pem) catch |err|
                return if (err == error.OutOfMemory) error.OutOfMemory else error.MintFailed,
        };
        return leaf;
    }

    fn forgetOrder(self: *CertAuthority, leaf: *Leaf) void {
        const index = std.mem.indexOfScalar(*Leaf, self.order.items, leaf) orelse return;
        _ = self.order.orderedRemove(index);
    }

    fn unref(self: *CertAuthority, leaf: *Leaf) void {
        leaf.refs -= 1;
        if (leaf.refs == 0) self.free(leaf);
    }

    fn free(self: *CertAuthority, leaf: *Leaf) void {
        leaf.identity.deinit(self.gpa);
        self.gpa.free(leaf.host);
        self.gpa.destroy(leaf);
    }
};

/// A random, positive serial number.
fn serial(io: Io) [16]u8 {
    var bytes: [16]u8 = undefined;
    io.random(&bytes);
    bytes[0] = (bytes[0] & 0x7f) | 0x01;
    return bytes;
}

const testing = std.testing;

test "leaves are minted once per host" {
    const ca: *CertAuthority = try .init(testing.allocator, testing.io);
    defer ca.deinit();
    try testing.expect(std.mem.startsWith(u8, ca.certPem(), "-----BEGIN CERTIFICATE-----"));
    const a = try ca.acquire("Example.com");
    defer ca.release(a);
    const b = try ca.acquire("example.com.");
    defer ca.release(b);
    try testing.expectEqual(a, b);
    const ip = try ca.acquire("127.0.0.1");
    defer ca.release(ip);
    try testing.expect(a != ip);
    ca.release(try ca.acquire("[::1]"));
    try testing.expectError(error.InvalidHost, ca.acquire("bad host"));
}

test "leaves verify against the ca" {
    const ca: *CertAuthority = try .init(testing.allocator, testing.io);
    defer ca.deinit();
    const leaf = try ca.acquire("api.example.com");
    defer ca.release(leaf);

    var bundle = try tls.config.cert.fromSlice(testing.allocator, testing.io, ca.certPem());
    defer bundle.deinit(testing.allocator);
    const now = std.Io.Clock.real.now(testing.io).toSeconds();
    const chain = leaf.identity.bundle.bytes.items;
    const leaf_cert = try (std.crypto.Certificate{ .buffer = chain, .index = 0 }).parse();
    try leaf_cert.verifyHostName("api.example.com");
    var it = bundle.map.valueIterator();
    const ca_cert = try (std.crypto.Certificate{ .buffer = bundle.bytes.items, .index = it.next().?.* }).parse();
    try leaf_cert.verify(ca_cert, now);
}

/// Serves one TLS connection with `leaf`, echoing what it reads.
fn echoOnce(server: *Io.net.Server, io: Io, leaf: *CertAuthority.Leaf) Io.Cancelable!void {
    const stream = server.accept(io) catch return;
    defer stream.close(io);
    var in_buf: [tls.input_buffer_len]u8 = undefined;
    var out_buf: [tls.output_buffer_len]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    var writer = stream.writer(io, &out_buf);
    const rng_source: std.Random.IoSource = .{ .io = io };
    var conn = tls.server(&reader.interface, &writer.interface, .{
        .rng = rng_source.interface(),
        .auth = &leaf.identity,
        .alpn_protocols = &.{"http/1.1"},
        .now = std.Io.Clock.real.now(io),
    }) catch return;
    var buf: [16]u8 = undefined;
    const n = conn.read(&buf) catch return;
    conn.writeAll(buf[0..n]) catch return;
    if (conn.close()) |_| {} else |_| {}
}

test "clients complete a tls 1.3 handshake with a leaf" {
    const io = testing.io;
    const ca: *CertAuthority = try .init(testing.allocator, io);
    defer ca.deinit();
    const leaf = try ca.acquire("localhost");
    defer ca.release(leaf);

    var address: Io.net.IpAddress = try .parse("127.0.0.1", 0);
    var server = try address.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var serving = try io.concurrent(echoOnce, .{ &server, io, leaf });
    defer serving.cancel(io) catch {};

    const stream = try server.socket.address.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var in_buf: [tls.input_buffer_len]u8 = undefined;
    var out_buf: [tls.output_buffer_len]u8 = undefined;
    var reader = stream.reader(io, &in_buf);
    var writer = stream.writer(io, &out_buf);
    var roots = try tls.config.cert.fromSlice(testing.allocator, io, ca.certPem());
    defer roots.deinit(testing.allocator);
    const rng_source: std.Random.IoSource = .{ .io = io };
    var conn = try tls.client(&reader.interface, &writer.interface, .{
        .rng = rng_source.interface(),
        .now = std.Io.Clock.real.now(io),
        .host = "localhost",
        .root_ca = roots,
        .alpn_protocols = &.{ "h2", "http/1.1" },
    });
    try testing.expectEqualStrings("http/1.1", conn.alpn_protocol.?);
    try conn.writeAll("ping");
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("ping", buf[0..try conn.read(&buf)]);
    try serving.await(io);
}
