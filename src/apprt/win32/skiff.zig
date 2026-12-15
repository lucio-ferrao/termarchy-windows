//! Termarchy: a server's skiff sessions and browser tabs, in a column on the left of each window.
//!
//! The column's first line is the server: "Connect to a server…" until one is chosen, from the
//! hosts of the SSH config (`~/.ssh/config`, as `ssh` reads it); the choice is kept in the app's
//! data folder (`termarchy-server`) for the next start. Everything about the connection (user,
//! port, key, jumps, the browser's `LocalForward`) is the SSH config's.
//!
//! A worker runs `ssh -T <server> skiff watch`, whose every line is the whole list
//! (`{"sessions":[...],"collapsed":[...]}`), and keeps the last one; a server without skiff has
//! no sessions in the column. Each line is a session with its agent's state, under the
//! session's space; a click opens the session in a new tab of that window
//! (`ssh -t <server> skiff open <name>`). Under the sessions, the server's browser tabs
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
const windows_ssh_hosts = @import("../../config/windows_ssh_hosts.zig");

const Host = win32.Host;
const HWND = win32.HWND;
const LPARAM = win32.LPARAM;
const LRESULT = win32.LRESULT;
const PAINTSTRUCT = win32.PAINTSTRUCT;
const RECT = win32.RECT;
const WNDCLASSEXW = win32.WNDCLASSEXW;
const WPARAM = win32.WPARAM;
const HANDLE = std.os.windows.HANDLE;

const log = std.log.scoped(.termarchy_skiff);

/// The column's width at 96 dpi, and a line's height.
const column_width_96 = 200;
const row_height_96 = 24;
const heading_height_96 = 22;

const background: u32 = rgb(0x18, 0x18, 0x25);
const text_color: u32 = rgb(0xcd, 0xd6, 0xf4);
const dim_color: u32 = rgb(0x93, 0x99, 0xb2);
const hover_color: u32 = rgb(0x31, 0x32, 0x44);

/// The file in the app's data folder that keeps the chosen server.
const server_file = "termarchy-server";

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

/// The server: a host alias of the SSH config, as `ssh` takes it.
pub const Server = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,

    pub fn get(self: *const Server) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Server, value: []const u8) void {
        self.len = @min(value.len, self.buf.len);
        @memcpy(self.buf[0..self.len], value[0..self.len]);
    }
};

/// The server, the last list, and who paints them.
const Shared = struct {
    mutex: std.Io.Mutex = .init,
    server: Server = .{},
    loaded: bool = false,
    /// Counts the server's changes, for the workers to notice one.
    generation: u32 = 0,
    parsed: ?std.json.Parsed(Snapshot) = null,
    /// Whether the worker has a live connection (else the column says why not).
    live: bool = false,
    /// Whether the server answered that it has no skiff (exit status 127).
    no_skiff: bool = false,
    /// The running `skiff watch`, to end it when the server changes.
    process: ?HANDLE = null,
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

pub const Current = struct { server: Server, generation: u32 };

/// The server now (empty: none) and its generation, for the workers.
pub fn currentServer() Current {
    lock();
    defer unlock();
    return .{ .server = shared.server, .generation = shared.generation };
}

/// Whether the server changed since `generation`.
pub fn serverChanged(generation: u32) bool {
    lock();
    defer unlock();
    return shared.generation != generation;
}

/// Waits `seconds`, or less if the server changes meanwhile.
pub fn waitUnlessChanged(generation: u32, seconds: u32) void {
    for (0..seconds) |_| {
        if (serverChanged(generation)) return;
        std.Io.sleep(global.io(), .fromSeconds(1), .awake) catch {};
    }
}

/// The column's width in the window's pixels. Never in the tests, whose layouts are the
/// Noctty's.
pub fn columnWidth(hwnd: ?HWND) i32 {
    if (builtin.is_test) return 0;
    return scaled(hwnd, column_width_96);
}

fn scaled(hwnd: ?HWND, value: i32) i32 {
    const dpi: i32 = if (hwnd) |h| @intCast(sys.GetDpiForWindow(h)) else 96;
    return @divTrunc(value * (if (dpi == 0) 96 else dpi), 96);
}

/// Places the column of window `parent` at `rect` (its left edge, from the content's top to
/// its bottom), making it the first time.
pub fn place(parent: HWND, rect: RECT) void {
    if (builtin.is_test) return;
    loadServer();
    startWorker();
    const column = columnOf(parent) orelse makeColumn(parent) orelse return;
    _ = sys.SetWindowPos(column, null, rect.left, rect.top, rect.right - rect.left, rect.bottom - rect.top, c.SWP_NOZORDER | c.SWP_NOACTIVATE | c.SWP_SHOWWINDOW);
}

/// Reads the chosen server from the data folder, once.
fn loadServer() void {
    lock();
    const loaded = shared.loaded;
    shared.loaded = true;
    unlock();
    if (loaded) return;
    const alloc = std.heap.page_allocator;
    const path = win32.localAppDataPathAlloc(alloc, server_file) orelse return;
    defer alloc.free(path);
    const contents = std.Io.Dir.cwd().readFileAlloc(global.io(), path, alloc, .limited(1024)) catch return;
    defer alloc.free(contents);
    lock();
    shared.server.set(std.mem.trim(u8, contents, " \r\n\t"));
    unlock();
}

/// Connects to `server` (empty: disconnects): ends what ran for the old one, keeps the choice.
fn chooseServer(server: []const u8) void {
    lock();
    if (std.mem.eql(u8, shared.server.get(), server)) {
        unlock();
        return;
    }
    shared.server.set(server);
    shared.generation +%= 1;
    if (shared.parsed) |old| old.deinit();
    shared.parsed = null;
    shared.live = false;
    shared.no_skiff = false;
    if (shared.process) |process| _ = sys.TerminateProcess(process, 1);
    unlock();
    browser.serverChanged();
    saveServer(server);
    repaintColumns();
}

fn saveServer(server: []const u8) void {
    const alloc = std.heap.page_allocator;
    const io = global.io();
    const path = win32.localAppDataPathAlloc(alloc, server_file) orelse return;
    defer alloc.free(path);
    if (std.fs.path.dirname(path)) |dir| std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    var file = std.Io.Dir.createFileAbsolute(io, path, .{ .truncate = true }) catch |err| {
        log.warn("termarchy server not saved err={}", .{err});
        return;
    };
    defer file.close(io);
    file.writeStreamingAll(io, server) catch |err| log.warn("termarchy server not saved err={}", .{err});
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

/// Repaints every column: what it shows changed. InvalidateRect may be called from any thread.
pub fn repaintColumns() void {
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
    browser.start();
    const thread = std.Thread.spawn(.{}, workerMain, .{}) catch |err| {
        log.warn("skiff worker did not start err={}", .{err});
        return;
    };
    thread.detach();
}

/// Runs `skiff watch` on the server for as long as the app runs. After a connection that
/// brought nothing, the next try waits twice as long, up to 5 minutes (each try may ask for
/// a key's approval); a server without skiff is not asked again until it changes.
fn workerMain() void {
    const role_scope = thread_role.enter(.{ .worker = "skiff" });
    defer role_scope.exit();
    var delay: u32 = 5;
    while (true) {
        const now = currentServer();
        lock();
        const no_skiff = shared.no_skiff;
        unlock();
        if (now.server.len == 0 or no_skiff) {
            waitUnlessChanged(now.generation, 3600);
            delay = 5;
            continue;
        }
        const result = watch(now.server.get(), now.generation) catch |err| blk: {
            log.warn("skiff watch did not run err={}", .{err});
            break :blk WatchResult{};
        };
        lock();
        if (shared.generation == now.generation) {
            shared.live = false;
            if (result.status == 127) shared.no_skiff = true;
        }
        unlock();
        repaintColumns();
        delay = if (result.lines > 0) 5 else @min(delay * 2, 300);
        waitUnlessChanged(now.generation, delay);
    }
}

const WatchResult = struct {
    lines: usize = 0,
    status: ?u8 = null,
};

fn watch(server: []const u8, generation: u32) !WatchResult {
    const alloc = std.heap.page_allocator;
    const io = global.io();
    const ssh = try sshExecutable(alloc);
    defer alloc.free(ssh);
    var child = try windows_ext.spawnChildHoldingInheritLock(io, .{
        .argv = &.{ ssh, "-T", "-o", "BatchMode=yes", "-o", "ClearAllForwardings=yes", "-o", "ServerAliveInterval=30", server, loginShell("skiff watch") },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    });
    lock();
    if (shared.generation == generation) shared.process = child.id else _ = sys.TerminateProcess(child.id.?, 1);
    unlock();
    var result: WatchResult = .{};
    read: {
        const stdout = child.stdout orelse break :read;
        const buffer = alloc.alloc(u8, 1 << 20) catch break :read;
        defer alloc.free(buffer);
        var reader = stdout.readerStreaming(io, buffer);
        while (reader.interface.takeDelimiter('\n') catch null) |line| {
            const parsed = std.json.parseFromSlice(Snapshot, alloc, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
                log.warn("skiff line not understood err={}", .{err});
                continue;
            };
            result.lines += 1;
            lock();
            if (shared.generation != generation) {
                unlock();
                parsed.deinit();
                break :read;
            }
            if (shared.parsed) |old| old.deinit();
            shared.parsed = parsed;
            shared.live = true;
            unlock();
            repaintColumns();
        }
    }
    lock();
    if (shared.process == child.id) shared.process = null;
    unlock();
    const term = child.wait(io) catch return result;
    switch (term) {
        .exited => |code| result.status = code,
        else => {},
    }
    return result;
}

/// `command` for the server, run by the user's login shell: a command over SSH gets neither an
/// interactive nor a login shell, so a PATH set in `~/.bash_profile` or after `~/.bashrc`'s
/// interactive check (where `~/.local/bin`, skiff's usual place, tends to be) would be missing.
fn loginShell(comptime command: []const u8) []const u8 {
    return "exec \"$SHELL\" -lc '" ++ command ++ "'";
}

/// Whether a session's name goes into the server's shell as it is (skiff's names do).
fn plainName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '@', ':', '+' => {},
        else => return false,
    };
    return true;
}

pub fn sshExecutable(alloc: std.mem.Allocator) ![]u8 {
    const fallback = "C:\\Windows\\System32\\OpenSSH\\ssh.exe";
    std.Io.Dir.accessAbsolute(global.io(), fallback, .{}) catch return try alloc.dupe(u8, "ssh.exe");
    return try alloc.dupe(u8, fallback);
}

/// A painted line: the server, a space's heading, a session (its index in the list), a
/// browser tab (its index in `browser.lockTabs`), or why there are no sessions yet.
const Line = union(enum) {
    server,
    heading: []const u8,
    session: usize,
    tab: usize,
    notice: []const u8,
};

/// The lines: the server; its sessions in the order skiff lists them, sessions without a space
/// first, then each space under its heading, in the order the spaces first appear (folded
/// spaces show only the heading); then the browser's tabs under "Browser". Call with the lock.
fn lines(tab_count: usize, out: []Line) usize {
    out[0] = .server;
    var count: usize = 1;
    if (shared.server.len == 0) return count;
    count += sessionLines(out[count..]);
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

fn sessionLines(out: []Line) usize {
    if (shared.no_skiff or out.len == 0) return 0;
    const snapshot = if (shared.parsed) |p| p.value else {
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

fn lineHeight(column: HWND, line: Line) i32 {
    return switch (line) {
        .heading => scaled(column, heading_height_96),
        .server, .session, .tab, .notice => scaled(column, row_height_96),
    };
}

extern "gdi32" fn CreateCompatibleBitmap(hdc: win32.HDC, cx: i32, cy: i32) callconv(.winapi) ?*anyopaque;
const SRCCOPY: u32 = 0x00CC0020;

/// Paints the column off screen and copies it at once, so a repaint does not flicker.
fn paint(column: HWND) void {
    var ps: PAINTSTRUCT = undefined;
    const screen = sys.BeginPaint(column, &ps) orelse return;
    defer _ = sys.EndPaint(column, &ps);
    var client: RECT = undefined;
    _ = sys.GetClientRect(column, &client);
    const width = @max(client.right, 1);
    const height = @max(client.bottom, 1);
    const hdc = sys.CreateCompatibleDC(screen) orelse return draw(column, screen, client);
    defer _ = sys.DeleteDC(hdc);
    const bitmap = CreateCompatibleBitmap(screen, width, height) orelse return draw(column, screen, client);
    defer _ = sys.DeleteObject(bitmap);
    const previous = sys.SelectObject(hdc, bitmap);
    defer _ = sys.SelectObject(hdc, previous);
    draw(column, hdc, client);
    _ = sys.BitBlt(screen, 0, 0, width, height, hdc, 0, 0, SRCCOPY);
}

fn draw(column: HWND, hdc: win32.HDC, client: RECT) void {
    gdi.fillSolidRect(hdc, client, background);
    _ = sys.SetBkMode(hdc, c.TRANSPARENT);

    lock();
    defer unlock();
    const pages = browser.lockTabs();
    defer browser.unlockTabs();
    const row = scaled(column, row_height_96);
    const pad = scaled(column, 10);
    const dot = scaled(column, 8);
    var buf: [256]Line = undefined;
    const count = lines(pages.len, &buf);
    var y: i32 = pad;
    const hovered = if (hover_column == column) hover_line else null;
    for (buf[0..count], 0..) |line, index| {
        const height = lineHeight(column, line);
        const hoverable = switch (line) {
            .server, .session, .tab => true,
            .heading, .notice => false,
        };
        if (hoverable and hovered == index) gdi.fillSolidRect(hdc, .{ .left = 0, .top = y, .right = client.right, .bottom = y + height }, hover_color);
        switch (line) {
            .server => {
                const server = shared.server.get();
                _ = sys.SetTextColor(hdc, if (server.len == 0) dim_color else text_color);
                var rect: RECT = .{ .left = pad, .top = y, .right = client.right - pad, .bottom = y + height };
                drawText(hdc, if (server.len == 0) "Connect to a server…" else server, &rect);
            },
            .heading => |space| {
                _ = sys.SetTextColor(hdc, dim_color);
                var rect: RECT = .{ .left = pad, .top = y + scaled(column, 6), .right = client.right - pad, .bottom = y + height };
                drawText(hdc, space, &rect);
            },
            .notice => |text| {
                _ = sys.SetTextColor(hdc, dim_color);
                var rect: RECT = .{ .left = pad, .top = y, .right = client.right - pad, .bottom = y + height };
                drawText(hdc, text, &rect);
            },
            .tab => |at| {
                const page = pages[at];
                _ = sys.SetTextColor(hdc, text_color);
                var rect: RECT = .{ .left = pad + dot + scaled(column, 8), .top = y, .right = client.right - pad, .bottom = y + height };
                drawText(hdc, if (page.title.len > 0) page.title else page.url, &rect);
            },
            .session => |at| {
                const session = shared.parsed.?.value.sessions[at];
                if (stateColor(session.state)) |color| {
                    const top = y + @divTrunc(height - dot, 2);
                    gdi.drawStatusBadge(hdc, .{ .left = pad, .top = top, .right = pad + dot, .bottom = top + dot }, .disc, color, background, 1, false);
                }
                _ = sys.SetTextColor(hdc, text_color);
                var rect: RECT = .{ .left = pad + dot + scaled(column, 8), .top = y, .right = client.right - pad, .bottom = y + height };
                drawText(hdc, session.title orelse session.name, &rect);
            },
        }
        y += height;
        if (y > client.bottom) break;
    }
    if (shared.server.len > 0 and !shared.no_skiff and !shared.live and shared.parsed != null) {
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

/// The line under the mouse in the column it is over (null: none), from WM_MOUSEMOVE.
var hover_column: ?HWND = null;
var hover_line: ?usize = null;

/// Follows the mouse over `column`: repaints only when the line under it changes.
fn hover(column: HWND, y: ?i32) void {
    const line: ?usize = if (y) |at| blk: {
        lock();
        defer unlock();
        const pages = browser.lockTabs();
        defer browser.unlockTabs();
        break :blk lineAt(column, at, pages.len);
    } else null;
    if (hover_column == column and hover_line == line) return;
    const old = hover_column;
    hover_column = if (line != null) column else null;
    hover_line = line;
    if (old) |o| if (o != column) {
        _ = sys.InvalidateRect(o, null, 0);
    };
    _ = sys.InvalidateRect(column, null, 0);
}

/// Which painted line is at `y` in `column`, and where it starts; call with the lock and the
/// tabs held.
fn lineAt(column: HWND, y: i32, tab_count: usize) ?usize {
    var buf: [256]Line = undefined;
    const count = lines(tab_count, &buf);
    var top: i32 = scaled(column, 10);
    for (buf[0..count], 0..) |line, index| {
        const height = lineHeight(column, line);
        if (y >= top and y < top + height) return index;
        top += height;
    }
    return null;
}

const OpenTab = struct { id: [64]u8, id_len: usize, title: [256]u8, title_len: usize };

/// What a click asks for, decided under the locks and done without them: a menu or a new
/// window runs messages, whose painting takes the locks.
const Action = union(enum) {
    none,
    choose_server,
    open_session,
    open_tab: OpenTab,
};

fn click(column: HWND, y: i32) void {
    switch (decide(column, y)) {
        .none => {},
        .choose_server => pickServer(column),
        .open_session => {
            const parent = sys.GetParent(column) orelse return;
            _ = sys.PostMessageW(parent, c.WM_TERMARCHY_SKIFF_OPEN, 0, 0);
        },
        .open_tab => |tab| browser.open(.{ .id = tab.id[0..tab.id_len], .title = tab.title[0..tab.title_len] }),
    }
}

fn decide(column: HWND, y: i32) Action {
    lock();
    defer unlock();
    const pages = browser.lockTabs();
    defer browser.unlockTabs();
    const index = lineAt(column, y, pages.len) orelse return .none;
    var buf: [256]Line = undefined;
    const count = lines(pages.len, &buf);
    if (index >= count) return .none;
    switch (buf[index]) {
        .server => return .choose_server,
        .heading, .notice => return .none,
        .tab => |at| {
            const page = pages[at];
            var tab: OpenTab = undefined;
            const title = if (page.title.len > 0) page.title else page.url;
            if (page.id.len > tab.id.len) return .none;
            tab.id_len = page.id.len;
            tab.title_len = @min(title.len, tab.title.len);
            @memcpy(tab.id[0..tab.id_len], page.id);
            @memcpy(tab.title[0..tab.title_len], title[0..tab.title_len]);
            return .{ .open_tab = tab };
        },
        .session => |at| {
            const name = shared.parsed.?.value.sessions[at].name;
            if (name.len > shared.pending_open.len) return .none;
            @memcpy(shared.pending_open[0..name.len], name);
            shared.pending_len = name.len;
            return .open_session;
        },
    }
}

/// The menu of the SSH config's hosts, under the server's line; the chosen one connects.
fn pickServer(column: HWND) void {
    const alloc = std.heap.page_allocator;
    const hosts: []windows_ssh_hosts.Host = windows_ssh_hosts.load(alloc) catch &.{};
    defer windows_ssh_hosts.deinitHosts(alloc, hosts);
    const menu = sys.CreatePopupMenu() orelse return;
    defer _ = sys.DestroyMenu(menu);
    const current = currentServer();
    const disconnect_id: usize = 0xffff;
    for (hosts, 0..) |host, index| {
        var wide: [257:0]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], host.alias) catch continue;
        wide[len] = 0;
        const checked: u32 = if (std.mem.eql(u8, host.alias, current.server.get())) c.MF_CHECKED else 0;
        _ = sys.AppendMenuW(menu, c.MF_STRING | checked, index + 1, &wide);
    }
    if (hosts.len == 0) _ = sys.AppendMenuW(menu, c.MF_STRING | c.MF_GRAYED, 0, std.unicode.utf8ToUtf16LeStringLiteral("No hosts in .ssh\\config"));
    _ = sys.AppendMenuW(menu, c.MF_SEPARATOR, 0, null);
    const disconnect_flags: u32 = if (current.server.len == 0) c.MF_GRAYED else 0;
    _ = sys.AppendMenuW(menu, c.MF_STRING | disconnect_flags, disconnect_id, std.unicode.utf8ToUtf16LeStringLiteral("Disconnect"));

    // Under the server's line, the first one.
    var point: win32.POINT = .{ .x = scaled(column, 10), .y = scaled(column, 10) + scaled(column, row_height_96) };
    _ = sys.ClientToScreen(column, &point);
    const chosen: usize = @intCast(sys.TrackPopupMenu(menu, c.TPM_LEFTALIGN | c.TPM_TOPALIGN | c.TPM_RETURNCMD, point.x, point.y, 0, column, null));
    if (chosen == 0) return;
    if (chosen == disconnect_id) return chooseServer("");
    if (chosen <= hosts.len) chooseServer(hosts[chosen - 1].alias);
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
            // Told when the mouse leaves, to drop the highlight.
            var track: sys.TRACKMOUSEEVENT = .{ .cbSize = @sizeOf(sys.TRACKMOUSEEVENT), .dwFlags = c.TME_LEAVE, .hwndTrack = hwnd, .dwHoverTime = 0 };
            _ = sys.TrackMouseEvent(&track);
            hover(hwnd, y);
            return 0;
        },
        c.WM_MOUSELEAVE => {
            hover(hwnd, null);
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

/// Opens, in a new tab of `host`, the session its column was clicked on: `ssh -t <server> skiff
/// open <name>` (through the login shell, `loginShell`), as an SSH profile (no shell
/// integration, home as its directory).
pub fn openPending(host: *Host) void {
    var name_buf: [128]u8 = undefined;
    lock();
    const len = shared.pending_len;
    @memcpy(name_buf[0..len], shared.pending_open[0..len]);
    shared.pending_len = 0;
    const current = shared.server;
    unlock();
    if (len == 0 or current.len == 0) return;
    const name = name_buf[0..len];
    if (!plainName(name)) {
        log.warn("skiff session name not opened: it would need quoting", .{});
        return;
    }

    const alloc = std.heap.page_allocator;
    const ssh = sshExecutable(alloc) catch return;
    defer alloc.free(ssh);
    const ssh_z = alloc.dupeSentinel(u8, ssh, 0) catch return;
    defer alloc.free(ssh_z);
    const server_z = alloc.dupeSentinel(u8, current.get(), 0) catch return;
    defer alloc.free(server_z);
    const command = std.fmt.allocPrintSentinel(alloc, "exec \"$SHELL\" -lc 'skiff open {s}'", .{name}, 0) catch return;
    defer alloc.free(command);
    const key = std.fmt.allocPrint(alloc, "skiff:{s}", .{name}) catch return;
    defer alloc.free(key);
    const argv = [_][:0]const u8{ ssh_z, "-t", "-o", "ClearAllForwardings=yes", server_z, command };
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
