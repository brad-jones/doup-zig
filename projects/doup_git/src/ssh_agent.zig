//! An ssh-agent served from this process, so a private key never touches disk.
//!
//! Only the public key and the agent's socket live on disk, in an owner-only temp dir, so a killed process leaks no
//! secret. git runs `ssh` with `GIT_SSH_COMMAND` (see `SshAgent.ssh_command`), which only ever offers this agent's key.
//!
//! On Windows the agent is a randomly named pipe & the command runs Windows' own OpenSSH, as the MSYS ssh bundled with
//! Git for Windows can't reach named pipes. The pipe is named in a small `ssh_config` beside the public key, passed
//! with `-F`, as the MSYS shell that runs `GIT_SSH_COMMAND` mangles a `\\.\pipe\...` path given any other way.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Environ = std.process.Environ;
const errors = @import("errors.zig");
const Diagnostics = errors.Diagnostics;
const Error = errors.Error;
const Auth = @import("auth.zig").Auth;
const ssh_key = @import("ssh_key.zig");
const TmpDir = @import("tmp_dir.zig").TmpDir;

const is_windows = builtin.os.tag == .windows;

/// The agent protocol's message types, see draft-ietf-sshm-ssh-agent.
const msg = struct {
    const failure = 5;
    const request_identities = 11;
    const identities_answer = 12;
    const sign_request = 13;
    const sign_response = 14;
};

/// No request a client sends this agent is anywhere near this big.
const max_message_len = 256 * 1024;

pub const SshAgent = struct {
    gpa: Allocator,
    io: Io,
    key: ssh_key.PrivateKey,
    dir: TmpDir,
    /// `<dir>/id.pub`, which ssh is told to use, so it asks the agent to sign with the matching private key.
    public_key_path: []u8,
    /// A unix socket path, or on Windows a named pipe's name.
    socket_path: []u8,
    /// The `GIT_SSH_COMMAND` that only offers this agent's key & never prompts.
    ssh_command: []u8,
    transport: Transport,

    const Transport = if (is_windows) WindowsTransport else UnixTransport;

    /// The agent for `auth`, if it is SSH auth. Stop it with `stop`.
    pub fn forAuth(gpa: Allocator, io: Io, env: *const Environ.Map, auth: ?Auth, diag: ?*Diagnostics) Error!?*SshAgent {
        const ssh = switch (auth orelse return null) {
            .ssh => |ssh| ssh,
            .https => return null,
        };
        return try start(gpa, io, env, ssh.key, diag);
    }

    /// Starts serving `key_text`, an unencrypted OpenSSH private key. Needs an `io` that supports concurrency, to serve
    /// the agent while git runs. Stop it with `stop`.
    pub fn start(gpa: Allocator, io: Io, env: *const Environ.Map, key_text: []const u8, diag: ?*Diagnostics) Error!*SshAgent {
        var key = try ssh_key.PrivateKey.parse(gpa, key_text, diag);
        errdefer key.deinit(gpa);

        const dir = TmpDir.create(gpa, io, env, "doup-ssh-") catch |err| return agentFailed(diag, err);
        errdefer dir.deinit(gpa, io);

        const public_key_path = try dir.join(gpa, "id.pub");
        errdefer gpa.free(public_key_path);
        const line = try key.publicKeyLine(gpa);
        defer gpa.free(line);
        Io.Dir.cwd().writeFile(io, .{ .sub_path = public_key_path, .data = line }) catch |err| return agentFailed(diag, err);

        const socket_path = if (is_windows) try randomPipeName(gpa, io) else try dir.join(gpa, "s");
        errdefer gpa.free(socket_path);

        // ssh reads only this config (`-F`), not the user's or the system's, so no other key (`IdentityFile`) is ever
        // offered & no connection (`ControlMaster`) is ever shared. On unix the agent is `SSH_AUTH_SOCK` in git's env.
        const config_path = try dir.join(gpa, "ssh_config");
        defer gpa.free(config_path);
        const config = if (is_windows) blk: {
            // ssh reads `\\` in its config as one escaped backslash, which would break the `\\.\pipe\` prefix.
            const escaped = try std.mem.replaceOwned(u8, gpa, socket_path, "\\", "\\\\");
            defer gpa.free(escaped);
            break :blk try std.fmt.allocPrint(gpa, "IdentityAgent {s}\n", .{escaped});
        } else try gpa.dupe(u8, "IdentityAgent SSH_AUTH_SOCK\n");
        defer gpa.free(config);
        Io.Dir.cwd().writeFile(io, .{ .sub_path = config_path, .data = config }) catch |err| return agentFailed(diag, err);

        const ssh_command = try buildSshCommand(gpa, io, env, public_key_path, config_path, diag);
        errdefer gpa.free(ssh_command);

        const self = try gpa.create(SshAgent);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .key = key,
            .dir = dir,
            .public_key_path = public_key_path,
            .socket_path = socket_path,
            .ssh_command = ssh_command,
            // SAFETY: filled in by `start` just below, before anything reads it.
            .transport = undefined,
        };
        // Started last, as it serves `self` from now on.
        self.transport.start(self) catch |err| return agentFailed(diag, err);
        return self;
    }

    /// Stops serving, deletes the temp dir & frees everything.
    pub fn stop(self: *SshAgent) void {
        const gpa = self.gpa;
        self.transport.stop(self);
        gpa.free(self.ssh_command);
        gpa.free(self.socket_path);
        gpa.free(self.public_key_path);
        self.dir.deinit(gpa, self.io);
        self.key.deinit(gpa);
        gpa.destroy(self);
    }

    /// The env vars git needs to use this agent.
    pub fn envVars(self: *const SshAgent) [2][2][]const u8 {
        // On Windows the pipe is named in the ssh_config, `SSH_AUTH_SOCK` is just for completeness.
        return .{ .{ "GIT_SSH_COMMAND", self.ssh_command }, .{ "SSH_AUTH_SOCK", self.socket_path } };
    }

    /// Answers one request, `body` (a message without its length), returning the response. Caller owns the result.
    fn respond(self: *SshAgent, allocator: Allocator, body: []const u8) Allocator.Error![]u8 {
        var out: std.Io.Writer.Allocating = .init(allocator);
        errdefer out.deinit();
        const w = &out.writer;
        var r: ssh_key.Reader = .{ .bytes = body };
        const failure: []const u8 = &.{msg.failure};
        switch (r.byte() catch return allocator.dupe(u8, failure)) {
            msg.request_identities => {
                w.writeByte(msg.identities_answer) catch return error.OutOfMemory;
                w.writeInt(u32, 1, .big) catch return error.OutOfMemory;
                ssh_key.writeString(w, self.key.public_blob) catch return error.OutOfMemory;
                ssh_key.writeString(w, "doup") catch return error.OutOfMemory;
            },
            msg.sign_request => {
                const blob = r.string() catch return allocator.dupe(u8, failure);
                const data = r.string() catch return allocator.dupe(u8, failure);
                const flags = r.int() catch return allocator.dupe(u8, failure);
                if (!std.mem.eql(u8, blob, self.key.public_blob)) return allocator.dupe(u8, failure);
                const signature = self.key.sign(allocator, data, flags) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return allocator.dupe(u8, failure),
                };
                defer allocator.free(signature);
                w.writeByte(msg.sign_response) catch return error.OutOfMemory;
                ssh_key.writeString(w, signature) catch return error.OutOfMemory;
            },
            // Everything else, eg: adding keys or the `session-bind@openssh.com` extension, is refused.
            else => return allocator.dupe(u8, failure),
        }
        return out.toOwnedSlice();
    }

    /// Serves requests on one connection until the client hangs up.
    fn serveConnection(self: *SshAgent, conn: anytype) void {
        while (true) {
            var len_bytes: [4]u8 = undefined;
            conn.readAll(&len_bytes) catch return;
            const len = std.mem.readInt(u32, &len_bytes, .big);
            if (len == 0 or len > max_message_len) return;
            const body = self.gpa.alloc(u8, len) catch return;
            defer self.gpa.free(body);
            conn.readAll(body) catch return;
            const response = self.respond(self.gpa, body) catch return;
            defer self.gpa.free(response);
            std.mem.writeInt(u32, &len_bytes, @intCast(response.len), .big);
            conn.writeAll(&len_bytes) catch return;
            conn.writeAll(response) catch return;
        }
    }
};

fn agentFailed(diag: ?*Diagnostics, cause: anyerror) Error {
    return switch (cause) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => errors.fail(diag, error.SshAgent, .{ .cause = cause }),
    };
}

/// `ssh -F <config> -i <public key> ...`, which only offers the agent's key, never shares a connection, never prompts
/// & trusts a host it has never seen.
fn buildSshCommand(gpa: Allocator, io: Io, env: *const Environ.Map, public_key: []const u8, config: []const u8, diag: ?*Diagnostics) Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    if (is_windows) {
        const root = env.get("SystemRoot") orelse "C:\\Windows";
        const program = try std.fs.path.join(gpa, &.{ root, "System32\\OpenSSH\\ssh.exe" });
        defer gpa.free(program);
        Io.Dir.cwd().access(io, program, .{}) catch return errors.fail(diag, error.SshNotFound, .{ .path = program });
        try writeQuoted(w, program, diag);
    } else {
        w.writeAll("ssh") catch return error.OutOfMemory;
    }
    w.writeAll(" -F ") catch return error.OutOfMemory;
    try writeQuoted(w, config, diag);
    w.writeAll(" -o IdentitiesOnly=yes -i ") catch return error.OutOfMemory;
    try writeQuoted(w, public_key, diag);
    w.writeAll(" -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=no -o ControlPath=none") catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// Writes `path` quoted for a POSIX shell, which is what runs `GIT_SSH_COMMAND`, even on Windows (MSYS).
fn writeQuoted(w: *std.Io.Writer, path: []const u8, diag: ?*Diagnostics) Error!void {
    if (std.mem.findScalar(u8, path, 0) != null) return errors.fail(diag, error.InvalidSshPath, .{ .path = path });
    const safe = path.len > 0 and for (path) |c| {
        if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "@%+=:,./_-", c) == null) break false;
    } else true;
    if (safe) return w.writeAll(path) catch error.OutOfMemory;
    w.writeByte('\'') catch return error.OutOfMemory;
    var parts = std.mem.splitScalar(u8, path, '\'');
    var first = true;
    while (parts.next()) |part| {
        if (!first) w.writeAll("'\\''") catch return error.OutOfMemory;
        first = false;
        w.writeAll(part) catch return error.OutOfMemory;
    }
    w.writeByte('\'') catch return error.OutOfMemory;
}

fn randomPipeName(gpa: Allocator, io: Io) Allocator.Error![]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    return std.fmt.allocPrint(gpa, "\\\\.\\pipe\\doup-ssh-agent-{s}", .{&std.fmt.bytesToHex(random, .lower)});
}

/// Listens on a unix socket, serving every connection concurrently within one `Io.Group`.
const UnixTransport = struct {
    server: Io.net.Server,
    group: Io.Group,

    fn start(t: *UnixTransport, agent: *SshAgent) !void {
        const address: Io.net.UnixAddress = try .init(agent.socket_path);
        t.server = try address.listen(agent.io, .{});
        errdefer t.server.deinit(agent.io);
        t.group = .init;
        try t.group.concurrent(agent.io, acceptLoop, .{agent});
    }

    fn stop(t: *UnixTransport, agent: *SshAgent) void {
        t.group.cancel(agent.io);
        t.server.deinit(agent.io);
    }

    fn acceptLoop(agent: *SshAgent) Io.Cancelable!void {
        const t = &agent.transport;
        while (true) {
            const stream = t.server.accept(agent.io) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                error.ConnectionAborted => continue,
                else => return,
            };
            t.group.concurrent(agent.io, serveStream, .{ agent, stream }) catch try serveStream(agent, stream);
        }
    }

    fn serveStream(agent: *SshAgent, stream: Io.net.Stream) Io.Cancelable!void {
        defer stream.close(agent.io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var conn: StreamConn = .{
            .reader = stream.reader(agent.io, &read_buffer),
            .writer = stream.writer(agent.io, &write_buffer),
        };
        agent.serveConnection(&conn);
    }

    const StreamConn = struct {
        reader: Io.net.Stream.Reader,
        writer: Io.net.Stream.Writer,

        fn readAll(c: *StreamConn, buf: []u8) !void {
            try c.reader.interface.readSliceAll(buf);
        }

        fn writeAll(c: *StreamConn, bytes: []const u8) !void {
            try c.writer.interface.writeAll(bytes);
            try c.writer.interface.flush();
        }
    };
};

/// Listens on a named pipe from a thread of its own, serving each connection from a thread of its own.
const WindowsTransport = struct {
    thread: std.Thread,
    name_w: [:0]u16,
    stopping: std.atomic.Value(bool),
    connections: std.atomic.Value(usize),

    fn start(t: *WindowsTransport, agent: *SshAgent) !void {
        t.name_w = try std.unicode.utf8ToUtf16LeAllocZ(agent.gpa, agent.socket_path);
        errdefer agent.gpa.free(t.name_w);
        t.stopping = .init(false);
        t.connections = .init(0);
        // Created here, so the pipe exists before ssh can look for it.
        const first = try createPipe(t.name_w, true);
        t.thread = try std.Thread.spawn(.{}, listenLoop, .{ agent, first });
    }

    fn stop(t: *WindowsTransport, agent: *SshAgent) void {
        t.stopping.store(true, .release);
        // Connecting wakes the listener blocked in `ConnectNamedPipe`, which then sees it is stopping.
        const h = win.CreateFileW(t.name_w, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, 0, null);
        if (h != win.INVALID_HANDLE_VALUE) _ = win.CloseHandle(h);
        t.thread.join();
        while (t.connections.load(.acquire) > 0) if (std.Thread.yield()) |_| {} else |_| {};
        agent.gpa.free(t.name_w);
    }

    fn createPipe(name_w: [:0]const u16, first: bool) !std.os.windows.HANDLE {
        const open_mode = win.PIPE_ACCESS_DUPLEX | (if (first) win.FILE_FLAG_FIRST_PIPE_INSTANCE else 0);
        const pipe_mode = win.PIPE_TYPE_BYTE | win.PIPE_READMODE_BYTE | win.PIPE_WAIT | win.PIPE_REJECT_REMOTE_CLIENTS;
        const h = win.CreateNamedPipeW(name_w, open_mode, pipe_mode, win.PIPE_UNLIMITED_INSTANCES, 65536, 65536, 0, null);
        if (h == win.INVALID_HANDLE_VALUE) return error.CreateNamedPipeFailed;
        return h;
    }

    fn listenLoop(agent: *SshAgent, first: std.os.windows.HANDLE) void {
        const t = &agent.transport;
        var pipe = first;
        while (true) {
            const connected = win.ConnectNamedPipe(pipe, null) != 0 or win.GetLastError() == win.ERROR_PIPE_CONNECTED;
            if (t.stopping.load(.acquire)) {
                _ = win.CloseHandle(pipe);
                return;
            }
            if (connected) {
                _ = t.connections.fetchAdd(1, .acq_rel);
                const thread = std.Thread.spawn(.{}, servePipe, .{ agent, pipe }) catch {
                    servePipe(agent, pipe);
                    pipe = createPipe(t.name_w, false) catch return;
                    continue;
                };
                thread.detach();
            } else {
                _ = win.CloseHandle(pipe);
            }
            pipe = createPipe(t.name_w, false) catch return;
        }
    }

    fn servePipe(agent: *SshAgent, pipe: std.os.windows.HANDLE) void {
        defer _ = agent.transport.connections.fetchSub(1, .acq_rel);
        defer _ = win.CloseHandle(pipe);
        defer _ = win.DisconnectNamedPipe(pipe);
        var conn: PipeConn = .{ .pipe = pipe };
        agent.serveConnection(&conn);
    }

    const PipeConn = struct {
        pipe: std.os.windows.HANDLE,

        fn readAll(c: *PipeConn, buf: []u8) !void {
            var done: usize = 0;
            while (done < buf.len) {
                var n: u32 = 0;
                const want: u32 = @intCast(@min(buf.len - done, std.math.maxInt(u32)));
                if (win.ReadFile(c.pipe, buf[done..].ptr, want, &n, null) == 0 or n == 0) return error.EndOfStream;
                done += n;
            }
        }

        fn writeAll(c: *PipeConn, bytes: []const u8) !void {
            var done: usize = 0;
            while (done < bytes.len) {
                var n: u32 = 0;
                const want: u32 = @intCast(@min(bytes.len - done, std.math.maxInt(u32)));
                if (win.WriteFile(c.pipe, bytes[done..].ptr, want, &n, null) == 0) return error.WriteFailed;
                done += n;
            }
        }
    };
};

/// The few kernel32 functions the named pipe needs, which `std.os.windows` doesn't bind.
const win = struct {
    const HANDLE = std.os.windows.HANDLE;
    const INVALID_HANDLE_VALUE = std.os.windows.INVALID_HANDLE_VALUE;
    const PIPE_ACCESS_DUPLEX: u32 = 0x3;
    const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x80000;
    const PIPE_TYPE_BYTE: u32 = 0x0;
    const PIPE_READMODE_BYTE: u32 = 0x0;
    const PIPE_WAIT: u32 = 0x0;
    const PIPE_REJECT_REMOTE_CLIENTS: u32 = 0x8;
    const PIPE_UNLIMITED_INSTANCES: u32 = 255;
    const ERROR_PIPE_CONNECTED: u32 = 535;
    const GENERIC_READ: u32 = 0x80000000;
    const GENERIC_WRITE: u32 = 0x40000000;
    const OPEN_EXISTING: u32 = 3;

    extern "kernel32" fn CreateNamedPipeW(name: [*:0]const u16, open_mode: u32, pipe_mode: u32, max_instances: u32, out_size: u32, in_size: u32, timeout: u32, security: ?*anyopaque) callconv(.winapi) HANDLE;
    extern "kernel32" fn ConnectNamedPipe(pipe: HANDLE, overlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn DisconnectNamedPipe(pipe: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn ReadFile(file: HANDLE, buffer: [*]u8, len: u32, read: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn WriteFile(file: HANDLE, buffer: [*]const u8, len: u32, written: ?*u32, overlapped: ?*anyopaque) callconv(.winapi) c_int;
    extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, disposition: u32, flags: u32, template: ?HANDLE) callconv(.winapi) HANDLE;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) c_int;
    extern "kernel32" fn GetLastError() callconv(.winapi) u32;
};

const testing = std.testing;
const generateTestKey = ssh_key.generateTestKey;

/// This process's env, so the agent's temp dir & (on Windows) ssh are where the platform expects.
fn testEnv() !Environ.Map {
    return testing.environ.createMap(testing.allocator);
}

fn startTestAgent(env: *Environ.Map, key: []const u8) !*SshAgent {
    return SshAgent.start(testing.allocator, testing.io, env, key, null);
}

/// A client that talks to the agent the way ssh does. Caller owns the response.
fn request(agent: *const SshAgent, body: []const u8) ![]u8 {
    var header: [4]u8 = undefined;
    std.mem.writeInt(u32, &header, @intCast(body.len), .big);
    if (is_windows) {
        const name_w = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, agent.socket_path);
        defer testing.allocator.free(name_w);
        const pipe = win.CreateFileW(name_w, win.GENERIC_READ | win.GENERIC_WRITE, 0, null, win.OPEN_EXISTING, 0, null);
        if (pipe == win.INVALID_HANDLE_VALUE) return error.ConnectFailed;
        defer _ = win.CloseHandle(pipe);
        var conn: WindowsTransport.PipeConn = .{ .pipe = pipe };
        try conn.writeAll(&header);
        try conn.writeAll(body);
        try conn.readAll(&header);
        const response = try testing.allocator.alloc(u8, std.mem.readInt(u32, &header, .big));
        errdefer testing.allocator.free(response);
        try conn.readAll(response);
        return response;
    }
    const address: Io.net.UnixAddress = try .init(agent.socket_path);
    const stream = try address.connect(testing.io);
    defer stream.close(testing.io);
    var write_buffer: [1024]u8 = undefined;
    var writer = stream.writer(testing.io, &write_buffer);
    try writer.interface.writeAll(&header);
    try writer.interface.writeAll(body);
    try writer.interface.flush();
    var read_buffer: [4096]u8 = undefined;
    var reader = stream.reader(testing.io, &read_buffer);
    const len = try reader.interface.takeInt(u32, .big);
    return reader.interface.readAllocAll(testing.allocator, len);
}

test "forAuth only starts an agent for ssh" {
    var env = try testEnv();
    defer env.deinit();
    try testing.expectEqual(null, try SshAgent.forAuth(testing.allocator, testing.io, &env, null, null));
    try testing.expectEqual(null, try SshAgent.forAuth(testing.allocator, testing.io, &env, .{ .https = .{ .user = "u", .pass = "p" } }, null));
    var diag: Diagnostics = .init(testing.allocator);
    defer diag.deinit();
    try testing.expectError(error.InvalidSshKey, SshAgent.forAuth(testing.allocator, testing.io, &env, .{ .ssh = .{ .key = "not a key" } }, &diag));
}

test "lists only its own key and refuses keys it does not hold" {
    var env = try testEnv();
    defer env.deinit();
    const key = try generateTestKey("ed25519", null, "");
    defer testing.allocator.free(key);
    const agent = try startTestAgent(&env, key);
    defer agent.stop();

    const identities = try request(agent, &.{msg.request_identities});
    defer testing.allocator.free(identities);
    var r: ssh_key.Reader = .{ .bytes = identities };
    try testing.expectEqual(msg.identities_answer, try r.byte());
    try testing.expectEqual(1, try r.int());
    try testing.expectEqualSlices(u8, agent.key.public_blob, try r.string());

    // A sign request for some other key.
    var body: std.Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();
    try body.writer.writeByte(msg.sign_request);
    try ssh_key.writeString(&body.writer, "not our key");
    try ssh_key.writeString(&body.writer, "data");
    try body.writer.writeInt(u32, 0, .big);
    const refused = try request(agent, body.written());
    defer testing.allocator.free(refused);
    try testing.expectEqualSlices(u8, &.{msg.failure}, refused);

    const unknown = try request(agent, &.{27});
    defer testing.allocator.free(unknown);
    try testing.expectEqualSlices(u8, &.{msg.failure}, unknown);
}

test "keeps only public files on disk and removes them when stopped" {
    var env = try testEnv();
    defer env.deinit();
    const key = try generateTestKey("ed25519", null, "");
    defer testing.allocator.free(key);
    const agent = try startTestAgent(&env, key);
    const dir = try testing.allocator.dupe(u8, agent.dir.path);
    defer testing.allocator.free(dir);

    var names: std.ArrayList([]const u8) = .empty;
    defer {
        for (names.items) |name| testing.allocator.free(name);
        names.deinit(testing.allocator);
    }
    var handle = try Io.Dir.cwd().openDir(testing.io, dir, .{ .iterate = true });
    var it = handle.iterate();
    while (try it.next(testing.io)) |entry| try names.append(testing.allocator, try testing.allocator.dupe(u8, entry.name));
    handle.close(testing.io);
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    const expected_names: []const []const u8 = if (is_windows) &.{ "id.pub", "ssh_config" } else &.{ "id.pub", "s", "ssh_config" };
    try testing.expectEqual(expected_names.len, names.items.len);
    for (expected_names, names.items) |expected, name| try testing.expectEqualStrings(expected, name);

    const public = try Io.Dir.cwd().readFileAlloc(testing.io, agent.public_key_path, testing.allocator, .unlimited);
    defer testing.allocator.free(public);
    try testing.expect(std.mem.startsWith(u8, public, "ssh-ed25519 "));
    try testing.expect(std.mem.find(u8, public, "PRIVATE") == null);

    agent.stop();
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, dir, .{}));
}

test "ssh command only offers the agent key" {
    var env = try testEnv();
    defer env.deinit();
    const key = try generateTestKey("ed25519", null, "");
    defer testing.allocator.free(key);
    const agent = try startTestAgent(&env, key);
    defer agent.stop();
    const config = try agent.dir.join(testing.allocator, "ssh_config");
    defer testing.allocator.free(config);
    const program = if (is_windows)
        try std.fmt.allocPrint(testing.allocator, "'{s}\\System32\\OpenSSH\\ssh.exe'", .{env.get("SystemRoot") orelse "C:\\Windows"})
    else
        try testing.allocator.dupe(u8, "ssh");
    defer testing.allocator.free(program);
    // Temp dirs on Windows hold backslashes, so are quoted.
    const quote = if (is_windows) "'" else "";
    const expected = try std.fmt.allocPrint(
        testing.allocator,
        "{s} -F {s}{s}{s} -o IdentitiesOnly=yes -i {s}{s}{s} -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o ControlMaster=no -o ControlPath=none",
        .{ program, quote, config, quote, quote, agent.public_key_path, quote },
    );
    defer testing.allocator.free(expected);
    try testing.expectEqualStrings(expected, agent.ssh_command);
    try testing.expectEqualStrings(agent.ssh_command, agent.envVars()[0][1]);
    try testing.expectEqualStrings(agent.socket_path, agent.envVars()[1][1]);
}

test "writeQuoted quotes for a posix shell" {
    const cases = [_][2][]const u8{
        .{ "/tmp/a/id.pub", "/tmp/a/id.pub" },
        .{ "/tmp/a b/id.pub", "'/tmp/a b/id.pub'" },
        .{ "/tmp/it's", "'/tmp/it'\\''s'" },
        .{ "C:\\Users\\me", "'C:\\Users\\me'" },
    };
    for (cases) |case| {
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try writeQuoted(&out.writer, case[0], null);
        try testing.expectEqualStrings(case[1], out.written());
    }
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try testing.expectError(error.InvalidSshPath, writeQuoted(&out.writer, "a\x00b", null));
}

/// Runs `argv` with `env`, feeding it `stdin_path` if given, & fails the test if it fails.
fn expectRuns(argv: []const []const u8, env: *const Environ.Map, stdin_path: ?[]const u8) !void {
    const stdin_file: ?Io.File = if (stdin_path) |p| try Io.Dir.cwd().openFile(testing.io, p, .{}) else null;
    defer if (stdin_file) |file| file.close(testing.io);
    var child = try std.process.spawn(testing.io, .{
        .argv = argv,
        .environ_map = env,
        .stdin = if (stdin_file) |file| .{ .file = file } else .ignore,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(testing.io);
    var buffer: [4096]u8 = undefined;
    var reader = child.stderr.?.readerStreaming(testing.io, &buffer);
    const stderr = try reader.interface.allocRemaining(testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(stderr);
    const term = try child.wait(testing.io);
    if (!term.success()) {
        std.log.warn("{s}: {f}: {s}", .{ argv[2], term, stderr });
        return error.TestUnexpectedResult;
    }
}

// Real OpenSSH tooling can sign with the agent's key given only the public key.
test "openssh signs through the agent" {
    var env = try testEnv();
    defer env.deinit();
    for ([_]struct { []const u8, ?[]const u8 }{ .{ "ed25519", null }, .{ "ecdsa", "256" }, .{ "ecdsa", "384" }, .{ "rsa", "3072" } }) |case| {
        const key = try generateTestKey(case[0], case[1], "");
        defer testing.allocator.free(key);
        const agent = try startTestAgent(&env, key);
        defer agent.stop();

        const message = try agent.dir.join(testing.allocator, "message");
        defer testing.allocator.free(message);
        try Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = message, .data = "data" });

        var child_env = try env.clone(testing.allocator);
        defer child_env.deinit();
        try child_env.put("SSH_AUTH_SOCK", agent.socket_path);
        try expectRuns(&.{ "ssh-keygen", "-Y", "sign", "-n", "test", "-f", agent.public_key_path, message }, &child_env, null);

        const sig = try std.mem.concat(testing.allocator, u8, &.{ message, ".sig" });
        defer testing.allocator.free(sig);
        try expectRuns(&.{ "ssh-keygen", "-Y", "check-novalidate", "-n", "test", "-s", sig }, &env, message);
    }
}
