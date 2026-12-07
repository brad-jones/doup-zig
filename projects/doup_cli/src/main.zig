const std = @import("std");

const doup_core = @import("doup_core");

pub fn main(init: std.process.Init) !void {
    try doup_core.println(init.io, "Hello World");
}
