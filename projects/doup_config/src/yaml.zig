//! YAML for configs, with yayl: reading YAML into a `std.json.Value`, writing one back out, & `patch`, which saves a
//! config back to the YAML it was loaded from without losing the file's comments & formatting.

const std = @import("std");
const json = std.json;
const Allocator = std.mem.Allocator;
const yayl = @import("yayl");
const errors = @import("errors.zig");

/// Parses the first document of `text` (YAML 1.2, core schema) into a JSON value. An empty document is `null`.
pub fn parse(arena: Allocator, text: []const u8, diag: ?*errors.Diagnostics) errors.Error!json.Value {
    var yaml_diag: yayl.Diag = .{ .allocator = arena };
    const doc = yayl.Document.parseDiag(arena, text, &yaml_diag) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const cause = yaml_diag.render(arena) catch @errorName(err);
            return errors.fail(diag, error.ParseYaml, .{ .parse = .{ .cause = std.mem.trimEnd(u8, cause, "\n") } });
        },
    };
    const root = doc.root orelse return .null;
    const value = yayl.value.nodeToValue(arena, root) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return errors.fail(diag, error.ParseYaml, .{ .parse = .{ .cause = @errorName(err) } }),
    };
    return fromYaml(arena, value);
}

fn fromYaml(arena: Allocator, value: yayl.value.Value) Allocator.Error!json.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .int => |i| .{ .integer = i },
        .bigint => |text| .{ .number_string = text },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .sequence => |items| blk: {
            var array: json.Array = .init(arena);
            for (items) |item| try array.append(try fromYaml(arena, item));
            break :blk .{ .array = array };
        },
        .mapping => |pairs| blk: {
            var object: json.ObjectMap = .empty;
            for (pairs) |pair| try object.put(arena, pair.key, try fromYaml(arena, pair.value));
            break :blk .{ .object = object };
        },
    };
}

fn toYaml(arena: Allocator, value: json.Value) Allocator.Error!yayl.value.Value {
    return switch (value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .number_string => |text| .{ .bigint = text },
        .float => |f| .{ .float = f },
        .string => |s| .{ .string = s },
        .array => |array| blk: {
            const items = try arena.alloc(yayl.value.Value, array.items.len);
            for (array.items, items) |item, *slot| slot.* = try toYaml(arena, item);
            break :blk .{ .sequence = items };
        },
        .object => |object| blk: {
            const pairs = try arena.alloc(yayl.value.Value.Pair, object.count());
            for (object.keys(), object.values(), pairs) |key, item, *slot| slot.* = .{ .key = key, .value = try toYaml(arena, item) };
            break :blk .{ .mapping = pairs };
        },
    };
}

/// Writes `value` as a YAML document, keys in the order the value has them.
pub fn stringify(arena: Allocator, value: json.Value) Allocator.Error![]const u8 {
    var doc: yayl.Document = .init(arena);
    doc.root = yayl.value.toNode(&doc, try toYaml(arena, value)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // Every JSON value has a YAML node.
    };
    return doc.write(arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // A document built from nodes is always writable.
    };
}

/// Whether two JSON values are the same, objects comparing by key, regardless of order.
pub fn eql(a: json.Value, b: json.Value) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .null => true,
        .bool => |x| x == b.bool,
        .integer => |x| x == b.integer,
        .float => |x| x == b.float,
        .number_string => |x| std.mem.eql(u8, x, b.number_string),
        .string => |x| std.mem.eql(u8, x, b.string),
        .array => |x| x.items.len == b.array.items.len and for (x.items, b.array.items) |l, r| {
            if (!eql(l, r)) break false;
        } else true,
        .object => |x| x.count() == b.object.count() and for (x.keys(), x.values()) |key, l| {
            const r = b.object.get(key) orelse break false;
            if (!eql(l, r)) break false;
        } else true,
    };
}

/// `original` YAML edited so it reads the same as `new` (YAML too), touching only the values that differ, so
/// everything else (comments, blank lines, quoting, key order, ...) is kept as written. Values that are new or replaced
/// are written the way `stringify` would.
///
/// `null` when that isn't possible, eg: either doesn't parse or isn't a mapping, or the edited YAML doesn't read back
/// the same as `new`. The caller should then use `new` as is.
pub fn patch(arena: Allocator, original: []const u8, new: []const u8) ?[]const u8 {
    return patchOrFail(arena, original, new) catch null;
}

fn patchOrFail(arena: Allocator, original: []const u8, new: []const u8) ![]const u8 {
    const old_value = try parse(arena, original, null);
    const new_value = try parse(arena, new, null);
    if (old_value != .object or new_value != .object) return error.NotAMapping;

    var doc = try yayl.Document.parse(arena, original);
    var patcher: Patcher = .{ .arena = arena, .doc = &doc, .editor = .init(&doc) };
    try patcher.patchObject(old_value.object, new_value.object);

    // Only trust the edits when they read back as intended.
    const patched = try doc.write(arena);
    if (!eql(try parse(arena, patched, null), new_value)) return error.PatchMismatch;
    return patched;
}

const Patcher = struct {
    arena: Allocator,
    doc: *yayl.Document,
    editor: yayl.edit.Editor,
    /// The edit path of the value being patched, eg: `$["ecosystems"][1]`.
    path: std.ArrayList(u8) = .empty,

    fn patchObject(self: *Patcher, old: json.ObjectMap, new: json.ObjectMap) anyerror!void {
        for (old.keys()) |key| {
            if (new.contains(key)) continue;
            const len = try self.pushKey(key);
            defer self.path.shrinkRetainingCapacity(len);
            try self.editor.delete(self.path.items);
        }
        for (new.keys(), new.values()) |key, value| {
            const len = try self.pushKey(key);
            defer self.path.shrinkRetainingCapacity(len);
            if (old.get(key)) |old_value| {
                if (eql(old_value, value)) continue;
                if (try self.patchInPlace(old_value, value)) continue;
            }
            try self.editor.set(self.path.items, try self.node(value));
        }
    }

    fn patchArray(self: *Patcher, old: []const json.Value, new: []const json.Value) anyerror!void {
        for (old[0..@min(old.len, new.len)], new[0..@min(old.len, new.len)], 0..) |old_value, value, index| {
            if (eql(old_value, value)) continue;
            const len = try self.pushIndex(index);
            defer self.path.shrinkRetainingCapacity(len);
            if (try self.patchInPlace(old_value, value)) continue;
            try self.editor.set(self.path.items, try self.node(value));
        }
        for (new[@min(old.len, new.len)..]) |value| {
            try self.editor.apply(&.{.{ .append = .{ .sequence = try self.root(), .value = try self.node(value) } }});
        }
        var index = old.len;
        while (index > new.len) {
            index -= 1;
            const len = try self.pushIndex(index);
            defer self.path.shrinkRetainingCapacity(len);
            try self.editor.delete(self.path.items);
        }
    }

    /// Edits the collection at the current path from `old` into `new`, `false` if they aren't the same kind.
    fn patchInPlace(self: *Patcher, old: json.Value, new: json.Value) anyerror!bool {
        if (old == .object and new == .object) {
            try self.patchObject(old.object, new.object);
            return true;
        }
        if (old == .array and new == .array) {
            try self.patchArray(old.array.items, new.array.items);
            return true;
        }
        return false;
    }

    fn node(self: *Patcher, value: json.Value) !*yayl.Node {
        return yayl.value.toNode(self.doc, try toYaml(self.arena, value));
    }

    /// The current path, `$` for the root.
    fn root(self: *Patcher) ![]const u8 {
        return if (self.path.items.len == 0) "$" else self.path.items;
    }

    fn pushKey(self: *Patcher, key: []const u8) !usize {
        const len = self.path.items.len;
        if (len == 0) try self.path.append(self.arena, '$');
        // Keys are quoted so any key can be addressed, but there's no escaping, so not one holding both quotes.
        const quote: u8 = if (std.mem.indexOfScalar(u8, key, '"') == null) '"' else if (std.mem.indexOfScalar(u8, key, '\'') == null) '\'' else return error.UnaddressableKey;
        try self.path.print(self.arena, "[{c}{s}{c}]", .{ quote, key, quote });
        return len;
    }

    fn pushIndex(self: *Patcher, index: usize) !usize {
        const len = self.path.items.len;
        if (len == 0) try self.path.append(self.arena, '$');
        try self.path.print(self.arena, "[{d}]", .{index});
        return len;
    }
};

const testing = std.testing;

fn expectPatched(arena: Allocator, original: []const u8, new: []const u8) ![]const u8 {
    const out = patch(arena, original, new) orelse return error.PatchFailed;
    try testing.expect(eql(try parse(arena, out, null), try parse(arena, new, null)));
    return out;
}

test "parse reads yaml into json values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const value = try parse(arena.allocator(), "a: 1\nb: [x, 'true', true, ~, 1.5]\nc: { d: on }\n", null);
    try @import("env.zig").expectJson("{\"a\":1,\"b\":[\"x\",\"true\",true,null,1.5],\"c\":{\"d\":\"on\"}}", value);
    try testing.expectEqual(json.Value.null, try parse(arena.allocator(), "", null));
}

test "parse errors say where" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var diag: errors.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.ParseYaml, parse(arena.allocator(), "platform: [unclosed", &diag));
    try testing.expect(diag.detail.parse.cause.len > 0);
}

test "stringify round trips, quoting strings that would read back as something else" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = try json.parseFromSliceLeaky(json.Value, a,
        \\{"s":"true","n":"1.10","k":"-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----\n","r":"${env:X}","l":[{"use":"doup:cargo@^1"}],"e":{},"i":3}
    , .{});
    const text = try stringify(a, value);
    try testing.expect(eql(value, try parse(a, text, null)));
}

test "appends to a sequence keeping comments" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try expectPatched(arena.allocator(),
        \\# The repo's config.
        \\$schema: ./schema.json
        \\
        \\platform:
        \\  use: doup:github # the platform
        \\
        \\ecosystems:
        \\  # Rust
        \\  - use: doup:cargo@1
        \\
    ,
        \\$schema: ./schema.json
        \\platform:
        \\  use: doup:github
        \\ecosystems:
        \\- use: doup:cargo@1
        \\- use: doup:npm@2
        \\  registry: ghcr.io/acme
        \\  with:
        \\    a: ${secret:b}
        \\
    );
    try testing.expectEqualStrings(
        \\# The repo's config.
        \\$schema: ./schema.json
        \\
        \\platform:
        \\  use: doup:github # the platform
        \\
        \\ecosystems:
        \\  # Rust
        \\  - use: doup:cargo@1
        \\  - use: doup:npm@2
        \\    registry: ghcr.io/acme
        \\    with:
        \\      a: ${secret:b}
        \\
    , out);
}

test "appends to a flow sequence" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try expectPatched(
        arena.allocator(),
        "platform: { use: doup:github }\necosystems: [{ use: doup:cargo }]\n",
        "platform:\n  use: doup:github\necosystems:\n- use: doup:cargo\n- use: doup:npm\n",
    );
    try testing.expect(std.mem.startsWith(u8, out, "platform: { use: doup:github }\n"));
}

test "edits, removes and adds values" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const out = try expectPatched(
        arena.allocator(),
        "a: 1 # one\nb:\n  c: x # see\n  d: [1, 2]\ne: gone\nl:\n  - 1\n  - 2\n",
        "a: 2\nb:\n  c: y\n  d: [1]\nf: true\nl: [1]\n",
    );
    try testing.expect(std.mem.indexOf(u8, out, "# one") != null);
    try testing.expect(std.mem.indexOf(u8, out, "# see") != null);
}

test "gives up without a mapping on both sides" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(null, patch(arena.allocator(), "- a\n", "a: 1\n"));
    try testing.expectEqual(null, patch(arena.allocator(), "a: 1\n", "- a\n"));
    try testing.expectEqual(null, patch(arena.allocator(), "a: [\n", "a: 1\n"));
}
