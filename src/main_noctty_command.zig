//! Console entrypoint. Keep the application in termarchy.exe; this binary only
//! chooses whether to wait and forwards the original Windows command line.
const std = @import("std");
const win32_sys = @import("apprt/win32/sys.zig");
const win32_types = @import("apprt/win32_types.zig");
const w = std.os.windows;
const k = w.kernel32;
const cli_action = @import("cli/action.zig");
const Action = @import("cli/ghostty_action.zig").Action;
const jobs = @import("apprt/win32_job_object.zig");
const os_windows = @import("os/windows.zig");
const windows_ext = @import("os/windows_ext.zig");

pub const panic = std.debug.no_panic;

// No `std.Io` here: a `std.Io` from `std.Io.Threaded` links every
// implementation its vtable names, which took this binary from under
// 128 KiB to 576,000 bytes on Zig 0.17 (cli-forwarder.yml's gate). Its two
// uses are Win32 calls instead: the error line (`WriteFile`) and the
// launcher's own path (`selfPathAlloc`).

pub fn main(init: std.process.Init.Minimal) void {
    // Termarchy: `+attach <pipe>` is a session's tab on the app's shared SSH connection.
    if (attachPipe(init.args)) |pipe| attach(pipe);
    const code = forward(init.args) catch |err| {
        var buffer: [256]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "noctty command launcher could not start or wait for termarchy.exe: {s}\n", .{@errorName(err)}) catch "noctty command launcher could not start or wait for termarchy.exe\n";
        if (win32_sys.GetStdHandle(win32_types.STD_ERROR_HANDLE)) |stderr| {
            if (stderr != w.INVALID_HANDLE_VALUE) _ = win32_sys.WriteFile(stderr, line.ptr, @intCast(line.len), null, null);
        }
        win32_sys.ExitProcess(1);
    };
    win32_sys.ExitProcess(code);
}

fn forward(args: std.process.Args) !u32 {
    const alloc = std.heap.page_allocator;
    // Detection errors are actions too: termarchy.exe owns their diagnostics.
    const wait = if (cli_action.detectArgs(Action, alloc, args)) |action| action != null else |_| true;
    // The path after any link, preserving the old launcher's sibling rule.
    const self_path = try selfPathAlloc(alloc);
    defer alloc.free(self_path);
    const image_path = try std.fs.path.join(alloc, &.{ std.fs.path.dirname(self_path) orelse return error.ExecutablePathUnavailable, "termarchy.exe" });
    defer alloc.free(image_path);
    const image_z = try std.unicode.wtf8ToWtf16LeAllocZ(alloc, image_path);
    defer alloc.free(image_z);

    // lpApplicationName selects the sibling independently of argv[0]. Do not
    // parse/requote this buffer: doubled quotes have different CRT and
    // CommandLineToArgvW interpretations. CreateProcessW needs writable memory.
    const command_line = std.mem.span(GetCommandLineW());
    // CreateProcess permits an empty line; supply argv[0] only in that case.
    const raw = if (std.mem.trim(u16, command_line, &.{ ' ', '\t' }).len == 0) raw: {
        const value = try alloc.allocSentinel(u16, image_z.len + 2, 0);
        value[0] = '"';
        @memcpy(value[1..][0..image_z.len], image_z);
        value[value.len - 1] = '"';
        break :raw value;
    } else try alloc.dupeSentinel(u16, command_line, 0);
    defer alloc.free(raw);
    var parent: w.STARTUPINFOW = std.mem.zeroes(w.STARTUPINFOW);
    GetStartupInfoW(&parent);
    var startup: w.STARTUPINFOW = std.mem.zeroes(w.STARTUPINFOW);
    startup.cb = @sizeOf(w.STARTUPINFOW);
    startup.lpDesktop = parent.lpDesktop;
    const handles = if (wait) [3]?w.HANDLE{
        try inheritableStdHandle(win32_types.STD_INPUT_HANDLE),
        try inheritableStdHandle(win32_types.STD_OUTPUT_HANDLE),
        try inheritableStdHandle(win32_types.STD_ERROR_HANDLE),
    } else [3]?w.HANDLE{ null, null, null };
    defer for (handles) |handle| {
        if (handle) |h| if (h != w.INVALID_HANDLE_VALUE) w.CloseHandle(h);
    };
    if (wait) {
        startup.dwFlags = w.STARTF_USESTDHANDLES | w.STARTF_FORCEOFFFEEDBACK;
        startup.hStdInput = handles[0];
        startup.hStdOutput = handles[1];
        startup.hStdError = handles[2];
        // A real handler is not inherited; the NULL-handler ignore attribute
        // is. Keep receiving the child's full exit status after Ctrl+C/Break.
        if (win32_sys.SetConsoleCtrlHandler(ignoreControl, win32_types.TRUE) == 0) return error.ConsoleHandlerFailed;
    }
    // Keep an action's lifetime tied to the wrapper, as with the old in-process
    // dispatch. Editors or GUI processes the action launches may outlive it.
    const job = if (wait) actionJob() catch null else null;
    defer if (job) |handle| w.CloseHandle(handle);
    var process: os_windows.PROCESS_INFORMATION = undefined;
    if (windows_ext.CreateProcessW(image_z, raw, null, null, @intFromBool(wait), .{ .detached_process = !wait, .create_suspended = wait }, null, null, &startup, &process) == 0)
        return switch (std.os.windows.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
            .ACCESS_DENIED => error.AccessDenied,
            .BAD_EXE_FORMAT => error.InvalidExecutable,
            else => error.CreateProcessFailed,
        };
    defer w.CloseHandle(process.hProcess);
    defer w.CloseHandle(process.hThread);
    errdefer {
        _ = win32_sys.TerminateProcess(process.hProcess, 1);
        _ = win32_sys.WaitForSingleObject(process.hProcess, win32_types.INFINITE);
    }
    if (!wait) return 0;
    // Some caller-owned jobs cannot nest (notably with UI restrictions).
    // Preserve CLI availability there; lifetime cleanup is best effort.
    if (job) |handle| _ = jobs.AssignProcessToJobObject(handle, process.hProcess);
    if (ResumeThread(process.hThread) == 0xFFFFFFFF) return error.ResumeFailed;
    if (win32_sys.WaitForSingleObject(process.hProcess, win32_types.INFINITE) != win32_types.WAIT_OBJECT_0) return error.WaitFailed;
    var code: u32 = undefined;
    if (win32_sys.GetExitCodeProcess(process.hProcess, &code) == 0) return error.ExitCodeUnavailable;
    return code;
}

/// The launcher's own path after any link, as std's `executablePathAlloc`
/// gives it on Windows (`processExecutablePath` in `lib/std/Io/Threaded.zig`):
/// the PEB's image path, opened, and its final path in DOS form, as WTF-8.
fn selfPathAlloc(alloc: std.mem.Allocator) ![]u8 {
    var path = try std.Io.Threaded.wToPrefixedFileW(null, w.peb().ProcessParameters.ImagePathName.sliceZ(), .{});
    const handle = try win32_sys.openFile(path.span(), .{
        .access_mask = win32_types.SYNCHRONIZE | win32_types.GENERIC_READ,
        .creation = win32_types.FILE_OPEN,
        .filter = .any,
    });
    defer w.CloseHandle(handle);
    const final = try win32_sys.getFinalPathNameByHandle(handle, &path.data);
    return std.unicode.wtf16LeToWtf8Alloc(alloc, final);
}

fn inheritableStdHandle(id: w.DWORD) !?w.HANDLE {
    const handle = win32_sys.GetStdHandle(id);
    if (handle == null or handle == w.INVALID_HANDLE_VALUE) return handle;
    var copy: w.HANDLE = undefined;
    if (win32_sys.DuplicateHandle(w.GetCurrentProcess(), handle.?, w.GetCurrentProcess(), &copy, 0, win32_types.TRUE, w.DUPLICATE_SAME_ACCESS) == 0) {
        if (std.os.windows.GetLastError() == .INVALID_HANDLE) return null;
        return error.StandardHandleUnavailable;
    }
    return copy;
}

fn actionJob() !w.HANDLE {
    const job = jobs.CreateJobObjectW(null, null) orelse return error.ActionJobFailed;
    errdefer w.CloseHandle(job);
    var limits: jobs.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
    limits.BasicLimitInformation.LimitFlags = jobs.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE | 0x1000; // SILENT_BREAKAWAY_OK
    if (jobs.SetInformationJobObject(job, .extended_limit_information, &limits, @sizeOf(@TypeOf(limits))) == 0) return error.ActionJobFailed;
    return job;
}

fn ignoreControl(kind: w.DWORD) callconv(.winapi) win32_types.BOOL {
    return @intFromBool(kind == 0 or kind == 1); // CTRL_C_EVENT / CTRL_BREAK_EVENT
}

extern "kernel32" fn GetCommandLineW() callconv(.winapi) [*:0]const u16;
extern "kernel32" fn GetStartupInfoW(*w.STARTUPINFOW) callconv(.winapi) void;
extern "kernel32" fn ResumeThread(w.HANDLE) callconv(.winapi) w.DWORD;

// ---------------------------------------------------------------------------------------------
// Termarchy: `termarchy.com +attach <pipe>`, a session's tab on the app's shared SSH connection
// (src/apprt/win32/attach.zig). It relays its console to the app's pipes: to `<pipe>` what is
// typed as `[1][u32 length][bytes]` frames and the console's size as
// `[2][u32 4][u16 columns][u16 rows]` (the first frame); from `<pipe>.out` the server's bytes,
// written as they come. A pipe per direction: on one handle, a read waiting for the server
// would hold back the typing. When the app closes `<pipe>.out` it ends, and so does its tab.

const attach_frame_data: u8 = 1;
const attach_frame_size: u8 = 2;

fn attachPipe(args: std.process.Args) ?[]const u16 {
    var it = args.iterateAllocator(std.heap.page_allocator) catch return null;
    _ = it.next();
    const first = it.next() orelse return null;
    if (!std.mem.eql(u8, first, "+attach")) return null;
    const name = it.next() orelse return null;
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(std.heap.page_allocator, name) catch return null;
    return wide;
}

/// Opens the app's pipe, waiting a few seconds for it to be served.
fn openAttachPipe(name: [*:0]const u16, access: u32) w.HANDLE {
    var tries: usize = 0;
    var pipe = CreateFileW(name, access, 0, null, OPEN_EXISTING, 0, null);
    while (pipe == w.INVALID_HANDLE_VALUE and tries < 50) : (tries += 1) {
        _ = WaitNamedPipeW(name, 100);
        pipe = CreateFileW(name, access, 0, null, OPEN_EXISTING, 0, null);
    }
    if (pipe == w.INVALID_HANDLE_VALUE) win32_sys.ExitProcess(1);
    return pipe;
}

const INPUT_RECORD = extern struct {
    EventType: u16,
    Event: extern union {
        KeyEvent: extern struct {
            bKeyDown: win32_types.BOOL,
            wRepeatCount: u16,
            wVirtualKeyCode: u16,
            wVirtualScanCode: u16,
            uChar: u16,
            dwControlKeyState: u32,
        },
        raw: [16]u8,
    },
};
const COORD = extern struct { X: i16, Y: i16 };
const SMALL_RECT = extern struct { Left: i16, Top: i16, Right: i16, Bottom: i16 };
const CONSOLE_SCREEN_BUFFER_INFO = extern struct {
    dwSize: COORD,
    dwCursorPosition: COORD,
    wAttributes: u16,
    srWindow: SMALL_RECT,
    dwMaximumWindowSize: COORD,
};
const KEY_EVENT: u16 = 0x0001;
const WINDOW_BUFFER_SIZE_EVENT: u16 = 0x0004;
const ENABLE_WINDOW_INPUT: u32 = 0x0008;
const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200;
const ENABLE_PROCESSED_OUTPUT: u32 = 0x0001;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004;
const DISABLE_NEWLINE_AUTO_RETURN: u32 = 0x0008;
const GENERIC_READ: u32 = 0x80000000;
const GENERIC_WRITE: u32 = 0x40000000;
const OPEN_EXISTING: u32 = 3;

extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: u32, share: u32, security: ?*anyopaque, creation: u32, flags: u32, template: ?w.HANDLE) callconv(.winapi) w.HANDLE;
extern "kernel32" fn WaitNamedPipeW(name: [*:0]const u16, timeout: u32) callconv(.winapi) win32_types.BOOL;
extern "kernel32" fn ReadConsoleInputW(input: w.HANDLE, records: [*]INPUT_RECORD, len: u32, read: *u32) callconv(.winapi) win32_types.BOOL;
extern "kernel32" fn SetConsoleMode(handle: w.HANDLE, mode: u32) callconv(.winapi) win32_types.BOOL;
extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) win32_types.BOOL;
extern "kernel32" fn SetConsoleCP(code_page: u32) callconv(.winapi) win32_types.BOOL;
const CP_UTF8: u32 = 65001;
extern "kernel32" fn GetConsoleScreenBufferInfo(output: w.HANDLE, info: *CONSOLE_SCREEN_BUFFER_INFO) callconv(.winapi) win32_types.BOOL;

var attach_pipe_handle: w.HANDLE = undefined;
var attach_server_handle: w.HANDLE = undefined;
var attach_output: w.HANDLE = undefined;

fn attach(name: []const u16) noreturn {
    attach_pipe_handle = openAttachPipe(@ptrCast(name.ptr), GENERIC_WRITE);
    const out_name = std.mem.concatWithSentinel(std.heap.page_allocator, u16, &.{ name, std.unicode.utf8ToUtf16LeStringLiteral(".out") }, 0) catch win32_sys.ExitProcess(1);
    attach_server_handle = openAttachPipe(out_name.ptr, GENERIC_READ);
    const input = win32_sys.GetStdHandle(win32_types.STD_INPUT_HANDLE) orelse win32_sys.ExitProcess(1);
    attach_output = win32_sys.GetStdHandle(win32_types.STD_OUTPUT_HANDLE) orelse win32_sys.ExitProcess(1);
    _ = SetConsoleMode(input, ENABLE_WINDOW_INPUT | ENABLE_VIRTUAL_TERMINAL_INPUT);
    _ = SetConsoleMode(attach_output, ENABLE_PROCESSED_OUTPUT | ENABLE_VIRTUAL_TERMINAL_PROCESSING | DISABLE_NEWLINE_AUTO_RETURN);
    // The server's bytes are UTF-8; the console would read them in its OEM code page (437, 850).
    _ = SetConsoleOutputCP(CP_UTF8);
    _ = SetConsoleCP(CP_UTF8);
    sendSize();
    const output_thread = std.Thread.spawn(.{}, attachOutput, .{}) catch win32_sys.ExitProcess(1);
    output_thread.detach();

    var records: [64]INPUT_RECORD = undefined;
    var pending_high: u16 = 0;
    while (true) {
        var count: u32 = 0;
        if (ReadConsoleInputW(input, &records, records.len, &count) == 0) win32_sys.ExitProcess(0);
        var bytes: [64 * 4 * 4]u8 = undefined;
        var len: usize = 0;
        for (records[0..count]) |record| switch (record.EventType) {
            KEY_EVENT => {
                const key = record.Event.KeyEvent;
                if (key.bKeyDown == 0 or key.uChar == 0) continue;
                var units: [2]u16 = undefined;
                var n: usize = 1;
                if (std.unicode.utf16IsHighSurrogate(key.uChar)) {
                    pending_high = key.uChar;
                    continue;
                } else if (std.unicode.utf16IsLowSurrogate(key.uChar) and pending_high != 0) {
                    units = .{ pending_high, key.uChar };
                    n = 2;
                } else units[0] = key.uChar;
                pending_high = 0;
                var utf8: [8]u8 = undefined;
                const m = std.unicode.utf16LeToUtf8(&utf8, units[0..n]) catch continue;
                var repeat: usize = @max(key.wRepeatCount, 1);
                while (repeat > 0 and len + m <= bytes.len) : (repeat -= 1) {
                    @memcpy(bytes[len..][0..m], utf8[0..m]);
                    len += m;
                }
            },
            WINDOW_BUFFER_SIZE_EVENT => sendSize(),
            else => {},
        };
        if (len > 0) sendFrame(attach_frame_data, bytes[0..len]);
    }
}

/// The console's visible size, as the first frame and on every change.
fn sendSize() void {
    var info: CONSOLE_SCREEN_BUFFER_INFO = undefined;
    if (GetConsoleScreenBufferInfo(attach_output, &info) == 0) return;
    var payload: [4]u8 = undefined;
    std.mem.writeInt(u16, payload[0..2], @intCast(@max(1, info.srWindow.Right - info.srWindow.Left + 1)), .little);
    std.mem.writeInt(u16, payload[2..4], @intCast(@max(1, info.srWindow.Bottom - info.srWindow.Top + 1)), .little);
    sendFrame(attach_frame_size, &payload);
}

fn sendFrame(kind: u8, payload: []const u8) void {
    var header: [5]u8 = undefined;
    header[0] = kind;
    std.mem.writeInt(u32, header[1..5], @intCast(payload.len), .little);
    if (!writeAllHandle(attach_pipe_handle, &header) or !writeAllHandle(attach_pipe_handle, payload)) win32_sys.ExitProcess(0);
}

fn writeAllHandle(handle: w.HANDLE, bytes: []const u8) bool {
    var at: usize = 0;
    while (at < bytes.len) {
        var written: u32 = 0;
        if (win32_sys.WriteFile(handle, bytes[at..].ptr, @intCast(bytes.len - at), &written, null) == 0) return false;
        at += written;
    }
    return true;
}

/// The server's bytes to the console, until the app closes the pipe; then the relay ends.
fn attachOutput() void {
    var buf: [32 * 1024]u8 = undefined;
    while (true) {
        var got: u32 = 0;
        if (win32_sys.ReadFile(attach_server_handle, &buf, buf.len, &got, null) == 0 or got == 0) break;
        if (!writeAllHandle(attach_output, buf[0..got])) break;
    }
    win32_sys.ExitProcess(0);
}
