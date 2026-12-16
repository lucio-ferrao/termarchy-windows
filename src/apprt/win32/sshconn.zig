//! Termarchy: one SSH connection to a server (libssh), shared by everything that talks to it —
//! the skiff list, skiff's commands, the browser's forwards and every session's tab — each in
//! a channel of its own, as the Android Termarchy does. So a key that asks for approval (the
//! Keyarchy's) asks once per connection, not once per tab.
//!
//! The connection lives in a thread of its own, the only one that touches libssh. The rest of
//! the app holds `Stream`s: byte buffers in both directions, which that thread moves to and
//! from the channels. Nothing here is Win32: it runs on any `Io` (and is tested on Linux).
//!
//! Everything about the connection comes from the SSH config (`~/.ssh/config`, read by libssh):
//! host name, port, user, identity files, known hosts. A security key's provider
//! (`SecurityKeyProvider`, which libssh does not read) is given by the caller.

const std = @import("std");
const lib = @import("libssh.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const log = std.log.scoped(.termarchy_ssh);

/// One channel's traffic, between the app and the connection's thread. Both hold it; the last
/// to `release` frees it.
pub const Stream = struct {
    alloc: Allocator,
    io: Io,
    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    /// App to server, and server to app.
    outgoing: std.ArrayList(u8) = .empty,
    incoming: std.ArrayList(u8) = .empty,
    /// A terminal size to send (pty channels).
    size: ?[2]u16 = null,
    /// The app wants the channel closed.
    closing: bool = false,
    /// The channel ended (or never opened); `incoming` may still hold its last bytes.
    ended: bool = false,
    exit_status: ?u32 = null,
    refs: std.atomic.Value(u32) = .init(2),

    fn lock(self: *Stream) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Stream) void {
        self.mutex.unlock(self.io);
    }

    /// Queues bytes for the server.
    pub fn write(self: *Stream, bytes: []const u8) !void {
        self.lock();
        defer self.unlock();
        if (self.ended) return error.Closed;
        try self.outgoing.appendSlice(self.alloc, bytes);
    }

    /// Takes what the server sent into `buf`, waiting for it; 0 when the channel ended and
    /// nothing is left.
    pub fn read(self: *Stream, buf: []u8) usize {
        self.lock();
        defer self.unlock();
        while (self.incoming.items.len == 0 and !self.ended) self.changed.waitUncancelable(self.io, &self.mutex);
        const n = @min(buf.len, self.incoming.items.len);
        @memcpy(buf[0..n], self.incoming.items[0..n]);
        self.incoming.replaceRangeAssumeCapacity(0, n, &.{});
        return n;
    }

    /// A new terminal size, for a pty channel.
    pub fn resize(self: *Stream, cols: u16, rows: u16) void {
        self.lock();
        defer self.unlock();
        self.size = .{ cols, rows };
    }

    /// Asks for the channel to be closed.
    pub fn close(self: *Stream) void {
        self.lock();
        defer self.unlock();
        self.closing = true;
    }

    /// The command's exit status, once the channel ended (null when not known).
    pub fn exitStatus(self: *Stream) ?u32 {
        self.lock();
        defer self.unlock();
        return self.exit_status;
    }

    pub fn isEnded(self: *Stream) bool {
        self.lock();
        defer self.unlock();
        return self.ended;
    }

    /// Lets go of the stream; the last holder frees it.
    pub fn release(self: *Stream) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        self.outgoing.deinit(self.alloc);
        self.incoming.deinit(self.alloc);
        self.alloc.destroy(self);
    }

    /// The connection's side: the channel is over.
    fn end(self: *Stream, status: ?u32) void {
        self.lock();
        self.ended = true;
        self.exit_status = status;
        self.unlock();
        self.changed.broadcast(self.io);
    }
};

/// What a channel is for.
pub const Kind = union(enum) {
    /// A command, with a terminal of `pty` columns and rows or without one.
    exec: struct { command: []const u8, pty: ?[2]u16 = null },
    /// A TCP connection to `host`:`port`, as the server sees it (direct-tcpip).
    forward: struct { host: []const u8, port: u16 },
};

/// The connection's state, for the app to show.
pub const State = enum { connecting, ready, failed };

const Pending = struct {
    kind: Kind,
    /// Owned copies of the kind's strings.
    text: [:0]u8,
    stream: *Stream,
};

const Active = struct {
    channel: *lib.Channel,
    stream: *Stream,
};

pub const Connection = struct {
    alloc: Allocator,
    io: Io,
    server: [:0]u8,
    provider: ?*anyopaque = null,
    callbacks: lib.SkCallbacks = .{ .api_version = null, .enroll = null, .sign = null, .load_resident_keys = null },
    mutex: Io.Mutex = .init,
    wake: Io.Condition = .init,
    pending: std.ArrayList(Pending) = .empty,
    state: State = .connecting,
    problem: [256]u8 = undefined,
    problem_len: usize = 0,
    stopping: bool = false,
    thread: ?std.Thread = null,

    /// Starts connecting to `server` (a host of the SSH config) in a thread of its own.
    /// `provider` is the security key provider's library (`SecurityKeyProvider`), if any.
    pub fn start(alloc: Allocator, io: Io, server: []const u8, provider: ?[]const u8) !*Connection {
        const self = try alloc.create(Connection);
        errdefer alloc.destroy(self);
        self.* = .{ .alloc = alloc, .io = io, .server = try alloc.dupeSentinel(u8, server, 0) };
        if (provider) |path| load: {
            const library = openLibrary(alloc, path) orelse {
                log.warn("security key provider did not load path={s}", .{path});
                break :load;
            };
            self.callbacks = .{
                .api_version = librarySymbol(library, "sk_api_version"),
                .enroll = librarySymbol(library, "sk_enroll"),
                .sign = librarySymbol(library, "sk_sign"),
                .load_resident_keys = librarySymbol(library, "sk_load_resident_keys"),
            };
            self.provider = library;
        }
        self.thread = try std.Thread.spawn(.{}, run, .{self});
        return self;
    }

    /// Ends the connection and its channels. The `Connection` itself stays (others may still
    /// hold it): `open` on it fails from then on.
    pub fn stop(self: *Connection) void {
        self.lock();
        self.stopping = true;
        self.unlock();
        self.wake.broadcast(self.io);
        if (self.thread) |thread| thread.detach();
    }

    fn lock(self: *Connection) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Connection) void {
        self.mutex.unlock(self.io);
    }

    /// The state now, and why it failed when it did (copied into `buf`).
    pub fn status(self: *Connection, buf: []u8) struct { state: State, problem: []const u8 } {
        self.lock();
        defer self.unlock();
        const n = @min(buf.len, self.problem_len);
        @memcpy(buf[0..n], self.problem[0..n]);
        return .{ .state = self.state, .problem = buf[0..n] };
    }

    /// Opens a channel; its stream comes back at once, and ends if the channel cannot open.
    /// The caller `release`s it when done.
    pub fn open(self: *Connection, kind: Kind) !*Stream {
        const stream = try self.alloc.create(Stream);
        errdefer self.alloc.destroy(stream);
        stream.* = .{ .alloc = self.alloc, .io = self.io };
        const text = try self.alloc.dupeSentinel(u8, switch (kind) {
            .exec => |exec| exec.command,
            .forward => |forward| forward.host,
        }, 0);
        errdefer self.alloc.free(text);
        self.lock();
        defer self.unlock();
        if (self.stopping) return error.Closed;
        try self.pending.append(self.alloc, .{ .kind = kind, .text = text, .stream = stream });
        self.wake.signal(self.io);
        return stream;
    }

    fn setState(self: *Connection, state: State, problem: []const u8) void {
        self.lock();
        defer self.unlock();
        self.state = state;
        self.problem_len = @min(problem.len, self.problem.len);
        @memcpy(self.problem[0..self.problem_len], problem[0..self.problem_len]);
    }

    fn run(self: *Connection) void {
        var active: std.ArrayList(Active) = .empty;
        var session: ?*lib.Session = null;
        var delay_s: u64 = 2;
        while (true) {
            self.lock();
            const stopping = self.stopping;
            self.unlock();
            if (stopping) break;

            const live = session orelse connect: {
                self.setState(.connecting, "");
                const made = self.connect() catch |err| {
                    log.warn("ssh connection failed server={s} err={}", .{ self.server, err });
                    self.failPending();
                    // Try again later, or as soon as something asks for a channel.
                    self.lock();
                    self.wake.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromSeconds(@intCast(delay_s)), .clock = .awake } }) catch {};
                    self.unlock();
                    delay_s = @min(delay_s * 2, 300);
                    continue;
                };
                delay_s = 2;
                session = made;
                self.setState(.ready, "");
                break :connect made;
            };

            const busy = self.service(live, &active);
            if (lib.ssh_is_connected(live) == 0) {
                log.warn("ssh connection dropped server={s}", .{self.server});
                for (active.items) |entry| {
                    lib.ssh_channel_free(entry.channel);
                    entry.stream.end(null);
                    entry.stream.release();
                }
                active.clearRetainingCapacity();
                lib.ssh_free(live);
                session = null;
                continue;
            }
            if (!busy) {
                self.lock();
                const idle = self.pending.items.len == 0;
                if (idle) self.wake.waitTimeout(self.io, &self.mutex, .{ .duration = .{ .raw = .fromMilliseconds(10), .clock = .awake } }) catch {};
                self.unlock();
            }
        }
        for (active.items) |entry| {
            _ = lib.ssh_channel_close(entry.channel);
            lib.ssh_channel_free(entry.channel);
            entry.stream.end(null);
            entry.stream.release();
        }
        self.failPending();
        if (session) |live| {
            lib.ssh_disconnect(live);
            lib.ssh_free(live);
        }
        active.deinit(self.alloc);
        self.setState(.failed, "Disconnected.");
    }

    /// Ends every stream still waiting for its channel (the connection failed or stops).
    fn failPending(self: *Connection) void {
        self.lock();
        const pending = self.pending.toOwnedSlice(self.alloc) catch &.{};
        self.unlock();
        for (pending) |item| {
            self.alloc.free(item.text);
            item.stream.end(null);
            item.stream.release();
        }
        self.alloc.free(pending);
    }

    fn connect(self: *Connection) !*lib.Session {
        if (lib.ssh_init() != lib.OK) return error.LibsshInit;
        const session = lib.ssh_new() orelse return error.OutOfMemory;
        errdefer lib.ssh_free(session);
        if (lib.ssh_options_set(session, lib.OPTIONS_HOST, self.server.ptr) != lib.OK) return error.BadHost;
        if (lib.ssh_options_parse_config(session, null) != lib.OK) return error.BadConfig;
        if (self.callbacks.sign != null) {
            const context = lib.ssh_pki_ctx_new() orelse return error.OutOfMemory;
            _ = lib.ssh_pki_ctx_options_set(context, lib.PKI_OPTION_SK_CALLBACKS, &self.callbacks);
            _ = lib.ssh_options_set(session, lib.OPTIONS_PKI_CONTEXT, context);
            // The session keeps its own copy of the context.
            lib.ssh_pki_ctx_free(context);
        }
        if (lib.ssh_connect(session) != lib.OK) {
            self.setState(.failed, std.mem.span(lib.ssh_get_error(session)));
            return error.Connect;
        }
        errdefer lib.ssh_disconnect(session);
        if (lib.ssh_session_is_known_server(session) != lib.KNOWN_HOSTS_OK) {
            self.setState(.failed, "The server's key is not in known_hosts: connect once with ssh to add it.");
            return error.UnknownHostKey;
        }
        if (lib.ssh_userauth_publickey_auto(session, null, null) != lib.AUTH_SUCCESS) {
            self.setState(.failed, std.mem.span(lib.ssh_get_error(session)));
            return error.Auth;
        }
        return session;
    }

    /// Opens what was asked for and moves bytes both ways; whether anything happened.
    fn service(self: *Connection, session: *lib.Session, active: *std.ArrayList(Active)) bool {
        var busy = false;
        self.lock();
        const pending = self.pending.toOwnedSlice(self.alloc) catch &.{};
        self.unlock();
        defer self.alloc.free(pending);
        for (pending) |item| {
            defer self.alloc.free(item.text);
            busy = true;
            const channel = openChannel(session, item) orelse {
                log.warn("ssh channel did not open server={s} err={s}", .{ self.server, lib.ssh_get_error(session) });
                item.stream.end(null);
                item.stream.release();
                continue;
            };
            active.append(self.alloc, .{ .channel = channel, .stream = item.stream }) catch {
                lib.ssh_channel_free(channel);
                item.stream.end(null);
                item.stream.release();
            };
        }

        var buf: [32 * 1024]u8 = undefined;
        var index: usize = 0;
        while (index < active.items.len) {
            const entry = active.items[index];
            const stream = entry.stream;
            var done = false;

            stream.lock();
            const size = stream.size;
            stream.size = null;
            const closing = stream.closing;
            const out = stream.outgoing.toOwnedSlice(stream.alloc) catch &.{};
            stream.unlock();
            defer stream.alloc.free(out);

            if (size) |s| _ = lib.ssh_channel_change_pty_size(entry.channel, s[0], s[1]);
            if (out.len > 0) {
                busy = true;
                if (lib.ssh_channel_write(entry.channel, out.ptr, @intCast(out.len)) < 0) done = true;
            }
            if (closing) {
                _ = lib.ssh_channel_close(entry.channel);
                done = true;
            }
            // Both of the server's outputs: a terminal's come merged anyway, and a command's
            // errors are worth seeing.
            for ([_]c_int{ 0, 1 }) |is_stderr| {
                while (!done) {
                    const n = lib.ssh_channel_read_nonblocking(entry.channel, &buf, buf.len, is_stderr);
                    if (n == 0 or n == lib.AGAIN) break;
                    if (n < 0) {
                        done = true;
                        break;
                    }
                    busy = true;
                    stream.lock();
                    stream.incoming.appendSlice(stream.alloc, buf[0..@intCast(n)]) catch {};
                    stream.unlock();
                    stream.changed.broadcast(stream.io);
                }
            }
            if (!done and (lib.ssh_channel_is_eof(entry.channel) != 0 or lib.ssh_channel_is_closed(entry.channel) != 0)) done = true;

            if (done) {
                var code: u32 = 0;
                const known = lib.ssh_channel_get_exit_state(entry.channel, &code, null, null) == lib.OK;
                lib.ssh_channel_free(entry.channel);
                stream.end(if (known) code else null);
                stream.release();
                _ = active.swapRemove(index);
                busy = true;
                continue;
            }
            index += 1;
        }
        return busy;
    }

    fn openChannel(session: *lib.Session, item: Pending) ?*lib.Channel {
        const channel = lib.ssh_channel_new(session) orelse return null;
        const ok = switch (item.kind) {
            .exec => |exec| blk: {
                if (lib.ssh_channel_open_session(channel) != lib.OK) break :blk false;
                if (exec.pty) |size| {
                    if (lib.ssh_channel_request_pty_size(channel, "xterm-256color", size[0], size[1]) != lib.OK) break :blk false;
                }
                break :blk lib.ssh_channel_request_exec(channel, item.text.ptr) == lib.OK;
            },
            .forward => |forward| lib.ssh_channel_open_forward(channel, item.text.ptr, forward.port, "127.0.0.1", 0) == lib.OK,
        };
        if (!ok) {
            lib.ssh_channel_free(channel);
            return null;
        }
        return channel;
    }
};

// The provider's library: std.DynLib has no Windows in Zig 0.17, so LoadLibraryW there.
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

fn openLibrary(alloc: Allocator, path: []const u8) ?*anyopaque {
    if (@import("builtin").os.tag == .windows) {
        const wide = std.unicode.utf8ToUtf16LeAllocZ(alloc, path) catch return null;
        defer alloc.free(wide);
        return LoadLibraryW(wide.ptr);
    }
    const library = alloc.create(std.DynLib) catch return null;
    library.* = std.DynLib.open(path) catch {
        alloc.destroy(library);
        return null;
    };
    return library;
}

fn librarySymbol(library: *anyopaque, comptime name: [:0]const u8) ?*const anyopaque {
    if (@import("builtin").os.tag == .windows) return GetProcAddress(library, name.ptr);
    const dynlib: *std.DynLib = @ptrCast(@alignCast(library));
    return dynlib.lookup(*const anyopaque, name);
}
