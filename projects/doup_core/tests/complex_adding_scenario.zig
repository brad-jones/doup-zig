const std = @import("std");

const doup_core = @import("doup_core");

test "complex_adding_scenario" {
    try std.testing.expect(doup_core.add(30, 70) == 100);
}
