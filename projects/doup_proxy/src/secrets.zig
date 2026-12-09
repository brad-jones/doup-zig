//! Swaps placeholders for secrets in the headers of a request, & secrets back for placeholders in a response.
//!
//! A placeholder is found as is, or within a base64 (or base64url) encoded part of a header value, eg: the
//! credentials of `Authorization: Basic dXNlcjpkb3VwXy4uLg==`, which are rewritten with the secret in its place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rules = @import("rules.zig");
const Rule = rules.Rule;
const Destination = rules.Destination;
const headers_mod = @import("headers.zig");
const Headers = headers_mod.Headers;

const base64_std = std.base64.standard_no_pad;
const base64_url = std.base64.url_safe_no_pad;

/// A secret, as far as finding its placeholder & where it may be sent goes.
pub const Secret = struct {
    name: []const u8,
    placeholder: []const u8,
    hosts: []const Rule,
};

/// The secrets whose placeholder is in any of `headers`, as indices into `secrets`.
pub fn used(allocator: Allocator, headers: Headers, secrets: []const Secret) Allocator.Error![]usize {
    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);
    if (secrets.len == 0) return out.toOwnedSlice(allocator);
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const runs = try arena.allocator().alloc([]Encoded, headers.len());
    for (headers.items(), runs) |header, *value_runs| value_runs.* = try encodedRuns(arena.allocator(), header.value);
    for (secrets, 0..) |secret, index| {
        for (headers.items(), runs) |header, value_runs| {
            if (hasPlaceholder(header.value, value_runs, secret.placeholder)) {
                try out.append(allocator, index);
                break;
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

/// The first of `used_secrets` (see `used`) that may not be sent to `dest`, as the reason to deny the request.
pub fn checkHosts(allocator: Allocator, secrets: []const Secret, used_secrets: []const usize, dest: Destination) Allocator.Error!?[]const u8 {
    for (used_secrets) |index| {
        const secret = secrets[index];
        for (secret.hosts) |rule| {
            if (rule.matches(dest)) break;
        } else {
            const bracketed = std.mem.indexOfScalar(u8, dest.host, ':') != null;
            return try std.fmt.allocPrint(allocator, "secret {s} may not be sent to {s}{s}{s}:{d}", .{
                secret.name, if (bracketed) "[" else "", dest.host, if (bracketed) "]" else "", dest.port,
            });
        }
    }
    return null;
}

/// A value to swap for another, eg: a placeholder for its secret.
pub const Replacement = struct {
    from: []const u8,
    to: []const u8,
};

/// Replaces every placeholder in `headers` with its secret, `replacements` being `from` a placeholder `to` its secret.
/// The new values are allocated with `allocator`.
///
/// Fails with `InvalidHeader` when a secret would make a header invalid (eg: it holds a newline), setting
/// `invalid_header` to the header's name. The error never holds the secret.
pub fn inject(allocator: Allocator, headers: *Headers, replacements: []const Replacement, invalid_header: ?*[]const u8) error{ InvalidHeader, OutOfMemory }!void {
    if (replacements.len == 0) return;
    var arena: std.heap.ArenaAllocator = .init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();
    for (headers.list.items) |*header| {
        const bytes = header.value;
        const runs = try encodedRuns(scratch, bytes);
        var found: std.ArrayList(Replacement) = .empty;
        for (replacements) |replacement| {
            if (hasPlaceholder(bytes, runs, replacement.from)) try found.append(scratch, replacement);
        }
        if (found.items.len == 0) continue;

        var rewritten: std.ArrayList(u8) = .empty;
        var last: usize = 0;
        for (runs) |run| {
            if (!containsAny(run.decoded, found.items)) continue;
            var decoded: []const u8 = run.decoded;
            for (found.items) |replacement| decoded = try std.mem.replaceOwned(u8, scratch, decoded, replacement.from, replacement.to);
            try rewritten.appendSlice(scratch, bytes[last..run.start]);
            try rewritten.appendSlice(scratch, try run.encode(scratch, decoded));
            last = run.end;
        }
        try rewritten.appendSlice(scratch, bytes[last..]);
        var value: []const u8 = rewritten.items;
        for (found.items) |replacement| value = try std.mem.replaceOwned(u8, scratch, value, replacement.from, replacement.to);

        if (!headers_mod.isValidValue(value)) {
            if (invalid_header) |name| name.* = header.name;
            return error.InvalidHeader;
        }
        header.value = try allocator.dupe(u8, value);
    }
}

/// Replaces real secret values in response headers with their placeholders, eg: when a server echoes a token back, so
/// the plugin never sees it. `reals` are `from` a secret `to` its placeholder. The new values are allocated with
/// `allocator`.
pub fn scrub(allocator: Allocator, headers: *Headers, reals: []const Replacement) Allocator.Error!void {
    for (headers.list.items) |*header| {
        var value: []const u8 = header.value;
        for (reals) |real| {
            // Very short values would mangle unrelated headers & can't meaningfully leak anyway.
            if (real.from.len < 4 or std.mem.indexOf(u8, value, real.from) == null) continue;
            value = try std.mem.replaceOwned(u8, allocator, value, real.from, real.to);
        }
        if (value.ptr != header.value.ptr and headers_mod.isValidValue(value)) header.value = value;
    }
}

/// A run of base64/base64url characters in a header value, that decodes & re-encodes to itself.
const Encoded = struct {
    start: usize,
    end: usize,
    url: bool,
    padded: bool,
    decoded: []const u8,

    fn encode(self: Encoded, allocator: Allocator, decoded: []const u8) Allocator.Error![]const u8 {
        const encoder = if (self.url) base64_url.Encoder else base64_std.Encoder;
        const body_len = encoder.calcSize(decoded.len);
        const padding = if (self.padded) (4 - body_len % 4) % 4 else 0;
        const out = try allocator.alloc(u8, body_len + padding);
        _ = encoder.encode(out[0..body_len], decoded);
        @memset(out[body_len..], '=');
        return out;
    }
};

fn isBase64(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '+' or byte == '/' or byte == '_' or byte == '-';
}

/// Every run of 8 or more base64 characters (plus up to 2 `=`) in `value` that's really base64, rather than a word.
fn encodedRuns(allocator: Allocator, value: []const u8) Allocator.Error![]Encoded {
    var runs: std.ArrayList(Encoded) = .empty;
    var i: usize = 0;
    while (i < value.len) {
        if (!isBase64(value[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < value.len and isBase64(value[i])) i += 1;
        const body_end = i;
        if (body_end - start < 8) continue;
        while (i < value.len and value[i] == '=' and i - body_end < 2) i += 1;
        const body = value[start..body_end];
        const url = std.mem.indexOfAny(u8, body, "-_") != null;
        if (url and std.mem.indexOfAny(u8, body, "+/") != null) continue;
        const codecs = if (url) base64_url else base64_std;
        const decoded_len = codecs.Decoder.calcSizeForSlice(body) catch continue;
        const decoded = try allocator.alloc(u8, decoded_len);
        codecs.Decoder.decode(decoded, body) catch continue;
        // Only treat it as base64 when it round-trips, otherwise it is just a word.
        const reencoded = try allocator.alloc(u8, codecs.Encoder.calcSize(decoded.len));
        if (!std.mem.eql(u8, codecs.Encoder.encode(reencoded, decoded), body)) continue;
        // Padded base64 is always a multiple of 4 long, so one that is (padding or not) is taken to be padded.
        try runs.append(allocator, .{ .start = start, .end = i, .url = url, .padded = (i - start) % 4 == 0, .decoded = decoded });
    }
    return runs.toOwnedSlice(allocator);
}

fn hasPlaceholder(value: []const u8, runs: []const Encoded, placeholder: []const u8) bool {
    if (contains(value, placeholder)) return true;
    for (runs) |run| {
        if (contains(run.decoded, placeholder)) return true;
    }
    return false;
}

fn containsAny(haystack: []const u8, replacements: []const Replacement) bool {
    for (replacements) |replacement| {
        if (contains(haystack, replacement.from)) return true;
    }
    return false;
}

fn contains(haystack: []const u8, needle: []const u8) bool {
    return needle.len > 0 and std.mem.indexOf(u8, haystack, needle) != null;
}

const testing = std.testing;

const test_placeholder = "doup_0123456789abcdef0123456789abcdef01234567";

fn testSecrets(arena: Allocator) ![]const Secret {
    const secrets = try arena.alloc(Secret, 1);
    secrets[0] = .{ .name = "token", .placeholder = test_placeholder, .hosts = try rules.parseAll(arena, &.{"api.github.com"}, null) };
    return secrets;
}

fn base64Alloc(arena: Allocator, codecs: std.base64.Codecs, text: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, codecs.Encoder.calcSize(text.len));
    return codecs.Encoder.encode(out, text);
}

test "replaces plain placeholders" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var headers = try Headers.fromSlice(a, &.{
        .{ .name = "authorization", .value = "Bearer " ++ test_placeholder },
        .{ .name = "x-other", .value = "keep" },
    });
    try testing.expectEqualSlices(usize, &.{0}, try used(a, headers, try testSecrets(a)));
    try inject(a, &headers, &.{.{ .from = test_placeholder, .to = "ghp_real" }}, null);
    try testing.expectEqualStrings("Bearer ghp_real", headers.get("authorization").?);
    try testing.expectEqualStrings("keep", headers.get("x-other").?);
}

test "replaces placeholders within base64" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const encoded = try base64Alloc(a, std.base64.standard, "x-access-token:" ++ test_placeholder);
    var headers = try Headers.fromSlice(a, &.{.{ .name = "authorization", .value = try std.fmt.allocPrint(a, "Basic {s}", .{encoded}) }});
    try testing.expectEqualSlices(usize, &.{0}, try used(a, headers, try testSecrets(a)));
    try inject(a, &headers, &.{.{ .from = test_placeholder, .to = "s3cr3t!" }}, null);
    const expected = try base64Alloc(a, std.base64.standard, "x-access-token:s3cr3t!");
    try testing.expect(std.mem.endsWith(u8, expected, "=")); // the test needs padding
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Basic {s}", .{expected}), headers.get("authorization").?);

    const url = try base64Alloc(a, base64_url, "??>>" ++ test_placeholder);
    try testing.expect(std.mem.indexOfAny(u8, url, "-_") != null); // the test needs a base64url only character
    var url_headers = try Headers.fromSlice(a, &.{.{ .name = "x-token", .value = url }});
    try inject(a, &url_headers, &.{.{ .from = test_placeholder, .to = "s3cr3t" }}, null);
    try testing.expectEqualStrings(try base64Alloc(a, base64_url, "??>>s3cr3t"), url_headers.get("x-token").?);
}

test "words are not mistaken for base64" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var headers = try Headers.fromSlice(a, &.{.{ .name = "user-agent", .value = "Mozilla/5.0 something-else" }});
    try inject(a, &headers, &.{.{ .from = test_placeholder, .to = "x" }}, null);
    try testing.expectEqualStrings("Mozilla/5.0 something-else", headers.get("user-agent").?);
    try testing.expectEqual(@as(usize, 0), (try used(a, headers, try testSecrets(a))).len);
}

test "secrets may only go to their hosts" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const headers = try Headers.fromSlice(a, &.{.{ .name = "authorization", .value = "Bearer " ++ test_placeholder }});
    const secrets = try testSecrets(a);
    const in_use = try used(a, headers, secrets);
    try testing.expectEqual(@as(?[]const u8, null), try checkHosts(a, secrets, in_use, .{ .host = "api.github.com", .port = 443 }));
    try testing.expectEqualStrings("secret token may not be sent to evil.com:443", (try checkHosts(a, secrets, in_use, .{ .host = "evil.com", .port = 443 })).?);
    try testing.expectEqualStrings("secret token may not be sent to [::1]:443", (try checkHosts(a, secrets, in_use, .{ .host = "::1", .port = 443 })).?);
}

test "secrets that would break a header are an error" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var headers = try Headers.fromSlice(a, &.{.{ .name = "authorization", .value = "Bearer " ++ test_placeholder }});
    var name: []const u8 = "";
    try testing.expectError(error.InvalidHeader, inject(a, &headers, &.{.{ .from = test_placeholder, .to = "a\nb" }}, &name));
    try testing.expectEqualStrings("authorization", name);
    try testing.expectEqualStrings("Bearer " ++ test_placeholder, headers.get("authorization").?);
}

test "scrubs echoed secrets" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var headers = try Headers.fromSlice(a, &.{
        .{ .name = "x-echo", .value = "token=ghp_real" },
        .{ .name = "x-short", .value = "abc" },
    });
    try scrub(a, &headers, &.{ .{ .from = "ghp_real", .to = test_placeholder }, .{ .from = "abc", .to = "nope" } });
    try testing.expectEqualStrings("token=" ++ test_placeholder, headers.get("x-echo").?);
    try testing.expectEqualStrings("abc", headers.get("x-short").?);
}
