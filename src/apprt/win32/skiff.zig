//! Termarchy: the skiff sessions of a server, in a column on the left of each window.
//!
//! A worker runs `ssh -T <host> skiff watch`, whose every line is the whole list
//! (`{"sessions":[...],"collapsed":[...]}`), and keeps the last one. Each window's column
//! paints it, a line per session with its agent's state, under the session's space; a click
//! opens the session in a new tab of that window (`ssh -t <host> skiff open <name>`). The
//! host is `TERMARCHY_SKIFF_HOST` from the environment, `corsair` when it is not set, and an
//! empty value turns the column off. Under the sessions, the same host's browser tabs
//! (`browser.zig`), each opened in a window of its own.

const std = @import("std");
const builtin = @import("builtin");
const browser = @import("browser.zig");
const win32 = @import("../win32.zig");
const c = @import("consts.zig");
const gdi = @import("gdi.zig");
const global = @import("../../global.zig");
const sys = @import("sys.zig");
const thread_role = @import("../../sync/thread_role.zig");
const windows_ext = @import("../../os/windows_ext.zig");
const windows_shell = @import("../../config/windows_shell.zig");

const Host = win32.Host;
const HWND = win32.HWND;
const LPARAM = win32.LPARAM;
const LRESULT = win32.LRESULT;
const PAINTSTRUCT = win32.PAINTSTRUCT;
const RECT = win32.RECT;
const WNDCLASSEXW = win32.WNDCLASSEXW;
const WPARAM = win32.WPARAM;

const log = std.log.scoped(.termarchy_skiff);


/// The column's width at 96 dpi, and a line's height.
const column_width_96 = 200;
const row_height_96 = 24;
const heading_height_96 = 22;

const background: u32 = rgb(0x18, 0x18, 0x25);
const text_color: u32 = rgb(0xcd, 0xd6, 0xf4);
const dim_color: u32 = rgb(0x93, 0x99, 0xb2);
const hover_color: u32 = rgb(0x31, 0x32, 0x44);

fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

/// A session as `skiff watch` lists it; only what the column shows.
const Session = struct {
    name: []const u8,
    space: ?[]const u8 = null,
    title: ?[]const u8 = null,
    state: []const u8 = "idle",
};

const Snapshot = struct {
    sessions: []const Session = &.{},
    collapsed: []const []const u8 = &.{},
};

/// The last list, its lines in the order they are painted, and who paints them.
const Shared = struct {
    mutex: std.Io.Mutex = .init,
    parsed: ?std.json.Parsed(Snapshot) = null,
    /// Whether the worker has a live connection (else the column says why not).
    live: bool = false,
    columns: [16]?HWND = @splat(null),
    started: bool = false,
    /// The session clicked last, waiting for its window to open it (`openPending`), told by
    /// `c.WM_TERMARCHY_SKIFF_OPEN`.
    pending_open: [128]u8 = undefined,
    pending_len: usize = 0,
};

var shared: Shared = .{};
var class_atom: u16 = 0;
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("termarchy.skiff.column");

fn lock() void {
    shared.mutex.lockUncancelable(global.io());
}

fn unlock() void {
    shared.mutex.unlock(global.io());
}

/// The host from the environment, or `corsair`; null when the column is off.
fn skiffHost(buf: []u8) ?[]const u8 {
    const value = global.environ().getAlloc(std.heap.page_allocator, "TERMARCHY_SKIFF_HOST") catch {
        @memcpy(buf[0.."corsair".len], "corsair");
        return buf[0.."corsair".len];
    };
    defer std.heap.page_allocator.free(value);
    if (value.len == 0 or value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

/// Whether the column is shown: a host to ask. Never in the tests, whose layouts are the
/// Noctty's and which must not start ssh.
pub fn enabled() bool {
    if (builtin.is_test) return false;
    var buf: [256]u8 = undefined;
    return skiffHost(&buf) != null;
}

/// The column's width in the window's pixels, 0 when it is off.
pub fn columnWidth(hwnd: ?HWND) i32 {
    if (!enabled()) return 0;
    return scaled(hwnd, column_width_96);
}

fn scaled(hwnd: ?HWND, value: i32) i32 {
    const dpi: i32 = if (hwnd) |h| @intCast(sys.GetDpiForWindow(h)) else 96;
    return @divTrunc(value * (if (dpi == 0) 96 else dpi), 96);
}

/// Places the column of window `parent` at `rect` (its left edge, from the content's top to
/// its bottom), making it the first time.
pub fn place(parent: HWND, rect: RECT) void {
    if (!enabled()) return;
    startWorker();
    const column = columnOf(parent) orelse makeColumn(parent) orelse return;
    _ = sys.SetWindowPos(column, null, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW);
}

fn columnOf(parent: HWND) ?HWND {
    lock();
    defer unlock();
    for (shared.columns) |maybe| {
        const column = maybe orelse continue;
        if (sys.GetParent(column) == parent) return column;
    }
    return null;
}

fn makeColumn(parent: HWND) ?HWND {
    const hinstance = sys.GetModuleHandleW(null);
    if (class_atom == 0) {
        var wc: WNDCLASSEXW = .{
            .cbSize = @sizeOf(WNDCLASSEXW),
            .style = 0,
            .lpfnWndProc = &columnProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = null,
            .hCursor = sys.LoadCursorW(null, c.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = null,
        };
        class_atom = sys.RegisterClassExW(&wc);
        if (class_atom == 0) return null;
    }
    const column = sys.CreateWindowExW(0, class_name, class_name, c.WS_CHILD | c.WS_VISIBLE, 0, 0, 0, 0, parent, null, hinstance, null) orelse return null;
    lock();
    defer unlock();
    for (&shared.columns) |*slot| {
        if (slot.* == null) {
            slot.* = column;
            break;
        }
    }
    return column;
}

fn forgetColumn(column: HWND) void {
    lock();
    defer unlock();
    for (&shared.columns) |*slot| {
        if (slot.* == column) slot.* = null;
    }
}

/// Repaints every column: the list changed. InvalidateRect may be called from any thread.
fn repaintColumns() void {
    lock();
    defer unlock();
    for (shared.columns) |maybe| {
        if (maybe) |column| _ = sys.InvalidateRect(column, null, 0);
    }
}

fn startWorker() void {
    lock();
    const started = shared.started;
    shared.started = true;
    unlock();
    if (started) return;
    var host_buf: [256]u8 = undefined;
    if (skiffHost(&host_buf)) |host| browser.start(host, &repaintColumns);
    const thread = std.Thread.spawn(.{}, workerMain, .{}) catch |err| {
        log.warn("skiff worker did not start err={}", .{err});
        return;
    };
    thread.detach();
}

/// Runs `skiff watch` on the host for as long as the app runs, again 5 s after it ends.
fn workerMain() void {
    const role_scope = thread_role.enter(.{ .worker = "skiff" });
    defer role_scope.exit();
    var host_buf: [256]u8 = undefined;
    const host = skiffHost(&host_buf) orelse return;
    while (true) {
        watch(host) catch |err| log.warn("skiff watch ended err={}", .{err});
        setLive(false);
        std.Io.sleep(global.io(), .fromSeconds(5), .awake) catch {};
    }
}

fn setLive(live: bool) void {
    lock();
    shared.live = live;
    unlock();
    repaintColumns();
}

fn watch(host: []const u8) !void {
    const alloc = std.heap.page_allocator;
    const io = global.io();
    const ssh = try sshExecutable(alloc);
    defer alloc.free(ssh);
    var child = try windows_ext.spawnChildHoldingInheritLock(io, .{
        .argv = &.{ ssh, "-T", "-o", "BatchMode=yes", "-o", "ServerAliveInterval=30", host, "skiff", "watch" },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    defer _ = child.wait(io) catch {};
    const stdout = child.stdout orelse return error.Unexpected;
    const buffer = try alloc.alloc(u8, 1 << 20);
    defer alloc.free(buffer);
    var reader = stdout.readerStreaming(io, buffer);
    while (try reader.interface.takeDelimiter('\n')) |line| {
        const parsed = std.json.parseFromSlice(Snapshot, alloc, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
            log.warn("skiff line not understood err={}", .{err});
            continue;
        };
        lock();
        if (shared.parsed) |old| old.deinit();
        shared.parsed = parsed;
        shared.live = true;
        unlock();
        repaintColumns();
    }
}

fn sshExecutable(alloc: std.mem.Allocator) ![]u8 {
    const fallback = "C:\\Windows\\System32\\OpenSSH\\ssh.exe";
    std.Io.Dir.accessAbsolute(global.io(), fallback, .{}) catch return try alloc.dupe(u8, "ssh.exe");
    return try alloc.dupe(u8, fallback);
}

/// A painted line: a space's heading, a session (its index in the list), a browser tab (its
/// index in `browser.lockTabs`), or why there are no sessions yet.
const Line = union(enum) {
    heading: []const u8,
    session: usize,
    tab: usize,
    notice: []const u8,
};

/// The lines in the order skiff lists them: sessions without a space first, then each space
/// under its heading, in the order the spaces first appear (folded spaces show only the
/// heading); then the browser's tabs under "Browser".
fn lines(maybe_snapshot: ?Snapshot, tab_count: usize, out: []Line) usize {
    var count = sessionLines(maybe_snapshot, out);
    if (tab_count == 0 or count == out.len) return count;
    out[count] = .{ .heading = "Browser" };
    count += 1;
    for (0..tab_count) |index| {
        if (count == out.len) return count;
        out[count] = .{ .tab = index };
        count += 1;
    }
    return count;
}

fn sessionLines(maybe_snapshot: ?Snapshot, out: []Line) usize {
    const snapshot = maybe_snapshot orelse {
        out[0] = .{ .notice = "Connecting to skiff…" };
        return 1;
    };
    var count: usize = 0;
    for (snapshot.sessions, 0..) |session, index| {
        if (session.space != null) continue;
        if (count == out.len) return count;
        out[count] = .{ .session = index };
        count += 1;
    }
    var seen: [64][]const u8 = undefined;
    var seen_len: usize = 0;
    for (snapshot.sessions) |first| {
        const space = first.space orelse continue;
        var known = false;
        for (seen[0..seen_len]) |s| {
            if (std.mem.eql(u8, s, space)) known = true;
        }
        if (known or seen_len == seen.len) continue;
        seen[seen_len] = space;
        seen_len += 1;
        if (count == out.len) return count;
        out[count] = .{ .heading = space };
        count += 1;
        var folded = false;
        for (snapshot.collapsed) |name| {
            if (std.mem.eql(u8, name, space)) folded = true;
        }
        if (folded) continue;
        for (snapshot.sessions, 0..) |session, index| {
            const own = session.space orelse continue;
            if (!std.mem.eql(u8, own, space)) continue;
            if (count == out.len) return count;
            out[count] = .{ .session = index };
            count += 1;
        }
    }
    return count;
}

fn stateColor(state: []const u8) ?u32 {
    if (std.mem.eql(u8, state, "working")) return rgb(0xf9, 0xe2, 0xaf);
    if (std.mem.eql(u8, state, "asking")) return rgb(0xf3, 0x8b, 0xa8);
    if (std.mem.eql(u8, state, "ready")) return rgb(0x94, 0xe2, 0xd5);
    return null;
}

fn paint(column: HWND) void {
    var ps: PAINTSTRUCT = undefined;
    const hdc = sys.BeginPaint(column, &ps) orelse return;
    defer _ = sys.EndPaint(column, &ps);
    var client: RECT = undefined;
    _ = sys.GetClientRect(column, &client);
    gdi.fillSolidRect(hdc, client, background);
    _ = sys.SetBkMode(hdc, c.TRANSPARENT);

    lock();
    defer unlock();
    const row = scaled(column, row_height_96);
    const heading = scaled(column, heading_height_96);
    const pad = scaled(column, 10);
    const snapshot: ?Snapshot = if (shared.parsed) |p| p.value else null;
    const pages = browser.lockTabs();
    defer browser.unlockTabs();
    var buf: [256]Line = undefined;
    const count = lines(snapshot, pages.len, &buf);
    var y: i32 = pad;
    const hovered = hoveredLine(column, pages.len);
    for (buf[0..count], 0..) |line, index| {
        switch (line) {
            .heading => |space| {
                _ = sys.SetTextColor(hdc, dim_color);
                var rect: RECT = .{ .left = pad, .top = y + scaled(column, 6), .right = client.right - pad, .bottom = y + heading };
                drawText(hdc, space, &rect);
                y += heading;
            },
            .notice => |text| {
                _ = sys.SetTextColor(hdc, dim_color);
                var rect: RECT = .{ .left = pad, .top = y, .right = client.right - pad, .bottom = y + row };
                drawText(hdc, text, &rect);
                y += row;
            },
            .tab => |at| {
                const page = pages[at];
                if (hovered == index) gdi.fillSolidRect(hdc, .{ .left = 0, .top = y, .right = client.right, .bottom = y + row }, hover_color);
                _ = sys.SetTextColor(hdc, text_color);
                var rect: RECT = .{ .left = pad + scaled(column, 16), .top = y, .right = client.right - pad, .bottom = y + row };
                drawText(hdc, if (page.title.len > 0) page.title else page.url, &rect);
                y += row;
            },
            .session => |at| {
                const session = snapshot.?.sessions[at];
                if (hovered == index) gdi.fillSolidRect(hdc, .{ .left = 0, .top = y, .right = client.right, .bottom = y + row }, hover_color);
                const dot = scaled(column, 8);
                if (stateColor(session.state)) |color| {
                    const top = y + @divTrunc(row - dot, 2);
                    gdi.drawStatusBadge(hdc, .{ .left = pad, .top = top, .right = pad + dot, .bottom = top + dot }, .disc, color, background, 1, false);
                }
                _ = sys.SetTextColor(hdc, text_color);
                var rect: RECT = .{ .left = pad + dot + scaled(column, 8), .top = y, .right = client.right - pad, .bottom = y + row };
                drawText(hdc, session.title orelse session.name, &rect);
                y += row;
            },
        }
        if (y > client.bottom) break;
    }
    if (!shared.live and snapshot != null) {
        _ = sys.SetTextColor(hdc, dim_color);
        var rect: RECT = .{ .left = pad, .top = client.bottom - row - pad, .right = client.right - pad, .bottom = client.bottom - pad };
        drawText(hdc, "skiff: reconnecting…", &rect);
    }
}

fn drawText(hdc: win32.HDC, text: []const u8, rect: *RECT) void {
    var wide: [512:0]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], text) catch return;
    wide[len] = 0;
    gdi.drawTextWz(hdc, wide[0..len :0], rect, c.DT_SINGLELINE | c.DT_VCENTER | c.DT_END_ELLIPSIS | c.DT_NOPREFIX);
}

/// The line under the mouse, from the column's last WM_MOUSEMOVE.
var hover_column: ?HWND = null;
var hover_y: i32 = -1;

fn hoveredLine(column: HWND, tab_count: usize) ?usize {
    if (hover_column != column or hover_y < 0) return null;
    return lineAt(column, hover_y, tab_count);
}

/// Which painted line is at `y` in `column`; call with the mutex and the tabs held.
fn lineAt(column: HWND, y: i32, tab_count: usize) ?usize {
    const snapshot: ?Snapshot = if (shared.parsed) |p| p.value else null;
    var buf: [256]Line = undefined;
    const count = lines(snapshot, tab_count, &buf);
    const row = scaled(column, row_height_96);
    const heading = scaled(column, heading_height_96);
    var top: i32 = scaled(column, 10);
    for (buf[0..count], 0..) |line, index| {
        const height = switch (line) {
            .heading => heading,
            .session, .tab, .notice => row,
        };
        if (y >= top and y < top + height) return index;
        top += height;
    }
    return null;
}

fn click(column: HWND, y: i32) void {
    lock();
    defer unlock();
    const snapshot: ?Snapshot = if (shared.parsed) |p| p.value else null;
    const pages = browser.lockTabs();
    const index = lineAt(column, y, pages.len) orelse return browser.unlockTabs();
    var buf: [256]Line = undefined;
    const count = lines(snapshot, pages.len, &buf);
    if (index >= count) return browser.unlockTabs();
    switch (buf[index]) {
        .heading, .notice => return browser.unlockTabs(),
        .tab => |at| {
            // Copied: the tab list may change once unlocked, and opening the window runs its
            // messages, whose painting takes the locks.
            var id_buf: [64]u8 = undefined;
            var title_buf: [256]u8 = undefined;
            const page = pages[at];
            const id_len = @min(page.id.len, id_buf.len);
            const title = if (page.title.len > 0) page.title else page.url;
            const title_len = @min(title.len, title_buf.len);
            @memcpy(id_buf[0..id_len], page.id[0..id_len]);
            @memcpy(title_buf[0..title_len], title[0..title_len]);
            browser.unlockTabs();
            unlock();
            defer lock();
            browser.open(.{ .id = id_buf[0..id_len], .title = title_buf[0..title_len] });
            return;
        },
        .session => |at| {
            browser.unlockTabs();
            const name = snapshot.?.sessions[at].name;
            if (name.len > shared.pending_open.len) return;
            @memcpy(shared.pending_open[0..name.len], name);
            shared.pending_len = name.len;
        },
    }
    const parent = sys.GetParent(column) orelse return;
    _ = sys.PostMessageW(parent, c.WM_TERMARCHY_SKIFF_OPEN, 0, 0);
}

fn columnProc(hwnd: HWND, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT {
    switch (msg) {
        c.WM_PAINT => {
            paint(hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_MOUSEMOVE => {
            const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lParam)) >> 16))));
            if (hover_column != hwnd or hover_y != y) {
                hover_column = hwnd;
                hover_y = y;
                _ = sys.InvalidateRect(hwnd, null, 0);
            }
            return 0;
        },
        c.WM_LBUTTONUP => {
            const y: i32 = @as(i16, @bitCast(@as(u16, @truncate(@as(usize, @bitCast(lParam)) >> 16))));
            click(hwnd, y);
            return 0;
        },
        c.WM_DESTROY => {
            forgetColumn(hwnd);
            return 0;
        },
        else => return sys.DefWindowProcW(hwnd, msg, wParam, lParam),
    }
}

/// Opens, in a new tab of `host`, the session its column was clicked on: `ssh -t <host> skiff
/// open <name>`, as an SSH profile (no shell integration, home as its directory).
pub fn openPending(host: *Host) void {
    var name_buf: [128]u8 = undefined;
    lock();
    const len = shared.pending_len;
    @memcpy(name_buf[0..len], shared.pending_open[0..len]);
    shared.pending_len = 0;
    unlock();
    if (len == 0) return;
    const name = name_buf[0..len];

    var host_buf: [256]u8 = undefined;
    const server = skiffHost(&host_buf) orelse return;
    const alloc = std.heap.page_allocator;
    const ssh = sshExecutable(alloc) catch return;
    defer alloc.free(ssh);
    const ssh_z = alloc.dupeSentinel(u8, ssh, 0) catch return;
    defer alloc.free(ssh_z);
    const server_z = alloc.dupeSentinel(u8, server, 0) catch return;
    defer alloc.free(server_z);
    const name_z = alloc.dupeSentinel(u8, name, 0) catch return;
    defer alloc.free(name_z);
    const key = std.fmt.allocPrint(alloc, "skiff:{s}", .{name}) catch return;
    defer alloc.free(key);
    const argv = [_][:0]const u8{ ssh_z, "-t", server_z, "skiff", "open", name_z };
    const profile: windows_shell.Profile = .{
        .kind = .ssh,
        .key = key,
        .label = name,
        .command = .{ .direct = &argv },
    };
    const source = host.activeSurface() orelse return;
    const surface = host.app.createProfileSurface(.{ .surface = source.core() }, &profile, .tab) catch |err| {
        log.warn("skiff session did not open err={}", .{err});
        return;
    };
    host.app.activateSurface(surface);
}
