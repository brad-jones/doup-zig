//! The whole flow, as the rest of doup will use it (& as the README shows): load the bot config, then each of its
//! repos' configs with only the env vars the bot allows, resolve their plugins & lock their packages.

const std = @import("std");
const testing = std.testing;
const doup_config = @import("doup_config");
const DoupBotConfigFile = doup_config.DoupBotConfigFile;
const DoupRepoConfigFile = doup_config.DoupRepoConfigFile;
const DoupLockFile = doup_config.DoupLockFile;

const Workspace = struct {
    tmp: testing.TmpDir,
    path: []const u8,
    buffer: [std.fs.max_path_bytes]u8,

    fn init(self: *Workspace) !void {
        self.tmp = testing.tmpDir(.{});
        self.path = self.buffer[0..try self.tmp.dir.realPath(testing.io, &self.buffer)];
    }

    fn write(self: *Workspace, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| try self.tmp.dir.createDirPath(testing.io, parent);
        try self.tmp.dir.writeFile(testing.io, .{ .sub_path = sub_path, .data = data });
    }
};

const bot_yaml =
    \\repos:
    \\  - origin: https://github.com/acme/app.git
    \\repo_env: [GITHUB_API_URL]
    \\auth:
    \\  https: { user: x-access-token, pass: "${env:GITHUB_TOKEN}" }
    \\secrets:
    \\  github_token:
    \\    value: ${env:GITHUB_TOKEN}
    \\    hosts: [api.github.com]
    \\network:
    \\  deny: [169.254.169.254]
    \\
;

const repo_yaml =
    \\# Keep doup's own deps up to date.
    \\with:
    \\  github_token: ${secret:github_token}
    \\  api_url: ${env:GITHUB_API_URL}
    \\platform:
    \\  use: doup:platform-plugin-github@^0.1.0
    \\ecosystems:
    \\  - use: doup:ecosystem-plugin-cargo@^0.1.0 # the main one
    \\
;

test "the bot loads its repos' configs, resolves their plugins & locks them" {
    // SAFETY: `init` sets every field.
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.tmp.cleanup();
    try ws.write("doupbot.yaml", bot_yaml);
    try ws.write("clones/0/.git/HEAD", "");
    try ws.write("clones/0/doup.yaml", repo_yaml);

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("GITHUB_TOKEN", "ghp_secret");
    try env.put("GITHUB_API_URL", "https://api.github.com");
    try env.put("DOUP_REPO_0_ECOSYSTEMS__0__WITH__FEATURES", "all");

    var diag: doup_config.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const ctx: doup_config.Context = .{ .gpa = testing.allocator, .io = testing.io, .env = &env, .diagnostics = &diag };

    // The bot config, from the workspace.
    const loaded_bot = DoupBotConfigFile.load(ctx, .{ .start_dir = ws.path }) catch |err| {
        std.debug.print("{f}\n", .{diag});
        return err;
    };
    defer loaded_bot.deinit();
    const bot = loaded_bot.merged.value;
    try testing.expectEqualStrings("ghp_secret", bot.repos[0].auth.?.https.pass);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (bot.repos, 0..) |_, index| {
        // Each repo's config, from its clone, with only the env vars the bot allows.
        const clone_dir = try std.fmt.allocPrint(arena, "{s}/clones/{d}", .{ ws.path, index });
        const loaded = DoupRepoConfigFile.load(ctx, .{
            .start_dir = clone_dir,
            .env_scope = try DoupRepoConfigFile.repoEnvScope(arena, index),
            .env_policy = bot.repo_env.policy(),
        }) catch |err| {
            std.debug.print("{f}\n", .{diag});
            return err;
        };
        defer loaded.deinit();
        const config = loaded.merged.value;

        // The shared `with` & the per-repo env override both reached the plugin, the secret is still a reference.
        const with = config.ecosystems[0].with.?.map;
        try testing.expectEqualStrings("all", with.get("features").?.string);
        try testing.expectEqualStrings("https://api.github.com", with.get("api_url").?.string);
        try testing.expectEqualStrings("${secret:github_token}", with.get("github_token").?.string);

        // Resolving swaps the secret for a placeholder, which only the proxy knows the value of.
        var lock: DoupLockFile = .init(testing.allocator);
        defer lock.deinit();
        var plugins = config.plugins();
        while (plugins.next()) |plugin| {
            const resolved = try doup_config.resolvePlugin(arena, testing.io, plugin.*, .fromBot(bot), &diag);
            const placeholder = resolved.plugin.with.?.map.get("github_token").?.string;
            try testing.expect(std.mem.startsWith(u8, placeholder, "doup_"));
            try testing.expectEqualStrings(placeholder, resolved.secrets[0].placeholder);
            try testing.expectEqualStrings("ghp_secret", resolved.secrets[0].source.value);
            try testing.expectEqualStrings("169.254.169.254", resolved.network.proxied.deny[0]);

            const spec = (try plugin.reference(testing.allocator, &diag)).package;
            try lock.insert(spec, .{ .requirement = spec.requirement, .version = "0.1.2", .digest = "sha256:00", .size = 1 });
        }

        // The lock is written next to the config & read back.
        const lock_path = (try DoupRepoConfigFile.lockPath(arena, loaded.file.?.source)).?;
        try lock.write(testing.io, lock_path, &diag);
        var reread = (try DoupLockFile.load(testing.allocator, testing.io, lock_path, &diag)).?;
        defer reread.deinit();
        const cargo = (try reread.find(.{ .name = "doup:ecosystem-plugin-cargo", .requirement = "^0.1" })).?;
        try testing.expectEqualStrings("0.1.2", cargo.version);

        // Changing the file keeps its comments & never writes a resolved value.
        var literal = loaded.file.?;
        literal.value.platform.use = "doup:platform-plugin-github@^0.2.0";
        try literal.save(ctx);
        const saved = try ws.tmp.dir.readFileAlloc(testing.io, "clones/0/doup.yaml", arena, .unlimited);
        try testing.expect(std.mem.indexOf(u8, saved, "# Keep doup's own deps up to date.") != null);
        try testing.expect(std.mem.indexOf(u8, saved, "# the main one") != null);
        try testing.expect(std.mem.indexOf(u8, saved, "doup:platform-plugin-github@^0.2.0") != null);
        try testing.expect(std.mem.indexOf(u8, saved, "ghp_secret") == null);
        try testing.expect(std.mem.indexOf(u8, saved, "features") == null);
    }
}

test "a repo's config may only reference the env vars the bot allows" {
    // SAFETY: `init` sets every field.
    var ws: Workspace = undefined;
    try ws.init();
    defer ws.tmp.cleanup();
    try ws.write(".git/HEAD", "");
    try ws.write("doup.yaml",
        \\platform: { use: doup:github@^1, with: { token: "${env:GITHUB_TOKEN}" } }
        \\ecosystems: [{ use: doup:cargo@^1 }]
        \\
    );

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    try env.put("GITHUB_TOKEN", "ghp_secret");
    var diag: doup_config.Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    const ctx: doup_config.Context = .{ .gpa = testing.allocator, .io = testing.io, .env = &env, .diagnostics = &diag };

    const none: doup_config.bot.RepoEnv = .default;
    try testing.expectError(error.EnvVarNotAllowed, DoupRepoConfigFile.load(ctx, .{ .start_dir = ws.path, .env_policy = none.policy() }));
    const message = try std.fmt.allocPrint(testing.allocator, "{f}", .{diag});
    defer testing.allocator.free(message);
    try testing.expectEqualStrings(
        "env var 'GITHUB_TOKEN' may not be referenced by the config at '/platform/with/token' (for a repo config, the bot config's `repo_env` must allow it)",
        message,
    );

    // In local mode the config is the user's own checkout, so may reference any var.
    const loaded = try DoupRepoConfigFile.load(ctx, .{ .start_dir = ws.path });
    defer loaded.deinit();
    try testing.expectEqualStrings("ghp_secret", loaded.merged.value.platform.with.?.map.get("token").?.string);
}
