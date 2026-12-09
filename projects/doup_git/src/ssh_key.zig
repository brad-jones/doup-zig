//! Reads an unencrypted OpenSSH private key (`openssh-key-v1`) & signs with it, for the in-memory ssh-agent.
//!
//! The format is described in <https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key>, signatures in
//! RFC 8709 (Ed25519), RFC 5656 (ECDSA) & RFC 8332 (RSA).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Ed25519 = std.crypto.sign.Ed25519;
const EcdsaP256 = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const EcdsaP384 = std.crypto.sign.ecdsa.EcdsaP384Sha384;
const rsa = @import("zig-rsa");
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;

pub const Error = error{ InvalidSshKey, EncryptedSshKey, UnsupportedSshKey, OutOfMemory };

/// Flags of an agent sign request, asking for an RSA signature with SHA-256 or SHA-512 rather than (refused) SHA-1.
pub const rsa_sha2_256: u32 = 2;
pub const rsa_sha2_512: u32 = 4;

const begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
const end = "-----END OPENSSH PRIVATE KEY-----";
const magic = "openssh-key-v1\x00";

pub const PrivateKey = struct {
    /// The public key blob, as sent over the agent protocol & base64'd in a `.pub` file.
    public_blob: []u8,
    signer: Signer,

    const Signer = union(enum) {
        ed25519: Ed25519.KeyPair,
        ecdsa_p256: EcdsaP256.KeyPair,
        ecdsa_p384: EcdsaP384.KeyPair,
        rsa: rsa.SecretKey,
    };

    /// Parses `text`, an OpenSSH private key. Supports Ed25519, ECDSA P-256 & P-384 and RSA (up to 4096 bits) keys.
    /// Free it with `deinit`.
    pub fn parse(gpa: Allocator, text: []const u8, diag: ?*Diagnostics) Error!PrivateKey {
        const blob = decodeArmour(gpa, text) catch |err| return invalid(diag, err);
        defer {
            std.crypto.secureZero(u8, blob);
            gpa.free(blob);
        }

        var r: Reader = .{ .bytes = blob };
        if (!std.mem.startsWith(u8, blob, magic)) return invalid(diag, error.NotOpenSshKeyV1);
        r.pos = magic.len;
        const cipher = r.string() catch |err| return invalid(diag, err);
        _ = r.string() catch |err| return invalid(diag, err); // kdf
        _ = r.string() catch |err| return invalid(diag, err); // kdf options
        if (!std.mem.eql(u8, cipher, "none")) return errors.fail(diag, error.EncryptedSshKey, .{});
        const count = r.int() catch |err| return invalid(diag, err);
        if (count != 1) return invalid(diag, error.NotOneKey);
        const public_blob = r.string() catch |err| return invalid(diag, err);
        var private: Reader = .{ .bytes = r.string() catch |err| return invalid(diag, err) };

        const check1 = private.int() catch |err| return invalid(diag, err);
        const check2 = private.int() catch |err| return invalid(diag, err);
        if (check1 != check2) return invalid(diag, error.CheckIntMismatch);
        const key_type = private.string() catch |err| return invalid(diag, err);
        var signer = readSigner(gpa, key_type, &private) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnsupportedSshKey => return errors.fail(diag, error.UnsupportedSshKey, .{ .reason = key_type }),
            else => |problem| return invalid(diag, problem),
        };
        errdefer deinitSigner(gpa, &signer);
        _ = private.string() catch |err| return invalid(diag, err); // comment
        for (private.bytes[private.pos..], 1..) |pad, i| if (pad != @as(u8, @truncate(i))) return invalid(diag, error.BadPadding);

        const derived = try publicBlobOf(gpa, signer);
        defer gpa.free(derived);
        if (!std.mem.eql(u8, public_blob, derived)) return invalid(diag, error.PublicKeyMismatch);
        return .{ .public_blob = try gpa.dupe(u8, public_blob), .signer = signer };
    }

    pub fn deinit(self: *PrivateKey, gpa: Allocator) void {
        gpa.free(self.public_blob);
        deinitSigner(gpa, &self.signer);
        self.* = undefined;
    }

    /// The key's algorithm name, eg: `ssh-ed25519`.
    pub fn algorithm(self: PrivateKey) []const u8 {
        return algorithmOf(self.signer);
    }

    /// The public key as a `.pub` file holds it: `<algorithm> <base64 blob> doup\n`. Caller owns the result.
    pub fn publicKeyLine(self: PrivateKey, allocator: Allocator) Allocator.Error![]u8 {
        const encoder = std.base64.standard.Encoder;
        const encoded = try allocator.alloc(u8, encoder.calcSize(self.public_blob.len));
        defer allocator.free(encoded);
        _ = encoder.encode(encoded, self.public_blob);
        return std.fmt.allocPrint(allocator, "{s} {s} doup\n", .{ self.algorithm(), encoded });
    }

    pub const SignError = error{ UnsupportedHash, SigningFailed, OutOfMemory };

    /// Signs `data` as an agent does for a sign request with `flags`, returning the SSH signature blob (`string
    /// algorithm, string signature`). RSA signs with SHA-512 or SHA-256 as `flags` ask, & refuses SHA-1
    /// (`UnsupportedHash`). Caller owns the result.
    pub fn sign(self: PrivateKey, allocator: Allocator, data: []const u8, flags: u32) SignError![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        const w = &out.writer;
        switch (self.signer) {
            .ed25519 => |kp| {
                const sig = kp.sign(data, null) catch return error.SigningFailed;
                writeString(w, "ssh-ed25519") catch return error.OutOfMemory;
                writeString(w, &sig.toBytes()) catch return error.OutOfMemory;
            },
            inline .ecdsa_p256, .ecdsa_p384 => |kp, tag| {
                const sig = kp.sign(data, null) catch return error.SigningFailed;
                var inner: std.Io.Writer.Allocating = .init(allocator);
                defer inner.deinit();
                writeMpint(&inner.writer, &sig.r) catch return error.OutOfMemory;
                writeMpint(&inner.writer, &sig.s) catch return error.OutOfMemory;
                writeString(w, algorithmOf(@unionInit(Signer, @tagName(tag), kp))) catch return error.OutOfMemory;
                writeString(w, inner.written()) catch return error.OutOfMemory;
            },
            .rsa => |key| {
                const signed = try rsaSign(allocator, key, data, flags);
                defer allocator.free(signed.sig);
                writeString(w, signed.name) catch return error.OutOfMemory;
                writeString(w, signed.sig) catch return error.OutOfMemory;
            },
        }
        return out.toOwnedSlice() catch error.OutOfMemory;
    }
};

const RsaSignature = struct { name: []const u8, sig: []u8 };

fn rsaSign(allocator: Allocator, key: rsa.SecretKey, data: []const u8, flags: u32) PrivateKey.SignError!RsaSignature {
    if (flags & rsa_sha2_512 != 0) {
        const sig = rsa.signPkcs1v15(allocator, key, std.crypto.hash.sha2.Sha512, data) catch |err| return mapRsaError(err);
        return .{ .name = "rsa-sha2-512", .sig = sig };
    }
    if (flags & rsa_sha2_256 != 0) {
        const sig = rsa.signPkcs1v15(allocator, key, std.crypto.hash.sha2.Sha256, data) catch |err| return mapRsaError(err);
        return .{ .name = "rsa-sha2-256", .sig = sig };
    }
    return error.UnsupportedHash;
}

fn mapRsaError(err: anyerror) PrivateKey.SignError {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.SigningFailed;
}

fn algorithmOf(signer: PrivateKey.Signer) []const u8 {
    return switch (signer) {
        .ed25519 => "ssh-ed25519",
        .ecdsa_p256 => "ecdsa-sha2-nistp256",
        .ecdsa_p384 => "ecdsa-sha2-nistp384",
        .rsa => "ssh-rsa",
    };
}

fn deinitSigner(gpa: Allocator, signer: *PrivateKey.Signer) void {
    switch (signer.*) {
        .rsa => |*key| {
            for (key.primes) |*prime| std.crypto.secureZero(u8, std.mem.asBytes(prime));
            std.crypto.secureZero(u8, std.mem.asBytes(&key.d));
            key.deinit(gpa);
        },
        else => {},
    }
    std.crypto.secureZero(u8, std.mem.asBytes(signer));
}

const Problem = error{ NotArmoured, NotBase64, NotOpenSshKeyV1, Truncated, NotOneKey, CheckIntMismatch, InvalidKey, BadPadding, PublicKeyMismatch };

fn invalid(diag: ?*Diagnostics, problem: anyerror) Error {
    if (problem == error.OutOfMemory) return error.OutOfMemory;
    const reason: []const u8 = switch (problem) {
        error.NotArmoured => "it is not between `" ++ begin ++ "` & `" ++ end ++ "` lines",
        error.NotBase64 => "it is not valid base64",
        error.NotOpenSshKeyV1 => "it is not in the openssh-key-v1 format",
        error.Truncated => "it is truncated",
        error.NotOneKey => "it does not hold exactly one key",
        error.CheckIntMismatch => "its check ints do not match",
        error.BadPadding => "its padding is invalid",
        error.PublicKeyMismatch => "its public key does not match its private key",
        else => "its key is invalid",
    };
    return errors.fail(diag, error.InvalidSshKey, .{ .reason = reason });
}

/// The base64 body between the armour lines, decoded. Caller owns (& should zero) the result.
fn decodeArmour(gpa: Allocator, text: []const u8) (Problem || error{OutOfMemory})![]u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (trimmed.len < begin.len + end.len or !std.mem.startsWith(u8, trimmed, begin) or !std.mem.endsWith(u8, trimmed, end)) {
        return error.NotArmoured;
    }
    // The base64 body is wrapped, so drop every bit of whitespace before decoding.
    const body = trimmed[begin.len .. trimmed.len - end.len];
    const compact = try gpa.alloc(u8, body.len);
    defer {
        std.crypto.secureZero(u8, compact);
        gpa.free(compact);
    }
    var len: usize = 0;
    for (body) |b| if (!std.ascii.isWhitespace(b)) {
        compact[len] = b;
        len += 1;
    };
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(compact[0..len]) catch return error.NotBase64;
    const blob = try gpa.alloc(u8, size);
    errdefer gpa.free(blob);
    decoder.decode(blob, compact[0..len]) catch return error.NotBase64;
    return blob;
}

fn readSigner(gpa: Allocator, key_type: []const u8, r: *Reader) (Problem || error{ UnsupportedSshKey, OutOfMemory })!PrivateKey.Signer {
    if (std.mem.eql(u8, key_type, "ssh-ed25519")) {
        const public = try r.string();
        const secret = try r.string();
        if (public.len != 32 or secret.len != 64 or !std.mem.eql(u8, secret[32..], public)) return error.InvalidKey;
        const sk = Ed25519.SecretKey.fromBytes(secret[0..64].*) catch return error.InvalidKey;
        return .{ .ed25519 = Ed25519.KeyPair.fromSecretKey(sk) catch return error.InvalidKey };
    }
    if (std.mem.eql(u8, key_type, "ecdsa-sha2-nistp256")) return .{ .ecdsa_p256 = try readEcdsa(EcdsaP256, "nistp256", r) };
    if (std.mem.eql(u8, key_type, "ecdsa-sha2-nistp384")) return .{ .ecdsa_p384 = try readEcdsa(EcdsaP384, "nistp384", r) };
    if (std.mem.eql(u8, key_type, "ssh-rsa")) {
        const n = try r.mpint();
        const e = try r.mpint();
        const d = try r.mpint();
        _ = try r.mpint(); // iqmp
        const p = try r.mpint();
        const q = try r.mpint();
        if (n.len > rsa.max_modulus_len) return error.UnsupportedSshKey;
        return .{ .rsa = rsa.SecretKey.fromBytes(gpa, n, e, d, p, q) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidKey,
        } };
    }
    return error.UnsupportedSshKey;
}

fn readEcdsa(comptime Scheme: type, comptime curve: []const u8, r: *Reader) Problem!Scheme.KeyPair {
    if (!std.mem.eql(u8, try r.string(), curve)) return error.InvalidKey;
    const point = try r.string();
    const scalar = try r.mpint();
    const len = Scheme.SecretKey.encoded_length;
    if (scalar.len > len) return error.InvalidKey;
    var bytes: [len]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &bytes);
    @memcpy(bytes[len - scalar.len ..], scalar);
    const sk = Scheme.SecretKey.fromBytes(bytes) catch return error.InvalidKey;
    const kp = Scheme.KeyPair.fromSecretKey(sk) catch return error.InvalidKey;
    if (!std.mem.eql(u8, &kp.public_key.toUncompressedSec1(), point)) return error.InvalidKey;
    return kp;
}

/// The public key blob for `signer`, built from its private key. Caller owns the result.
fn publicBlobOf(gpa: Allocator, signer: PrivateKey.Signer) error{OutOfMemory}![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    writePublicBlob(&out.writer, signer) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writePublicBlob(w: *std.Io.Writer, signer: PrivateKey.Signer) std.Io.Writer.Error!void {
    try writeString(w, algorithmOf(signer));
    switch (signer) {
        .ed25519 => |kp| try writeString(w, &kp.public_key.toBytes()),
        .ecdsa_p256 => |kp| {
            try writeString(w, "nistp256");
            try writeString(w, &kp.public_key.toUncompressedSec1());
        },
        .ecdsa_p384 => |kp| {
            try writeString(w, "nistp384");
            try writeString(w, &kp.public_key.toUncompressedSec1());
        },
        .rsa => |key| {
            var e_buf: [rsa.max_modulus_len]u8 = undefined;
            var n_buf: [rsa.max_modulus_len]u8 = undefined;
            const pk = key.public_key;
            pk.e.toBytes(&e_buf, .big) catch return error.WriteFailed;
            pk.n.toBytes(&n_buf, .big) catch return error.WriteFailed;
            try writeMpint(w, &e_buf);
            try writeMpint(w, &n_buf);
        },
    }
}

pub fn writeString(w: *std.Io.Writer, bytes: []const u8) std.Io.Writer.Error!void {
    try w.writeInt(u32, @intCast(bytes.len), .big);
    try w.writeAll(bytes);
}

/// Writes `big_endian` as an SSH mpint: without leading zeros, plus one if the high bit is set.
pub fn writeMpint(w: *std.Io.Writer, big_endian: []const u8) std.Io.Writer.Error!void {
    const trimmed = std.mem.trimStart(u8, big_endian, &.{0});
    const pad = trimmed.len > 0 and trimmed[0] & 0x80 != 0;
    try w.writeInt(u32, @intCast(trimmed.len + @intFromBool(pad)), .big);
    if (pad) try w.writeByte(0);
    try w.writeAll(trimmed);
}

/// Reads the SSH wire format: big-endian `uint32`s & length-prefixed `string`s.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn int(r: *Reader) error{Truncated}!u32 {
        if (r.bytes.len - r.pos < 4) return error.Truncated;
        defer r.pos += 4;
        return std.mem.readInt(u32, r.bytes[r.pos..][0..4], .big);
    }

    pub fn byte(r: *Reader) error{Truncated}!u8 {
        if (r.pos >= r.bytes.len) return error.Truncated;
        defer r.pos += 1;
        return r.bytes[r.pos];
    }

    pub fn string(r: *Reader) error{Truncated}![]const u8 {
        const len = try r.int();
        if (r.bytes.len - r.pos < len) return error.Truncated;
        defer r.pos += len;
        return r.bytes[r.pos..][0..len];
    }

    /// An mpint's magnitude, without leading zeros.
    pub fn mpint(r: *Reader) error{Truncated}![]const u8 {
        return std.mem.trimStart(u8, try r.string(), &.{0});
    }
};

const testing = std.testing;
const Io = std.Io;

/// A fresh OpenSSH private key from `ssh-keygen -t <kind>` (with `-b <bits>` if given), encrypted if `passphrase` is
/// set. Caller owns the result.
pub fn generateTestKey(kind: []const u8, bits: ?[]const u8, passphrase: []const u8) ![]u8 {
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const dir = try @import("tmp_dir.zig").TmpDir.create(testing.allocator, testing.io, &env, "doup-test-key-");
    defer dir.deinit(testing.allocator, testing.io);
    const path = try dir.join(testing.allocator, "key");
    defer testing.allocator.free(path);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "ssh-keygen", "-q", "-t", kind, "-N", passphrase, "-C", "doup-test", "-f", path });
    if (bits) |b| try argv.appendSlice(testing.allocator, &.{ "-b", b });
    const result = try std.process.run(testing.allocator, testing.io, .{ .argv = argv.items, .environ_map = &env });
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) {
        std.log.warn("ssh-keygen -t {s}: {s}", .{ kind, result.stderr });
        return error.SshKeygenFailed;
    }
    return Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .unlimited);
}

fn expectParseError(expected: anyerror, text: []const u8) !void {
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(expected, PrivateKey.parse(testing.allocator, text, &diag));
}

test "parses every supported key type and signs verifiably" {
    const cases = [_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "ed25519", null, "ssh-ed25519" },
        .{ "ecdsa", "256", "ecdsa-sha2-nistp256" },
        .{ "ecdsa", "384", "ecdsa-sha2-nistp384" },
        .{ "rsa", "2048", "ssh-rsa" },
    };
    for (cases) |case| {
        const text = try generateTestKey(case[0], case[1], "");
        defer testing.allocator.free(text);
        var key = try PrivateKey.parse(testing.allocator, text, null);
        defer key.deinit(testing.allocator);
        try testing.expectEqualStrings(case[2], key.algorithm());

        const line = try key.publicKeyLine(testing.allocator);
        defer testing.allocator.free(line);
        try testing.expect(std.mem.startsWith(u8, line, case[2]));
        try expectVerifies(key);
    }
}

/// Checks the signature blob from `key.sign` verifies against the key's public key.
fn expectVerifies(key: PrivateKey) !void {
    const data = "data to sign";
    for ([_]u32{ rsa_sha2_256, rsa_sha2_512 }) |flags| {
        const blob = try key.sign(testing.allocator, data, flags);
        defer testing.allocator.free(blob);
        var r: Reader = .{ .bytes = blob };
        const name = try r.string();
        const sig = try r.string();
        switch (key.signer) {
            .ed25519 => |kp| {
                try testing.expectEqualStrings("ssh-ed25519", name);
                try Ed25519.Signature.fromBytes(sig[0..64].*).verify(data, kp.public_key);
            },
            inline .ecdsa_p256, .ecdsa_p384 => |kp, tag| {
                const Scheme = if (tag == .ecdsa_p256) EcdsaP256 else EcdsaP384;
                var inner: Reader = .{ .bytes = sig };
                const len = Scheme.SecretKey.encoded_length;
                var raw: [len * 2]u8 = @splat(0);
                const r_bytes = try inner.mpint();
                const s_bytes = try inner.mpint();
                @memcpy(raw[len - r_bytes.len .. len], r_bytes);
                @memcpy(raw[2 * len - s_bytes.len ..], s_bytes);
                try Scheme.Signature.fromBytes(raw).verify(data, kp.public_key);
            },
            .rsa => |sk| {
                const expected_name = if (flags == rsa_sha2_512) "rsa-sha2-512" else "rsa-sha2-256";
                try testing.expectEqualStrings(expected_name, name);
                const copy = try testing.allocator.dupe(u8, sig);
                defer testing.allocator.free(copy);
                if (flags == rsa_sha2_512) {
                    try rsa.verifyPkcs1v15(testing.allocator, sk.public_key, std.crypto.hash.sha2.Sha512, data, copy);
                } else {
                    try rsa.verifyPkcs1v15(testing.allocator, sk.public_key, std.crypto.hash.sha2.Sha256, data, copy);
                }
            },
        }
    }
}

test "refuses sha1 rsa signatures" {
    const text = try generateTestKey("rsa", "2048", "");
    defer testing.allocator.free(text);
    var key = try PrivateKey.parse(testing.allocator, text, null);
    defer key.deinit(testing.allocator);
    try testing.expectError(error.UnsupportedHash, key.sign(testing.allocator, "data", 0));
}

test "rejects keys it cannot serve" {
    try expectParseError(error.InvalidSshKey, "not a key");
    try expectParseError(error.InvalidSshKey, begin ++ "\n!!!\n" ++ end);
    try expectParseError(error.InvalidSshKey, begin ++ "\naGVsbG8=\n" ++ end);

    const encrypted = try generateTestKey("ed25519", null, "hunter2");
    defer testing.allocator.free(encrypted);
    try expectParseError(error.EncryptedSshKey, encrypted);

    const p521 = try generateTestKey("ecdsa", "521", "");
    defer testing.allocator.free(p521);
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.UnsupportedSshKey, PrivateKey.parse(testing.allocator, p521, &diag));
    try testing.expectEqualStrings("ecdsa-sha2-nistp521", diag.detail.reason.?);
}

test "rejects a truncated key" {
    const text = try generateTestKey("ed25519", null, "");
    defer testing.allocator.free(text);
    const blob = try decodeArmour(testing.allocator, text);
    defer testing.allocator.free(blob);
    const encoder = std.base64.standard.Encoder;
    const short = blob[0 .. blob.len - 40];
    const encoded = try testing.allocator.alloc(u8, encoder.calcSize(short.len));
    defer testing.allocator.free(encoded);
    _ = encoder.encode(encoded, short);
    const truncated = try std.mem.concat(testing.allocator, u8, &.{ begin, "\n", encoded, "\n", end });
    defer testing.allocator.free(truncated);
    try expectParseError(error.InvalidSshKey, truncated);
}

test "writeMpint strips and pads" {
    var buf: [16]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeMpint(&w, &.{ 0, 0, 0x7f });
    try writeMpint(&w, &.{0x80});
    try writeMpint(&w, &.{ 0, 0 });
    try testing.expectEqualSlices(u8, &.{ 0, 0, 0, 1, 0x7f, 0, 0, 0, 2, 0, 0x80, 0, 0, 0, 0 }, w.buffered());
}
