//! Validates a config against its JSON schema, with zig-jsonschema.
//!
//! zig-jsonschema compiles `pattern`s with mvzr, a small regex engine with limits & quirks of its own (no `\w` in a
//! character set, at most 64 operations, limited backtracking), so the schemas' patterns are written to suit it. Every
//! pattern is covered by the bot & repo tests: when changing one, check it still accepts & rejects what it should.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const jsonschema = @import("jsonschema");
const errors = @import("errors.zig");

/// Validates `instance` against the JSON schema `schema_json`, failing with `SchemaViolation` for the first
/// violation. The violation names where it is (a JSON pointer) but never the offending value, which may be a secret.
pub fn validate(arena: Allocator, schema_json: []const u8, instance: json.Value, diag: ?*errors.Diagnostics) errors.Error!void {
    const schema_value = json.parseFromSliceLeaky(json.Value, arena, schema_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // The schemas are embedded & covered by tests.
    };
    const schema = jsonschema.parseSchema(arena, schema_value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // The schemas are embedded & covered by tests.
    };
    const result = jsonschema.validate(arena, instance, schema);
    if (result.isValid()) return;
    const first = result.errors.items[0];
    return errors.fail(diag, error.SchemaViolation, .{ .schema = .{
        .pointer = try toPointer(arena, first.instance_path),
        .message = first.message,
    } });
}

/// zig-jsonschema writes array indexes as `[n]`, eg: `/repos[0]/auth`, a JSON pointer has them as `/n`.
fn toPointer(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (path) |b| switch (b) {
        '[' => try out.append(arena, '/'),
        ']' => {},
        else => try out.append(arena, b),
    };
    return out.items;
}

const testing = std.testing;

test "the first violation is reported as a json pointer, without the value" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const schema =
        \\{ "type": "object", "properties": { "items": { "type": "array", "items": { "type": "string", "minLength": 3 } } } }
    ;
    const ok = try json.parseFromSliceLeaky(json.Value, arena.allocator(), "{\"items\":[\"abc\"]}", .{});
    try validate(arena.allocator(), schema, ok, null);

    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const bad = try json.parseFromSliceLeaky(json.Value, arena.allocator(), "{\"items\":[\"abc\",\"hunter2\",\"x\"]}", .{});
    try testing.expectError(error.SchemaViolation, validate(arena.allocator(), schema, bad, &diag));
    try testing.expectEqualStrings("/items/2", diag.detail.schema.pointer);
    try testing.expectEqualStrings("string is too short", diag.detail.schema.message);
}
