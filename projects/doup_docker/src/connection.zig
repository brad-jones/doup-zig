//! One connection to the daemon, over a unix socket, TCP or a Windows named pipe, as a `std.Io.Reader` & `Writer`.

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Endpoint = @import("host.zig").Endpoint;

const log = std.log.scoped(.doup_docker);

pub const Connection = struct {
    io: Io,
    transport: Transport,
    read_buffer: [64 * 1024]u8,
    write_buffer: [4 * 1024]u8,

    const Transport = union(enum) {
        stream: struct { stream: Io.net.Stream, reader: Io.net.Stream.Reader, writer: Io.net.Stream.Writer },
        pipe: struct { file: Io.File, reader: Io.File.Reader, writer: Io.File.Writer },
    };

    pub const OpenError = Allocator.Error || Io.Cancelable || error{ConnectFailed};

    /// Connects to `endpoint`. `cause`, if given, is set to why it couldn't. Close with `close`.
    pub fn open(gpa: Allocator, io: Io, endpoint: Endpoint, cause: ?*anyerror) OpenError!*Connection {
        const self = try gpa.create(Connection);
        errdefer gpa.destroy(self);
        // SAFETY: the buffers are only ever read up to what the readers & writers wrote into them.
        self.* = .{ .io = io, .transport = undefined, .read_buffer = undefined, .write_buffer = undefined };
        switch (endpoint) {
            .unix => |path| {
                const address = Io.net.UnixAddress.init(path) catch |err| return failed(cause, err);
                const stream = address.connect(io) catch |err| return failed(cause, err);
                self.setStream(stream);
            },
            .tcp => |tcp| {
                const host = Io.net.HostName.init(tcp.host) catch |err| return failed(cause, err);
                const stream = host.connect(io, tcp.port, .{ .mode = .stream }) catch |err| return failed(cause, err);
                self.setStream(stream);
            },
            .npipe => |path| {
                if (builtin.os.tag != .windows) return failed(cause, error.Unsupported);
                const file = Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| return failed(cause, err);
                self.transport = .{ .pipe = .{
                    .file = file,
                    .reader = file.readerStreaming(io, &self.read_buffer),
                    .writer = file.writerStreaming(io, &self.write_buffer),
                } };
            },
        }
        return self;
    }

    fn setStream(self: *Connection, stream: Io.net.Stream) void {
        self.transport = .{ .stream = .{
            .stream = stream,
            .reader = stream.reader(self.io, &self.read_buffer),
            .writer = stream.writer(self.io, &self.write_buffer),
        } };
    }

    fn failed(cause: ?*anyerror, err: anyerror) OpenError {
        if (err == error.Canceled) return error.Canceled;
        if (cause) |c| c.* = err;
        return error.ConnectFailed;
    }

    pub fn reader(self: *Connection) *Io.Reader {
        return switch (self.transport) {
            .stream => |*s| &s.reader.interface,
            .pipe => |*p| &p.reader.interface,
        };
    }

    pub fn writer(self: *Connection) *Io.Writer {
        return switch (self.transport) {
            .stream => |*s| &s.writer.interface,
            .pipe => |*p| &p.writer.interface,
        };
    }

    /// Ends what's written, eg: a container's stdin, while still reading. A named pipe can't be half closed, so there
    /// it does nothing more than flush.
    pub fn closeWrite(self: *Connection) void {
        self.writer().flush() catch |err| log.debug("failed to flush before closing for writing: {t}", .{err});
        switch (self.transport) {
            .stream => |s| s.stream.shutdown(self.io, .send) catch |err| log.debug("failed to close for writing: {t}", .{err}),
            .pipe => {},
        }
    }

    pub fn close(self: *Connection, gpa: Allocator) void {
        switch (self.transport) {
            .stream => |s| s.stream.close(self.io),
            .pipe => |p| p.file.close(self.io),
        }
        gpa.destroy(self);
    }
};
