//! Who commits made by doup are attributed to, as both author and committer.

const std = @import("std");

/// Defaults to `doup[bot] <doup[bot]@users.noreply.github.com>`. Build one with `init`, which validates it.
pub const Identity = struct {
    name: []const u8,
    email: []const u8,

    pub const default: Identity = .{ .name = "doup[bot]", .email = "doup[bot]@users.noreply.github.com" };

    /// The name and email address to record on commits. Both are borrowed.
    ///
    /// Fails with `InvalidIdentity` when either is blank or holds `<`, `>`, a control character or invalid UTF-8. git
    /// would silently strip those, so they are refused up front rather than recorded differently than asked.
    pub fn init(name: []const u8, email: []const u8) error{InvalidIdentity}!Identity {
        const identity: Identity = .{ .name = name, .email = email };
        if (!identity.isValid()) return error.InvalidIdentity;
        return identity;
    }

    pub fn isValid(self: Identity) bool {
        return isValidPart(self.name) and isValidPart(self.email);
    }

    /// The env vars that make git record this identity.
    pub fn envVars(self: Identity) [4][2][]const u8 {
        return .{
            .{ "GIT_AUTHOR_NAME", self.name },
            .{ "GIT_AUTHOR_EMAIL", self.email },
            .{ "GIT_COMMITTER_NAME", self.name },
            .{ "GIT_COMMITTER_EMAIL", self.email },
        };
    }
};

fn isValidPart(value: []const u8) bool {
    if (std.mem.trim(u8, value, &std.ascii.whitespace).len == 0) return false;
    const view = std.unicode.Utf8View.init(value) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| {
        // Unicode's control characters (Cc): C0, DEL & C1.
        if (c == '<' or c == '>' or c < 0x20 or (c >= 0x7f and c <= 0x9f)) return false;
    }
    return true;
}

const testing = std.testing;

test "rejects what cannot go in an ident line" {
    const cases = [_][2][]const u8{
        .{ "", "a@x" },     .{ "a", " " },     .{ "a <b>", "a@x" },   .{ "a", "a@x>" },
        .{ "a\nb", "a@x" }, .{ "a", "a@x\t" }, .{ "a\u{85}", "a@x" }, .{ "a\xff", "a@x" },
    };
    for (cases) |case| try testing.expectError(error.InvalidIdentity, Identity.init(case[0], case[1]));
    try testing.expectEqualStrings("Jane Doe", (try Identity.init("Jane Doe", "jane@example.com")).name);
    try testing.expectEqualStrings("Zoë", (try Identity.init("Zoë", "zoe@example.com")).name);
    try testing.expect(Identity.default.isValid());
}
