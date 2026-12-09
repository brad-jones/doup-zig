//! Just enough X.509 (RFC 5280) to mint the proxy's certificates: a self-signed CA & leaf certificates for the hosts a
//! plugin connects to, all ECDSA P-256 with SHA-256, in DER or PEM. Zig's std can parse & verify certificates, but not
//! create them, & there's no Zig package that does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ip = @import("rules.zig").Ip;

pub const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
pub const KeyPair = Ecdsa.KeyPair;

/// A distinguished name, eg: `CN=doup proxy CA, O=doup`.
pub const Name = struct {
    common_name: []const u8,
    organization: ?[]const u8 = null,
};

pub const Options = struct {
    /// Positive & unique per issuer, eg: random.
    serial: [16]u8,
    subject: Name,
    issuer: Name,
    /// Unix seconds.
    not_before: i64,
    not_after: i64,
    public_key: Ecdsa.PublicKey,
    /// The issuer's key identifier, see `keyId`. `null` for a self-signed certificate.
    issuer_key_id: ?[20]u8 = null,
    /// A CA (that can't issue other CAs) rather than a TLS server certificate.
    is_ca: bool = false,
    /// What a server certificate is for: a DNS name or an IP address.
    host: ?Host = null,
};

pub const Host = union(enum) {
    dns: []const u8,
    ip: Ip,
};

/// A certificate, DER encoded, signed by `issuer_key`.
pub fn create(allocator: Allocator, options: Options, issuer_key: KeyPair) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const key_id = keyId(options.public_key);
    var extensions: std.ArrayList([]const u8) = .empty;
    if (options.is_ca) {
        try extensions.append(a, try extension(a, &oid.basic_constraints, true, try seq(a, &.{ &.{ 0x01, 0x01, 0xff }, &.{ 0x02, 0x01, 0x00 } })));
        // keyCertSign (5) & cRLSign (6): 1 unused bit.
        try extensions.append(a, try extension(a, &oid.key_usage, true, &.{ 0x03, 0x02, 0x01, 0x06 }));
    } else {
        try extensions.append(a, try extension(a, &oid.basic_constraints, true, try seq(a, &.{})));
        // digitalSignature (0): 7 unused bits.
        try extensions.append(a, try extension(a, &oid.key_usage, true, &.{ 0x03, 0x02, 0x07, 0x80 }));
        try extensions.append(a, try extension(a, &oid.ext_key_usage, false, try seq(a, &.{try tlv(a, 0x06, &oid.server_auth)})));
    }
    if (options.host) |host| {
        const general_name = switch (host) {
            .dns => |dns| try tlv(a, 0x82, dns), // [2] IMPLICIT IA5String
            .ip => |ip| switch (ip) { // [7] IMPLICIT OCTET STRING
                .v4 => |bits| try tlv(a, 0x87, &std.mem.toBytes(std.mem.nativeToBig(u32, bits))),
                .v6 => |bits| try tlv(a, 0x87, &std.mem.toBytes(std.mem.nativeToBig(u128, bits))),
            },
        };
        try extensions.append(a, try extension(a, &oid.subject_alt_name, false, try seq(a, &.{general_name})));
    }
    try extensions.append(a, try extension(a, &oid.subject_key_id, false, try tlv(a, 0x04, &key_id)));
    if (options.issuer_key_id) |issuer_key_id| {
        // [0] IMPLICIT KeyIdentifier
        try extensions.append(a, try extension(a, &oid.authority_key_id, false, try seq(a, &.{try tlv(a, 0x80, &issuer_key_id)})));
    }

    const algorithm = try seq(a, &.{try tlv(a, 0x06, &oid.ecdsa_with_sha256)});
    const tbs = try seq(a, &.{
        try tlv(a, 0xa0, &.{ 0x02, 0x01, 0x02 }), // [0] EXPLICIT version 3
        try integer(a, &options.serial),
        algorithm,
        try name(a, options.issuer),
        try seq(a, &.{ try time(a, options.not_before), try time(a, options.not_after) }),
        try name(a, options.subject),
        try publicKeyInfo(a, options.public_key),
        try tlv(a, 0xa3, try seq(a, extensions.items)), // [3] EXPLICIT extensions
    });

    const signature = try issuer_key.sign(tbs, null);
    var der_buf: [Ecdsa.Signature.der_encoded_length_max]u8 = undefined;
    const certificate = try seq(a, &.{ tbs, algorithm, try bitString(a, signature.toDer(&der_buf)) });
    return allocator.dupe(u8, certificate);
}

/// The key identifier of a public key: the SHA-1 of its bit string (RFC 5280 4.2.1.2, method 1).
pub fn keyId(public_key: Ecdsa.PublicKey) [20]u8 {
    var digest: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(&public_key.toUncompressedSec1(), &digest, .{});
    return digest;
}

/// The SEC 1 (`EC PRIVATE KEY`) DER of a key pair.
pub fn privateKeyDer(allocator: Allocator, key_pair: KeyPair) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const der = try seq(a, &.{
        &.{ 0x02, 0x01, 0x01 }, // version 1
        try tlv(a, 0x04, &key_pair.secret_key.toBytes()),
        try tlv(a, 0xa0, try tlv(a, 0x06, &oid.prime256v1)),
        try tlv(a, 0xa1, try bitString(a, &key_pair.public_key.toUncompressedSec1())),
    });
    return allocator.dupe(u8, der);
}

/// `der` as PEM, eg: `label` `CERTIFICATE` gives `-----BEGIN CERTIFICATE-----\n...`.
pub fn pem(allocator: Allocator, label: []const u8, der: []const u8) Allocator.Error![]u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try allocator.alloc(u8, encoder.calcSize(der.len));
    defer allocator.free(encoded);
    _ = encoder.encode(encoded, der);
    var out: std.Io.Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    // An allocating writer only fails when allocating does.
    writePem(&out.writer, label, encoded) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writePem(w: *std.Io.Writer, label: []const u8, encoded: []const u8) std.Io.Writer.Error!void {
    try w.print("-----BEGIN {s}-----\n", .{label});
    var rest: []const u8 = encoded;
    while (rest.len > 0) {
        const line = rest[0..@min(64, rest.len)];
        try w.print("{s}\n", .{line});
        rest = rest[line.len..];
    }
    try w.print("-----END {s}-----\n", .{label});
}

const oid = struct {
    const ecdsa_with_sha256 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x04, 0x03, 0x02 };
    const ec_public_key = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01 };
    const prime256v1 = [_]u8{ 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07 };
    const common_name = [_]u8{ 0x55, 0x04, 0x03 };
    const organization = [_]u8{ 0x55, 0x04, 0x0a };
    const subject_key_id = [_]u8{ 0x55, 0x1d, 0x0e };
    const key_usage = [_]u8{ 0x55, 0x1d, 0x0f };
    const subject_alt_name = [_]u8{ 0x55, 0x1d, 0x11 };
    const basic_constraints = [_]u8{ 0x55, 0x1d, 0x13 };
    const authority_key_id = [_]u8{ 0x55, 0x1d, 0x23 };
    const ext_key_usage = [_]u8{ 0x55, 0x1d, 0x25 };
    const server_auth = [_]u8{ 0x2b, 0x06, 0x01, 0x05, 0x05, 0x07, 0x03, 0x01 };
};

/// A tag, length & value.
fn tlv(a: Allocator, tag: u8, content: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, tag);
    if (content.len < 0x80) {
        try out.append(a, @intCast(content.len));
    } else {
        const len_bytes = std.mem.toBytes(std.mem.nativeToBig(u32, @intCast(content.len)));
        const skip: usize = @min(3, @clz(@as(u32, @intCast(content.len))) / 8);
        try out.append(a, 0x80 | @as(u8, @intCast(4 - skip)));
        try out.appendSlice(a, len_bytes[skip..]);
    }
    try out.appendSlice(a, content);
    return out.items;
}

fn seq(a: Allocator, parts: []const []const u8) ![]const u8 {
    return tlv(a, 0x30, try std.mem.concat(a, u8, parts));
}

/// A positive INTEGER of big endian `bytes`, minimally encoded.
fn integer(a: Allocator, bytes: []const u8) ![]const u8 {
    var trimmed = bytes;
    while (trimmed.len > 1 and trimmed[0] == 0 and trimmed[1] & 0x80 == 0) trimmed = trimmed[1..];
    if (trimmed[0] & 0x80 != 0) return tlv(a, 0x02, try std.mem.concat(a, u8, &.{ &.{0}, trimmed }));
    return tlv(a, 0x02, trimmed);
}

fn bitString(a: Allocator, bytes: []const u8) ![]const u8 {
    return tlv(a, 0x03, try std.mem.concat(a, u8, &.{ &.{0}, bytes }));
}

fn extension(a: Allocator, id: []const u8, critical: bool, value: []const u8) ![]const u8 {
    if (critical) return seq(a, &.{ try tlv(a, 0x06, id), &.{ 0x01, 0x01, 0xff }, try tlv(a, 0x04, value) });
    return seq(a, &.{ try tlv(a, 0x06, id), try tlv(a, 0x04, value) });
}

fn name(a: Allocator, n: Name) ![]const u8 {
    var rdns: std.ArrayList([]const u8) = .empty;
    try rdns.append(a, try tlv(a, 0x31, try seq(a, &.{ try tlv(a, 0x06, &oid.common_name), try tlv(a, 0x0c, n.common_name) })));
    if (n.organization) |organization| {
        try rdns.append(a, try tlv(a, 0x31, try seq(a, &.{ try tlv(a, 0x06, &oid.organization), try tlv(a, 0x0c, organization) })));
    }
    return seq(a, rdns.items);
}

fn publicKeyInfo(a: Allocator, public_key: Ecdsa.PublicKey) ![]const u8 {
    return seq(a, &.{
        try seq(a, &.{ try tlv(a, 0x06, &oid.ec_public_key), try tlv(a, 0x06, &oid.prime256v1) }),
        try bitString(a, &public_key.toUncompressedSec1()),
    });
}

/// UTCTime until 2049, GeneralizedTime after (RFC 5280 4.1.2.5).
fn time(a: Allocator, unix_seconds: i64) ![]const u8 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(unix_seconds) };
    const year_day = epoch.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch.getDaySeconds();
    const year = year_day.year;
    const rest = .{ month_day.month.numeric(), month_day.day_index + 1, day_seconds.getHoursIntoDay(), day_seconds.getMinutesIntoHour(), day_seconds.getSecondsIntoMinute() };
    if (year < 2050) {
        return tlv(a, 0x17, try std.fmt.allocPrint(a, "{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{year % 100} ++ rest));
    }
    return tlv(a, 0x18, try std.fmt.allocPrint(a, "{d:0>4}{d:0>2}{d:0>2}{d:0>2}{d:0>2}{d:0>2}Z", .{year} ++ rest));
}

const testing = std.testing;
const Certificate = std.crypto.Certificate;

test "a ca & a leaf it signs verify with std" {
    const now: i64 = 1_700_000_000;
    const ca_key: KeyPair = .generate(testing.io);
    const ca_name: Name = .{ .common_name = "test CA", .organization = "doup" };
    const ca_der = try create(testing.allocator, .{
        .serial = @splat(0x81),
        .subject = ca_name,
        .issuer = ca_name,
        .not_before = now - 86400,
        .not_after = now + 365 * 86400,
        .public_key = ca_key.public_key,
        .is_ca = true,
    }, ca_key);
    defer testing.allocator.free(ca_der);

    const leaf_key: KeyPair = .generate(testing.io);
    const leaf_der = try create(testing.allocator, .{
        .serial = @splat(0),
        .subject = .{ .common_name = "example.com" },
        .issuer = ca_name,
        .not_before = now - 86400,
        // After 2049, so a GeneralizedTime.
        .not_after = 2_600_000_000,
        .public_key = leaf_key.public_key,
        .issuer_key_id = keyId(ca_key.public_key),
        .host = .{ .dns = "example.com" },
    }, ca_key);
    defer testing.allocator.free(leaf_der);

    const ca = try (Certificate{ .buffer = ca_der, .index = 0 }).parse();
    const leaf = try (Certificate{ .buffer = leaf_der, .index = 0 }).parse();
    try leaf.verify(ca, now);
    try ca.verify(ca, now);
    try leaf.verifyHostName("example.com");
    try testing.expectError(error.CertificateHostMismatch, leaf.verifyHostName("other.com"));
    try testing.expectError(error.CertificateExpired, ca.verify(ca, now + 400 * 86400));

    const ip_der = try create(testing.allocator, .{
        .serial = @splat(1),
        .subject = .{ .common_name = "::1" },
        .issuer = ca_name,
        .not_before = now - 86400,
        .not_after = now + 86400,
        .public_key = leaf_key.public_key,
        .issuer_key_id = keyId(ca_key.public_key),
        .host = .{ .ip = Ip.parse("::1").? },
    }, ca_key);
    defer testing.allocator.free(ip_der);
    try (try (Certificate{ .buffer = ip_der, .index = 0 }).parse()).verify(ca, now);
}

test "pem wraps base64 at 64 columns" {
    const der: [60]u8 = @splat(0xab);
    const text = try pem(testing.allocator, "CERTIFICATE", &der);
    defer testing.allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    try testing.expectEqualStrings("-----BEGIN CERTIFICATE-----", lines.next().?);
    try testing.expectEqual(@as(usize, 64), lines.next().?.len);
    try testing.expectEqual(@as(usize, 16), lines.next().?.len);
    try testing.expectEqualStrings("-----END CERTIFICATE-----", lines.next().?);
}

test "long lengths are encoded in as few bytes as they need" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualSlices(u8, &.{ 0x04, 0x81, 0x80 }, (try tlv(a, 0x04, &@as([0x80]u8, @splat(0))))[0..3]);
    try testing.expectEqualSlices(u8, &.{ 0x04, 0x82, 0x01, 0x00 }, (try tlv(a, 0x04, &@as([0x100]u8, @splat(0))))[0..4]);
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x01, 0x00 }, try integer(a, &.{ 0, 0 }));
    try testing.expectEqualSlices(u8, &.{ 0x02, 0x02, 0x00, 0x80 }, try integer(a, &.{ 0, 0x80 }));
}
