//! Checks a private key is an unencrypted OpenSSH private key (`openssh-key-v1`), the only kind doup can use.
//!
//! ```txt
//! -----BEGIN OPENSSH PRIVATE KEY-----
//! ...base64...
//! -----END OPENSSH PRIVATE KEY-----
//! ```
//!
//! The format is described in <https://github.com/openssh/openssh-portable/blob/master/PROTOCOL.key>. Zig has no
//! package for it, so this checks its structure: the armour, the magic, that it's not encrypted, its check ints, every
//! key's fields (for the key types OpenSSH supports) & the padding. It doesn't check the key's maths.

const std = @import("std");

pub const Error = error{
    /// Not an OpenSSH private key, `reason` says why.
    InvalidSshKey,
    /// Protected by a passphrase.
    EncryptedSshKey,
    OutOfMemory,
};

const begin = "-----BEGIN OPENSSH PRIVATE KEY-----";
const end = "-----END OPENSSH PRIVATE KEY-----";
const magic = "openssh-key-v1\x00";

/// Checks `text` is an unencrypted OpenSSH private key. On `InvalidSshKey`, `reason` (when given) says why.
pub fn validate(allocator: std.mem.Allocator, text: []const u8, reason: ?*[]const u8) Error!void {
    return validateInner(allocator, text) catch |err| switch (err) {
        error.OutOfMemory, error.EncryptedSshKey => |e| e,
        else => |problem| {
            if (reason) |r| r.* = reasonOf(problem);
            return error.InvalidSshKey;
        },
    };
}

const Problem = error{ NotArmoured, NotBase64, NotOpenSshKeyV1, Truncated, NoKeys, CheckIntMismatch, UnsupportedKeyType, BadPadding };

fn reasonOf(problem: Problem) []const u8 {
    return switch (problem) {
        error.NotArmoured => "it is not between `" ++ begin ++ "` & `" ++ end ++ "` lines",
        error.NotBase64 => "it is not valid base64",
        error.NotOpenSshKeyV1 => "it is not in the openssh-key-v1 format",
        error.Truncated => "it is truncated",
        error.NoKeys => "it holds no keys",
        error.CheckIntMismatch => "its check ints do not match",
        error.UnsupportedKeyType => "its key type is not supported",
        error.BadPadding => "its padding is invalid",
    };
}

fn validateInner(allocator: std.mem.Allocator, text: []const u8) (Problem || error{ OutOfMemory, EncryptedSshKey })!void {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (!std.mem.startsWith(u8, trimmed, begin) or !std.mem.endsWith(u8, trimmed, end) or trimmed.len < begin.len + end.len) {
        return error.NotArmoured;
    }

    // The base64 body is wrapped, so drop every bit of whitespace before decoding.
    const body = trimmed[begin.len .. trimmed.len - end.len];
    const compact = try allocator.alloc(u8, body.len);
    defer allocator.free(compact);
    var len: usize = 0;
    for (body) |b| if (!std.ascii.isWhitespace(b)) {
        compact[len] = b;
        len += 1;
    };
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(compact[0..len]) catch return error.NotBase64;
    const blob = try allocator.alloc(u8, size);
    defer allocator.free(blob);
    decoder.decode(blob, compact[0..len]) catch return error.NotBase64;

    var r: Reader = .{ .bytes = blob };
    if (!std.mem.startsWith(u8, r.bytes, magic)) return error.NotOpenSshKeyV1;
    _ = try r.take(magic.len);
    const cipher = try r.string();
    const kdf = try r.string();
    _ = try r.string(); // kdf options
    const count = try r.int();
    if (count == 0) return error.NoKeys;
    for (0..count) |_| _ = try r.string(); // public keys
    const private = try r.string();
    if (r.bytes.len != 0) return error.NotOpenSshKeyV1;
    if (!std.mem.eql(u8, cipher, "none") or !std.mem.eql(u8, kdf, "none")) return error.EncryptedSshKey;

    var p: Reader = .{ .bytes = private };
    if (try p.int() != try p.int()) return error.CheckIntMismatch;
    for (0..count) |_| {
        try skipKey(&p, try p.string());
        _ = try p.string(); // comment
    }
    for (p.bytes, 1..) |b, i| if (b != i) return error.BadPadding;
}

/// Skips the type specific fields of a private key of type `key_type`.
fn skipKey(r: *Reader, key_type: []const u8) Problem!void {
    const Field = enum { string, byte };
    const s: Field = .string;
    const b: Field = .byte;
    const layouts = [_]struct { []const u8, []const Field }{
        .{ "ssh-ed25519", &.{ s, s } },
        .{ "ssh-rsa", &.{ s, s, s, s, s, s } },
        .{ "ssh-dss", &.{ s, s, s, s, s } },
        .{ "ecdsa-sha2-nistp256", &.{ s, s, s } },
        .{ "ecdsa-sha2-nistp384", &.{ s, s, s } },
        .{ "ecdsa-sha2-nistp521", &.{ s, s, s } },
        .{ "sk-ssh-ed25519@openssh.com", &.{ s, s, b, s, s } },
        .{ "sk-ecdsa-sha2-nistp256@openssh.com", &.{ s, s, s, b, s, s } },
    };
    for (layouts) |layout| {
        if (!std.mem.eql(u8, layout[0], key_type)) continue;
        for (layout[1]) |field| switch (field) {
            .string => _ = try r.string(),
            .byte => _ = try r.take(1),
        };
        return;
    }
    return error.UnsupportedKeyType;
}

const Reader = struct {
    bytes: []const u8,

    fn take(self: *Reader, n: usize) Problem![]const u8 {
        if (self.bytes.len < n) return error.Truncated;
        defer self.bytes = self.bytes[n..];
        return self.bytes[0..n];
    }

    fn int(self: *Reader) Problem!u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .big);
    }

    fn string(self: *Reader) Problem![]const u8 {
        return self.take(try self.int());
    }
};

const testing = std.testing;

/// Throwaway keys, used only by tests.
pub const test_keys = struct {
    pub const ed25519 =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAMwAAAAtzc2gtZW
        \\QyNTUxOQAAACDKd+K7eJM8z8sJsrpdUXVA8hBGUJp64dup4cIBPuct5gAAAIifO9uBnzvb
        \\gQAAAAtzc2gtZWQyNTUxOQAAACDKd+K7eJM8z8sJsrpdUXVA8hBGUJp64dup4cIBPuct5g
        \\AAAEA6+0Orvqxdr2p9QlEVw8/9gv6ZvCln+LCN5AniT8H4L8p34rt4kzzPywmyul1RdUDy
        \\EEZQmnrh26nhwgE+5y3mAAAAAAECAwQF
        \\-----END OPENSSH PRIVATE KEY-----
        \\
    ;

    pub const encrypted =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAACmFlczI1Ni1jdHIAAAAGYmNyeXB0AAAAGAAAABBDpXpMKy
        \\CdjRXpTI1eQiu3AAAAGAAAAAEAAAAzAAAAC3NzaC1lZDI1NTE5AAAAIHoVXI0VfEIfNnNd
        \\ldB06YkKBCP507gNV+SOAG1N7sDBAAAAkPmfdNXYgE3sy3LHiexh3dWD6z+46Ha+56zQsP
        \\MTgSCv2R3P2TKcAWM6xBz2F+DPl2LmJjPnQpjnWmsSdQide8PEFAWBzMwD+5eqbaAYc9CV
        \\e2ib0aFVKiVUzE6DRDzus8KkMcXKYrMd1Rqveqfv0ViLubdeLr4ELJewvgpCOVvbKVNoCH
        \\y5yYJ2PSeOZakF6g==
        \\-----END OPENSSH PRIVATE KEY-----
        \\
    ;

    pub const rsa =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAlwAAAAdzc2gtcn
        \\NhAAAAAwEAAQAAAIEAtFCAyvT9epF5NPpd+xp47H68Wsjcxmg3EgY9/xrosfcBySIs+0KS
        \\B2po3YdEU4H3RouaRFN5S/J/LG2F5n+cRu5dQxKfwoGcVhPD6n8JgYuckOAiMSs2X47gBp
        \\cOTUSVp/dUZT/IBvA5opZlwGQpyvSl7s2nd57o/ruS3yT5ll0AAAH4AbCAeAGwgHgAAAAH
        \\c3NoLXJzYQAAAIEAtFCAyvT9epF5NPpd+xp47H68Wsjcxmg3EgY9/xrosfcBySIs+0KSB2
        \\po3YdEU4H3RouaRFN5S/J/LG2F5n+cRu5dQxKfwoGcVhPD6n8JgYuckOAiMSs2X47gBpcO
        \\TUSVp/dUZT/IBvA5opZlwGQpyvSl7s2nd57o/ruS3yT5ll0AAAADAQABAAAAgQCvMbixea
        \\//MvENZGWD4Ii1X74qhxbbP86iGKaMAt0sbM6zWh1SU7AGvID/HLpqWNClHmbZFDG6dPbT
        \\d+atujdfoRmZp2RPykMOjrDQdrkNXwTIqSoG7ZAoOEnIG9ozmW3p/TDt45Tht1D1Cb+Gez
        \\JKPDhYIYBNQp+0d/3M3XW4gQAAAEB2jlor3TaXRIqfE+9d46HKYqWgEFiI9bh4AalF5HdX
        \\qDEWNHLjCjgLk8TSb7IFhduWt1HzkLt7MhdEa7PKpSN5AAAAQQDmdgRr6pwIgXdLDrMhbC
        \\5Hbt8ZSxncxrVCV//y90K1KZAz+FRIeJikjzkCfJiJb/iHwXuskbdcEjmqz/D4DzKFAAAA
        \\QQDIS98C1IMn7j20n+2Jq+klEYFIjuKX2f0FGxKhkm+mRJEqUTLtjcX0XXICd9x4Sddiab
        \\smhMxTk2iM4n6nYZf5AAAAAAEC
        \\-----END OPENSSH PRIVATE KEY-----
        \\
    ;

    pub const ecdsa =
        \\-----BEGIN OPENSSH PRIVATE KEY-----
        \\b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAABAAAAaAAAABNlY2RzYS
        \\1zaGEyLW5pc3RwMjU2AAAACG5pc3RwMjU2AAAAQQQlDBLz8tmuzmpfJbd5hPaYJIxISDmQ
        \\SwU7VoK4hdOiIdytlHNSSlJyvdv+u0++u7kj7j0G4iwjSrumZH7nwMc1AAAAoJHws66R8L
        \\OuAAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBCUMEvPy2a7Oal8l
        \\t3mE9pgkjEhIOZBLBTtWgriF06Ih3K2Uc1JKUnK92/67T767uSPuPQbiLCNKu6ZkfufAxz
        \\UAAAAhALOzz3vk93vAscMC6uxgOUA16NZxp/jIzaQBmJFfONvHAAAABHRlc3QBAgM=
        \\-----END OPENSSH PRIVATE KEY-----
        \\
    ;
};

test "unencrypted keys of every common type are valid" {
    for ([_][]const u8{ test_keys.ed25519, test_keys.rsa, test_keys.ecdsa }) |key| try validate(testing.allocator, key, null);
}

test "encrypted keys are rejected as such" {
    try testing.expectError(error.EncryptedSshKey, validate(testing.allocator, test_keys.encrypted, null));
}

test "anything else is invalid, with a reason" {
    var reason: []const u8 = "";
    try testing.expectError(error.InvalidSshKey, validate(testing.allocator, "not a key", &reason));
    try testing.expectEqualStrings(reasonOf(error.NotArmoured), reason);
    try testing.expectError(error.InvalidSshKey, validate(testing.allocator, begin ++ "\n!!!\n" ++ end, &reason));
    try testing.expectEqualStrings(reasonOf(error.NotBase64), reason);
    try testing.expectError(error.InvalidSshKey, validate(testing.allocator, begin ++ "\naGVsbG8=\n" ++ end, &reason));
    try testing.expectEqualStrings(reasonOf(error.NotOpenSshKeyV1), reason);

    // A single flipped bit in the check ints.
    var tampered = test_keys.ed25519.*;
    const at = std.mem.indexOf(u8, &tampered, "AAAIifO9uB").? + 4;
    tampered[at] = 'j';
    try testing.expectError(error.InvalidSshKey, validate(testing.allocator, &tampered, &reason));
}
