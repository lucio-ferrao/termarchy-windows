//! Termarchy: a session's tab on the shared SSH connection (`sshconn.zig`).
//!
//! A tab runs a process; this one is `termarchy.com +attach <pipe>` (main_noctty_command.zig),
//! which relays its console to two named pipes that the app serves, and the app joins them to a
//! channel with a terminal on the server's connection. On `<pipe>` the relay sends frames —
//! `[1][u32 length][bytes]` for what is typed, `[2][u32 4][u16 columns][u16 rows]` for the
//! size, the first frame being the size; on `<pipe>.out` it gets the server's bytes raw. One
//! pipe per direction because Windows serializes reads and writes on a handle opened without
//! overlapped I/O: a read waiting for typing would hold back every write of the server's bytes.
//! When the channel ends the app disconnects `<pipe>.out`, and the relay, then the tab, end
//! with it.

const std = @import("std");
const sshconn = @import("sshconn.zig");
const sys = @import("sys.zig");
const windows = std.os.windows;

const log = std.log.scoped(.termarchy_attach);

extern "kernel32" fn DisconnectNamedPipe(pipe: windows.HANDLE) callconv(.winapi) windows.BOOL;

pub const frame_data: u8 = 1;
pub const frame_size: u8 = 2;

const PIPE_ACCESS_INBOUND: u32 = 0x00000001;
const PIPE_ACCESS_OUTBOUND: u32 = 0x00000002;
const FILE_FLAG_FIRST_PIPE_INSTANCE: u32 = 0x00080000;
const PIPE_TYPE_BYTE: u32 = 0x00000000;
const PIPE_READMODE_BYTE: u32 = 0x00000000;
const PIPE_WAIT: u32 = 0x00000000;
const PIPE_REJECT_REMOTE_CLIENTS: u32 = 0x00000008;

var counter = std.atomic.Value(u32).init(0);

/// Serves the pipes for a tab that will run `command` (through the user's login shell, already)
/// on `connection`, in a terminal; returns the name for `termarchy.com +attach`.
pub fn serve(alloc: std.mem.Allocator, connection: *sshconn.Connection, command: []const u8) ![:0]u8 {
    const name = try std.fmt.allocPrintSentinel(alloc, "\\\\.\\pipe\\termarchy.attach.{d}.{d}", .{ sys.GetCurrentProcessId(), counter.fetchAdd(1, .monotonic) }, 0);
    errdefer alloc.free(name);
    const in = try createPipe(alloc, name, "", PIPE_ACCESS_INBOUND);
    errdefer windows.CloseHandle(in);
    const out = try createPipe(alloc, name, ".out", PIPE_ACCESS_OUTBOUND);
    errdefer windows.CloseHandle(out);
    const owned = try alloc.dupe(u8, command);
    errdefer alloc.free(owned);
    const thread = try std.Thread.spawn(.{}, run, .{ alloc, connection, in, out, owned });
    thread.detach();
    return name;
}

fn createPipe(alloc: std.mem.Allocator, name: []const u8, suffix: []const u8, access: u32) !windows.HANDLE {
    const full = try std.mem.concat(alloc, u8, &.{ name, suffix });
    defer alloc.free(full);
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(alloc, full);
    defer alloc.free(wide);
    const pipe = sys.CreateNamedPipeW(wide.ptr, access | FILE_FLAG_FIRST_PIPE_INSTANCE, PIPE_TYPE_BYTE | PIPE_READMODE_BYTE | PIPE_WAIT | PIPE_REJECT_REMOTE_CLIENTS, 1, 64 * 1024, 64 * 1024, 0, null);
    if (pipe == windows.INVALID_HANDLE_VALUE) return error.PipeNotCreated;
    return pipe;
}

/// Waits for the relay, opens the channel at the size it sends first, then moves bytes both
/// ways until either side ends.
fn run(alloc: std.mem.Allocator, connection: *sshconn.Connection, pipe: windows.HANDLE, out_pipe: windows.HANDLE, command: []u8) void {
    defer alloc.free(command);
    defer windows.CloseHandle(pipe);
    defer windows.CloseHandle(out_pipe);
    if (sys.ConnectNamedPipe(pipe, null) == 0 and windows.GetLastError() != .PIPE_CONNECTED) return;
    defer _ = DisconnectNamedPipe(pipe);
    if (sys.ConnectNamedPipe(out_pipe, null) == 0 and windows.GetLastError() != .PIPE_CONNECTED) return;

    var header: [5]u8 = undefined;
    if (!readAll(pipe, &header) or header[0] != frame_size) return;
    var size_bytes: [4]u8 = undefined;
    if (!readAll(pipe, &size_bytes)) return;
    const cols = std.mem.readInt(u16, size_bytes[0..2], .little);
    const rows = std.mem.readInt(u16, size_bytes[2..4], .little);

    const stream = connection.open(.{ .exec = .{ .command = command, .pty = .{ cols, rows } } }) catch |err| {
        log.warn("tab channel did not open err={}", .{err});
        return;
    };
    defer stream.release();
    const out = std.Thread.spawn(.{}, toPipe, .{ stream, out_pipe }) catch {
        stream.close();
        return;
    };

    // What the relay sends: typing and sizes, until it goes.
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        if (!readAll(pipe, &header)) break;
        const len = std.mem.readInt(u32, header[1..5], .little);
        if (len > buf.len) break;
        if (!readAll(pipe, buf[0..len])) break;
        switch (header[0]) {
            frame_data => stream.write(buf[0..len]) catch break,
            frame_size => if (len == 4) stream.resize(std.mem.readInt(u16, buf[0..2], .little), std.mem.readInt(u16, buf[2..4], .little)),
            else => break,
        }
    }
    stream.close();
    out.join();
}

/// The server's bytes to the relay, until the channel ends; then its pipe closes, the relay
/// ends, and with it the read in `run`.
fn toPipe(stream: *sshconn.Stream, pipe: windows.HANDLE) void {
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        const n = stream.read(&buf);
        if (n == 0) break;
        var written: windows.DWORD = 0;
        if (sys.WriteFile(pipe, &buf, @intCast(n), &written, null) == 0) break;
    }
    _ = DisconnectNamedPipe(pipe);
}

fn readAll(pipe: windows.HANDLE, buf: []u8) bool {
    var at: usize = 0;
    while (at < buf.len) {
        var got: windows.DWORD = 0;
        if (sys.ReadFile(pipe, buf[at..].ptr, @intCast(buf.len - at), &got, null) == 0 or got == 0) return false;
        at += got;
    }
    return true;
}
