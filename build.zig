const std = @import("std");

/// Every directory under `projects/` is a project, its layout decides what gets built:
///
///   projects/<name>/src/root.zig  -> public module `<name>`, importable by everything else
///   projects/<name>/src/main.zig  -> executable `<name>` (minus any `_cli` suffix, eg: doup_cli -> doup)
///   projects/<name>/tests/*.zig   -> one integration test binary per file
///
/// Unit tests live inline in the `src/` files, every other `src/**/*.zig` file gets its own unit test binary.
/// `-Doptimize` applies to the test binaries too (but for `root.zig`s, whose modules the release builds share), eg: for
/// benchmarks.
///
/// A project's modules can only import what its sources `@import` by name (other projects & the dependencies in
/// build.zig.zon), found by scanning them. So a dependency is only built & linked into what uses it, eg: zwasm (which
/// links libc) never ends up in the proxy's static binary.
///
/// `-Dtest-reporter=pretty` swaps Zig's test runner for `build/test_runner.zig`, which lists every test Bun-style.
///
/// `zig build release` builds every executable for every target in `release_targets` (or its own, see
/// `release_target_overrides`), `zig build release:<exe>` just the one.
const Project = struct {
    name: []const u8,
    dir: []const u8,
    has_root: bool,
    has_main: bool,
    has_tests: bool,
    /// Every name its `src/` & `tests/` files `@import`, other than files, eg: `std`, `doup_proxy` or `zwasm`.
    imports: []const []const u8,

    /// The modules of `all` that this project imports.
    fn importsFrom(project: Project, b: *std.Build, all: []const std.Build.Module.Import) ![]const std.Build.Module.Import {
        var used: std.ArrayList(std.Build.Module.Import) = .empty;
        for (all) |import| {
            if (isInList(project.imports, import.name)) try used.append(b.allocator, import);
        }
        return used.items;
    }
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const projects = try discoverProjects(b);

    // Every dependency declared in build.zig.zon is importable by name, so adding one needs no change here (unless its
    // build.zig doesn't follow the conventions, see `dep_overrides`, or it's only a file, see `embedded_deps`).
    // NB: this expects each dependency to expose a module named after the dependency itself (the Zig convention).
    var import_list: std.ArrayList(std.Build.Module.Import) = .empty;
    var dep_imports: std.ArrayList(std.Build.Module.Import) = .empty;
    for (b.available_deps) |available| {
        if (embeddedFile(available[0])) |file| {
            try dep_imports.append(b.allocator, .{ .name = available[0], .module = embedModule(b, b.dependency(available[0], .{}).path(file)) });
            continue;
        }
        // Zig fails the build when a dependency is passed an option it doesn't declare.
        const override = depOverride(available[0]);
        const dep = if (!override.target)
            b.dependency(available[0], .{})
        else if (!override.optimize)
            b.dependency(available[0], .{ .target = target })
        else
            b.dependency(available[0], .{ .target = target, .optimize = optimize });
        try dep_imports.append(b.allocator, .{ .name = available[0], .module = dep.module(override.module orelse available[0]) });
    }
    try import_list.appendSlice(b.allocator, dep_imports.items);

    // `@import("build_options").version` is the workspace's version, from build.zig.zon, eg: the proxy's image tag.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", try readVersion(b));
    try import_list.append(b.allocator, .{ .name = "build_options", .module = build_options.createModule() });

    // Define the public modules, one per project with a src/root.zig
    const LibModule = struct { project: Project, module: *std.Build.Module };
    var libs: std.ArrayList(LibModule) = .empty;
    for (projects) |project| {
        if (!project.has_root) continue;
        const module = b.addModule(project.name, .{
            .root_source_file = b.path(b.pathJoin(&.{ project.dir, "src/root.zig" })),
            .target = target,
        });
        try libs.append(b.allocator, .{ .project = project, .module = module });
        try import_list.append(b.allocator, .{ .name = project.name, .module = module });
    }

    // Let the public modules import each other & the dependencies, those they use at least.
    const imports = import_list.items;
    for (libs.items) |lib| {
        for (try lib.project.importsFrom(b, imports)) |import| {
            if (import.module != lib.module) lib.module.addImport(import.name, import.module);
        }
    }

    // Define the executables, one per project with a src/main.zig
    const Exe = struct { project: Project, name: []const u8, artifact: *std.Build.Step.Compile };
    var exes: std.ArrayList(Exe) = .empty;
    for (projects) |project| {
        if (!project.has_main) continue;
        const name = exeName(project.name);
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.pathJoin(&.{ project.dir, "src/main.zig" })),
                .target = target,
                .optimize = optimize,
                .imports = try project.importsFrom(b, imports),
            }),
        });
        b.installArtifact(exe);
        try exes.append(b.allocator, .{ .project = project, .name = name, .artifact = exe });

        // Build & immediately run the app
        // eg: zig build run:doup -- --arg1 foo
        const run_cmd = b.addRunArtifact(exe);
        run_cmd.step.dependOn(b.getInstallStep());
        run_cmd.addPassthruArgs();
        b.step(b.fmt("run:{s}", .{name}), b.fmt("Run the {s} app", .{name})).dependOn(&run_cmd.step);
    }

    // Split the test steps into unit and integration tests for better organization and selective execution.
    const unit_test_step = b.step("test:unit", "Run all workspace unit tests");
    const integration_test_step = b.step("test:integration", "Run all workspace integration tests");

    // Optional filter so editors can run a single test, eg: zig build test -Dtest-filter="basic add"
    const test_filters = b.option([]const []const u8, "test-filter", "Only run tests matching this filter") orelse &.{};

    // Source file being debugged, used by `zig build test:debug` to pick the matching test binary.
    const debug_test_file = b.option([]const u8, "test-file", "Source file whose tests `test:debug` should build");
    const debug_test_step = b.step("test:debug", "Build the test binary for -Dtest-file at zig-out/bin/debug-unit-tests");

    // Zig's default runner is cached & quiet, `pretty` always runs & lists every test, eg: for the Taskfile.
    const TestReporter = enum { default, pretty };
    const test_reporter = b.option(TestReporter, "test-reporter", "How to report test results, pretty lists every test") orelse .default;

    // Each entry is one test binary. `match` is a substring of the source path(s) it covers,
    // which is how `test:debug` finds the right binary for the file open in the editor.
    // `root` is the module's root source file, the pretty reporter groups tests by file relative to it.
    const TestSuite = struct { match: []const u8, root: []const u8, module: *std.Build.Module, step: *std.Build.Step };
    var suites: std.ArrayList(TestSuite) = .empty;

    // Unit tests live inline in the module sources
    for (libs.items) |lib| {
        try suites.append(b.allocator, .{
            .match = b.pathJoin(&.{ lib.project.dir, "src" }),
            .root = b.pathJoin(&.{ lib.project.dir, "src/root.zig" }),
            .module = lib.module,
            .step = unit_test_step,
        });
    }
    for (exes.items) |exe| {
        // When the project also has a root.zig, narrow the match so `test:debug` can tell the two binaries apart.
        try suites.append(b.allocator, .{
            .match = b.pathJoin(&.{ exe.project.dir, if (exe.project.has_root) "src/main.zig" else "src" }),
            .root = b.pathJoin(&.{ exe.project.dir, "src/main.zig" }),
            .module = exe.artifact.root_module,
            .step = unit_test_step,
        });
    }

    // Zig only collects the tests of files the root file actually uses, so a file that root.zig/main.zig merely
    // re-exports (eg: `pub const x = @import("x.zig");`) would have its tests silently skipped.
    // So every other *.zig file under src/ (recursively) becomes its own unit test binary,
    // which is how tests in any such file get discovered without any registration.
    // As a binary also collects the tests of the files its root uses, each binary is filtered to the tests of its own
    // root file (see `ownTestsFilter`), so each test runs once.
    // NB: such a file can only import siblings & children, a `../` import would escape its module root.
    for (projects) |project| {
        const src_path = b.pathJoin(&.{ project.dir, "src" });
        if (!try exists(b, src_path)) continue;
        var src_dir = try b.root.root_dir.handle.openDir(b.graph.io, src_path, .{ .iterate = true });
        defer src_dir.close(b.graph.io);
        var walker = try src_dir.walk(b.allocator);
        defer walker.deinit();
        var files: std.ArrayList([]const u8) = .empty;
        while (try walker.next(b.graph.io)) |entry| {
            switch (entry.kind) {
                .directory => b.dependOnDirectoryMetadata(b.path(b.pathJoin(&.{ src_path, entry.path }))),
                .file => {
                    if (!std.mem.endsWith(u8, entry.path, ".zig")) continue;
                    if (std.mem.eql(u8, entry.path, "root.zig") or std.mem.eql(u8, entry.path, "main.zig")) continue;
                    try files.append(b.allocator, b.dupe(entry.path));
                },
                else => {},
            }
        }
        std.mem.sort([]const u8, files.items, {}, struct {
            fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
                return std.mem.lessThan(u8, lhs, rhs);
            }
        }.lessThan);
        for (files.items) |sub_path| {
            const file = b.pathJoin(&.{ src_path, sub_path });
            try suites.append(b.allocator, .{
                .match = file,
                .root = file,
                .step = unit_test_step,
                .module = b.createModule(.{
                    .root_source_file = b.path(file),
                    .target = target,
                    .optimize = optimize,
                    .imports = try project.importsFrom(b, imports),
                }),
            });
        }
    }

    // Integration tests live in each project's tests/ dir,
    // every *.zig file there is its own test binary that can only see the public modules.
    for (projects) |project| {
        if (!project.has_tests) continue;
        const dir_path = b.pathJoin(&.{ project.dir, "tests" });
        var dir = try b.root.root_dir.handle.openDir(b.graph.io, dir_path, .{ .iterate = true });
        defer dir.close(b.graph.io);
        var it = dir.iterate();
        while (try it.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".zig")) continue;
            const file = b.pathJoin(&.{ dir_path, entry.name });
            try suites.append(b.allocator, .{
                .match = file,
                .root = file,
                .step = integration_test_step,
                .module = b.createModule(.{
                    .root_source_file = b.path(file),
                    .target = target,
                    .optimize = optimize,
                    .imports = try project.importsFrom(b, imports),
                }),
            });
        }
    }

    // Only the most specific (longest) match is installed, eg: src/main.zig wins over src.
    var debug_match_len: usize = 0;
    var debug_tests: ?*std.Build.Step.Compile = null;
    for (suites.items) |suite| {
        // An explicit -Dtest-filter replaces the binary's own filter (Zig ORs filters), so may run a test more than once.
        const filters = if (test_filters.len > 0)
            test_filters
        else if (try ownTestsFilter(b, suite.root)) |own|
            try b.allocator.dupe([]const u8, &.{own})
        else
            &.{};
        const tests = b.addTest(.{
            .root_module = suite.module,
            .filters = filters,
            .test_runner = switch (test_reporter) {
                .default => null,
                .pretty => .{ .path = b.path("build/test_runner.zig"), .mode = .simple },
            },
        });
        const run_tests = b.addRunArtifact(tests);
        // So `zig build test -Dtarget=<other>` checks every test compiles for that target, running what the host can.
        run_tests.skip_foreign_checks = true;
        if (test_reporter == .pretty) {
            // Inheriting stdio streams the output live (one binary at a time) & means the step always re-runs.
            run_tests.stdio = .inherit;
            run_tests.addFileArg2(b.path(suite.root), .{ .prefix = "--root=", .make_absolute = true });
            run_tests.addArg(b.fmt("--display={s}", .{suite.root}));
        }
        suite.step.dependOn(&run_tests.step);

        if (debug_test_file) |file| {
            if (suite.match.len > debug_match_len and std.mem.find(u8, file, suite.match) != null) {
                debug_match_len = suite.match.len;
                debug_tests = tests;
            }
        }
    }
    if (debug_tests) |tests| {
        debug_test_step.dependOn(&b.addInstallArtifact(tests, .{
            .dest_sub_path = "debug-unit-tests",
        }).step);
    }

    // All tests together
    const test_step = b.step("test", "Run all unit & integration tests");
    test_step.dependOn(unit_test_step);
    test_step.dependOn(integration_test_step);

    // Build the release version of every executable for its target triples (see `release_targets`),
    // eg: zig build release, or just one: zig build release:doup_proxy
    const release_step = b.step("release", "Build the release binary of all CLIs for all target triples");
    for (exes.items) |exe| {
        const exe_release_step = b.step(b.fmt("release:{s}", .{exe.name}), b.fmt("Build the release binary of {s}", .{exe.name}));
        release_step.dependOn(exe_release_step);
        for (releaseTargets(exe.name)) |t| {
            const triple = try t.zigTriple(b.allocator);
            exe_release_step.dependOn(&b.addInstallArtifact(b.addExecutable(.{
                .name = exe.name,
                .root_module = b.createModule(.{
                    .root_source_file = exe.artifact.root_module.root_source_file.?,
                    .target = b.resolveTargetQuery(t),
                    .optimize = .safe,
                    .strip = true,
                    .imports = try exe.project.importsFrom(b, imports),
                }),
            }), .{
                .dest_dir = .{
                    .override = .{
                        .custom = triple,
                    },
                },
            }).step);
        }
    }
}

/// Every target triple an executable is released for, unless it's in `release_target_overrides`.
const release_targets = [_]std.Target.Query{
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .gnu },
    .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
    .{ .cpu_arch = .x86_64, .os_tag = .macos },
    .{ .cpu_arch = .aarch64, .os_tag = .macos },
    .{ .cpu_arch = .x86_64, .os_tag = .windows },
    .{ .cpu_arch = .aarch64, .os_tag = .windows },
};

/// Executables released for other targets than `release_targets`.
const release_target_overrides = [_]struct { exe: []const u8, targets: []const std.Target.Query }{
    // The proxy only ever runs in a (linux/amd64 or linux/arm64) container, as a static binary `FROM scratch`.
    .{ .exe = "doup_proxy", .targets = &.{
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .musl },
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .musl },
    } },
};

fn releaseTargets(exe_name: []const u8) []const std.Target.Query {
    for (release_target_overrides) |override| {
        if (std.mem.eql(u8, override.exe, exe_name)) return override.targets;
    }
    return &release_targets;
}

/// Dependencies that are just a file rather than a Zig package (no build.zig), each imported as a module of the same
/// name whose `contents` is the file's, eg: `@import("mozilla_roots").contents`.
const embedded_deps = [_]struct { name: []const u8, file: []const u8 }{
    // Mozilla's CA certificates, as curated by certifi, see projects/doup_proxy/README.md.
    .{ .name = "mozilla_roots", .file = "certifi/cacert.pem" },
};

fn embeddedFile(dep_name: []const u8) ?[]const u8 {
    for (embedded_deps) |embedded| {
        if (std.mem.eql(u8, embedded.name, dep_name)) return embedded.file;
    }
    return null;
}

/// A module whose `contents` is `file`.
fn embedModule(b: *std.Build, file: std.Build.LazyPath) *std.Build.Module {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(file, "contents");
    const root = files.add("root.zig", "pub const contents = @embedFile(\"contents\");\n");
    return b.createModule(.{ .root_source_file = root });
}

/// The `.version` of build.zig.zon.
fn readVersion(b: *std.Build) ![]const u8 {
    const source = try b.root.root_dir.handle.readFileAllocOptions(b.graph.io, "build.zig.zon", b.allocator, .limited(1024 * 1024), .of(u8), 0);
    // SAFETY: filled in by `fromSlice`, & only read when it fails.
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const manifest = std.zon.parse.fromSlice(struct { version: []const u8 }, .{
        .gpa = b.allocator,
        .arena = b.allocator,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| {
        if (err == error.ParseZon) diagnostics.log("build.zig.zon");
        return err;
    };
    return manifest.version;
}

/// Scans `projects/` for project directories, sorted by name so the build graph is deterministic.
fn discoverProjects(b: *std.Build) ![]const Project {
    const io = b.graph.io;
    const root = b.root.root_dir.handle;

    // The configure step is cached, so tell it to re-run when projects are added or removed.
    b.dependOnDirectoryMetadata(b.path("projects"));

    var names: std.ArrayList([]const u8) = .empty;
    var projects_dir = try root.openDir(io, "projects", .{ .iterate = true });
    defer projects_dir.close(io);
    var it = projects_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) try names.append(b.allocator, b.dupe(entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    var projects: std.ArrayList(Project) = .empty;
    for (names.items) |name| {
        const dir = b.pathJoin(&.{ "projects", name });
        const project: Project = .{
            .name = name,
            .dir = dir,
            .has_root = try exists(b, b.pathJoin(&.{ dir, "src/root.zig" })),
            .has_main = try exists(b, b.pathJoin(&.{ dir, "src/main.zig" })),
            .has_tests = try exists(b, b.pathJoin(&.{ dir, "tests" })),
            .imports = try scanImports(b, dir),
        };

        // Re-run configure when a project gains or loses a src/ or tests/ dir, root.zig, main.zig or test file.
        b.dependOnDirectoryMetadata(b.path(dir));
        if (try exists(b, b.pathJoin(&.{ dir, "src" }))) b.dependOnDirectoryMetadata(b.path(b.pathJoin(&.{ dir, "src" })));
        if (project.has_tests) b.dependOnDirectoryMetadata(b.path(b.pathJoin(&.{ dir, "tests" })));

        try projects.append(b.allocator, project);
    }
    return projects.items;
}

/// A `--test-filter` that keeps only the tests declared in `root_file` (& its containers) out of every test Zig collects
/// for a binary rooted at it, which includes the tests of every file it uses.
///
/// A test's fully qualified name starts with its file's namespace, its path from the module's root dir with `.` for
/// `/` & no `.zig`, eg: `bot.test.parses yaml`, `bot.Parser.test.x` or `sub.file.test.y`, so the root file's tests are
/// the ones containing `<stem>.`. Filters match any part of a name, so when another file's namespace contains that too
/// (eg: `robot.zig` beside `bot.zig`) there's no filter, rather than one that might run that file's tests here as well.
fn ownTestsFilter(b: *std.Build, root_file: []const u8) !?[]const u8 {
    const own = b.fmt("{s}.", .{std.fs.path.stem(root_file)});
    var dir = try b.root.root_dir.handle.openDir(b.graph.io, std.fs.path.dirname(root_file) orelse ".", .{ .iterate = true });
    defer dir.close(b.graph.io);
    var walker = try dir.walk(b.allocator);
    defer walker.deinit();
    while (try walker.next(b.graph.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
        const namespace = try b.allocator.dupe(u8, entry.path[0 .. entry.path.len - ".zig".len]);
        std.mem.replaceScalar(u8, namespace, std.fs.path.sep, '.');
        const other = b.fmt("{s}.", .{namespace});
        if (!std.mem.eql(u8, other, own) and std.mem.find(u8, other, own) != null) return null;
    }
    return own;
}

/// Every name the `*.zig` files under `<project_dir>/src` & `<project_dir>/tests` `@import`, other than files (`.zig`
/// & `.zon`), eg: `std`, `doup_proxy` or `zwasm`. Configure re-runs when any of those files change.
fn scanImports(b: *std.Build, project_dir: []const u8) ![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "src", "tests" }) |sub_dir| {
        const dir_path = b.pathJoin(&.{ project_dir, sub_dir });
        if (!try exists(b, dir_path)) continue;
        var dir = try b.root.root_dir.handle.openDir(b.graph.io, dir_path, .{ .iterate = true });
        defer dir.close(b.graph.io);
        var walker = try dir.walk(b.allocator);
        defer walker.deinit();
        while (try walker.next(b.graph.io)) |entry| {
            if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".zig")) continue;
            const file = b.pathJoin(&.{ dir_path, entry.path });
            b.dependOnFileContents(b.path(file));
            const source = try b.root.root_dir.handle.readFileAlloc(b.graph.io, file, b.allocator, .limited(16 * 1024 * 1024));
            var rest = source;
            while (std.mem.find(u8, rest, "@import(\"")) |start| {
                rest = rest[start + "@import(\"".len ..];
                const end = std.mem.findScalar(u8, rest, '"') orelse break;
                const name = rest[0..end];
                rest = rest[end..];
                if (std.mem.endsWith(u8, name, ".zig") or std.mem.endsWith(u8, name, ".zon")) continue;
                if (!isInList(names.items, name)) try names.append(b.allocator, name);
            }
        }
    }
    return names.items;
}

/// Dependencies whose build.zig doesn't follow the conventions.
const DepOverride = struct {
    name: []const u8 = "",
    /// Whether its build.zig declares a `target` option (`standardTargetOptions`).
    target: bool = true,
    /// Whether its build.zig declares an `optimize` option (`standardOptimizeOption`). Modules that leave it unset
    /// inherit it from whatever imports them.
    optimize: bool = true,
    /// The module to import, when it isn't named after the dependency.
    module: ?[]const u8 = null,
};

const dep_overrides = [_]DepOverride{
    .{ .name = "zig-rsa", .optimize = false },
    // Its modules set neither a target nor optimize, so inherit both.
    .{ .name = "oci", .target = false, .optimize = false, .module = "root" },
};

fn depOverride(name: []const u8) DepOverride {
    for (dep_overrides) |override| {
        if (std.mem.eql(u8, override.name, name)) return override;
    }
    return .{};
}

fn isInList(list: []const []const u8, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, name)) return true;
    return false;
}

fn exists(b: *std.Build, sub_path: []const u8) !bool {
    b.root.root_dir.handle.access(b.graph.io, sub_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// eg: doup_cli -> doup, doup_server -> doup_server
fn exeName(project_name: []const u8) []const u8 {
    if (std.mem.endsWith(u8, project_name, "_cli")) return project_name[0 .. project_name.len - "_cli".len];
    return project_name;
}
