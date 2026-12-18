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
//!
//! Logo abaixo do servidor, a linha "Ecrã do PC": um clique mostra o ambiente de trabalho do
//! servidor por RDP, numa janela própria (`rdp.zig`).

const std = @import("std");
const builtin = @import("builtin");
const browser = @import("browser.zig");
const rdp = @import("rdp.zig");
const sshconn = @import("sshconn.zig");
const attach = @import("attach.zig");
const win32 = @import("../win32.zig");
const c = @import("consts.zig");
const gdi = @import("gdi.zig");
const global = @import("../../global.zig");
const sys = @import("sys.zig");
const thread_role = @import("../../sync/thread_role.zig");
const windows_ext = @import("../../os/windows_ext.zig");
const windows_shell = @import("../../config/windows_shell.zig");
const windows_ssh_hosts = @import("../../config/windows_ssh_hosts.zig");
const font_embedded = @import("../../font/embedded.zig");

const Host = win32.Host;
const HWND = win32.HWND;
const LPARAM = win32.LPARAM;
const LRESULT = win32.LRESULT;
const PAINTSTRUCT = win32.PAINTSTRUCT;
const RECT = win32.RECT;
const WNDCLASSEXW = win32.WNDCLASSEXW;
const WPARAM = win32.WPARAM;

const log = std.log.scoped(.termarchy_skiff);

/// The file in the app's data folder that keeps the chosen server.
const server_file = "termarchy-server";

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
    /// The one SSH connection to the server (`sshconn.zig`), and its `skiff watch` channel, to
    /// end when the server changes.
    connection: ?*sshconn.Connection = null,
    watch_stream: ?*sshconn.Stream = null,
    columns: [16]?HWND = @splat(null),
    started: bool = false,
    /// The session clicked last, waiting for its window to open it (`openPending`), told by
    /// `c.WM_TERMARCHY_SKIFF_OPEN`.
    pending_open: [128]u8 = undefined,
    pending_len: usize = 0,
    /// For a new session: its title, given to skiff before it opens.
    pending_title: [256]u8 = undefined,
    pending_title_len: usize = 0,
    pending_new: bool = false,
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
    const old_connection = shared.connection;
    shared.connection = null;
    if (shared.watch_stream) |stream| stream.close();
    unlock();
    if (old_connection) |connection| connection.stop();
    browser.serverChanged();
    rdp.serverChanged();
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

/// The server's connection for `generation`, made if there is none: `ssh -G` for what libssh
/// does not read (the security key provider, the browser's forwards), then the connection,
/// which the browser's forwards share. Null when the server changed meanwhile.
fn connectionFor(now: Current) ?*sshconn.Connection {
    lock();
    const existing = shared.connection;
    unlock();
    if (existing) |connection| return connection;
    const alloc = std.heap.page_allocator;
    const resolved = browser.resolve(alloc, now.server.get());
    const connection = sshconn.Connection.start(alloc, global.io(), now.server.get(), resolved.providerPath()) catch |err| {
        log.warn("ssh connection did not start err={}", .{err});
        return null;
    };
    lock();
    if (shared.generation != now.generation) {
        unlock();
        connection.stop();
        return null;
    }
    shared.connection = connection;
    unlock();
    browser.connected(connection, &resolved);
    repaintColumns();
    return connection;
}

/// The connection now, for a command or a tab; null without a server.
pub fn currentConnection() ?*sshconn.Connection {
    lock();
    defer unlock();
    return shared.connection;
}

/// Runs `skiff watch` on the server for as long as the app runs, on the server's one
/// connection. After a watch that brought nothing, the next waits twice as long, up to
/// 5 minutes; a server without skiff is not asked again until it changes.
fn workerMain() void {
    const role_scope = thread_role.enter(.{ .worker = "skiff" });
    defer role_scope.exit();
    var delay: u32 = 5;
    while (true) {
        const now = currentServer();
        lock();
        const no_skiff = shared.no_skiff;
        unlock();
        if (now.server.len == 0) {
            waitUnlessChanged(now.generation, 3600);
            delay = 5;
            continue;
        }
        const connection = connectionFor(now) orelse {
            waitUnlessChanged(now.generation, 5);
            continue;
        };
        if (no_skiff) {
            waitUnlessChanged(now.generation, 3600);
            delay = 5;
            continue;
        }
        const result = watch(connection, now.generation);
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
    status: ?u32 = null,
};

fn watch(connection: *sshconn.Connection, generation: u32) WatchResult {
    const alloc = std.heap.page_allocator;
    var result: WatchResult = .{};
    const command = remoteCommand(alloc, "exec skiff watch") catch return result;
    defer alloc.free(command);
    const stream = connection.open(.{ .exec = .{ .command = command } }) catch return result;
    defer stream.release();
    lock();
    if (shared.generation == generation) shared.watch_stream = stream else stream.close();
    unlock();
    defer {
        lock();
        if (shared.watch_stream == stream) shared.watch_stream = null;
        unlock();
    }
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(alloc);
    var buf: [64 * 1024]u8 = undefined;
    read: while (true) {
        const n = stream.read(&buf);
        if (n == 0) break;
        var rest = buf[0..n];
        while (std.mem.indexOfScalar(u8, rest, '\n')) |end| {
            line.appendSlice(alloc, rest[0..end]) catch break :read;
            rest = rest[end + 1 ..];
            defer line.clearRetainingCapacity();
            const parsed = std.json.parseFromSlice(Snapshot, alloc, line.items, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| {
                log.warn("skiff line not understood err={}", .{err});
                continue;
            };
            result.lines += 1;
            lock();
            if (shared.generation != generation) {
                unlock();
                parsed.deinit();
                stream.close();
                break :read;
            }
            if (shared.parsed) |old| old.deinit();
            shared.parsed = parsed;
            shared.live = true;
            unlock();
            repaintColumns();
        }
        if (line.items.len + rest.len > 4 << 20) break;
        line.appendSlice(alloc, rest) catch break;
    }
    // The stream ended (`read` gave 0): its exit status says whether skiff was there.
    result.status = stream.exitStatus();
    return result;
}

/// The server's command running `script` in the user's login shell. A command over SSH gets
/// neither an interactive nor a login shell, so a PATH set in `~/.bash_profile` or after
/// `~/.bashrc`'s interactive check (where `~/.local/bin`, skiff's usual place, tends to be)
/// would be missing. The script goes in base64, so no quoting of its own survives two shells.
pub fn remoteCommand(alloc: std.mem.Allocator, script: []const u8) ![:0]u8 {
    const encoder = std.base64.standard.Encoder;
    const encoded = try alloc.alloc(u8, encoder.calcSize(script.len));
    defer alloc.free(encoded);
    _ = encoder.encode(encoded, script);
    return try std.fmt.allocPrintSentinel(alloc, "exec \"$SHELL\" -lc \"$(echo {s} | base64 -d)\"", .{encoded}, 0);
}

/// `text` as one word for a POSIX shell.
fn shellQuote(alloc: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.append(alloc, '\'');
    for (text) |byte| {
        if (byte == '\'') try out.appendSlice(alloc, "'\\''") else try out.append(alloc, byte);
    }
    try out.append(alloc, '\'');
    return try out.toOwnedSlice(alloc);
}

/// Runs `script` on the server, on the connection, without waiting (a fold, for example: the
/// list that `skiff watch` sends next shows it).
fn runRemote(script: []const u8) void {
    const connection = currentConnection() orelse return;
    const alloc = std.heap.page_allocator;
    const command = remoteCommand(alloc, script) catch return;
    defer alloc.free(command);
    const stream = connection.open(.{ .exec = .{ .command = command } }) catch return;
    stream.release();
}

pub fn sshExecutable(alloc: std.mem.Allocator) ![]u8 {
    const fallback = "C:\\Windows\\System32\\OpenSSH\\ssh.exe";
    std.Io.Dir.accessAbsolute(global.io(), fallback, .{}) catch return try alloc.dupe(u8, "ssh.exe");
    return try alloc.dupe(u8, fallback);
}

/// A skiff session name for `title`, as the Android Termarchy makes them (`skiffSessionId`):
/// accents dropped, anything but letters, digits, `.`, `_` and `-` a `-`, and `-2`, `-3`… when
/// taken.
fn sessionName(title: []const u8, taken: []const Session, out: []u8) []const u8 {
    var len: usize = 0;
    var dash = false;
    var it = std.unicode.Utf8View.initUnchecked(title).iterator();
    while (it.nextCodepoint()) |cp| {
        const plain: ?u8 = switch (cp) {
            'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => @intCast(cp),
            0xC0...0xC5 => 'A',
            0xE0...0xE5 => 'a',
            0xC7 => 'C',
            0xE7 => 'c',
            0xC8...0xCB => 'E',
            0xE8...0xEB => 'e',
            0xCC...0xCF => 'I',
            0xEC...0xEF => 'i',
            0xD1 => 'N',
            0xF1 => 'n',
            0xD2...0xD6 => 'O',
            0xF2...0xF6 => 'o',
            0xD9...0xDC => 'U',
            0xF9...0xFC => 'u',
            else => null,
        };
        if (len + 1 >= out.len - 4) break;
        if (plain) |byte| {
            out[len] = byte;
            len += 1;
            dash = false;
        } else if (!dash and len > 0) {
            out[len] = '-';
            len += 1;
            dash = true;
        }
    }
    while (len > 0 and (out[len - 1] == '-' or out[len - 1] == '.')) len -= 1;
    var start: usize = 0;
    while (start < len and (out[start] == '-' or out[start] == '.')) start += 1;
    if (start == len) {
        @memcpy(out[0.."session".len], "session");
        start = 0;
        len = "session".len;
    }
    const base_len = len - start;
    std.mem.copyForwards(u8, out[0..base_len], out[start..len]);
    var suffix: usize = 1;
    var name = out[0..base_len];
    while (true) : (suffix += 1) {
        var used = false;
        for (taken) |session| {
            if (std.mem.eql(u8, session.name, name)) used = true;
        }
        if (!used) return name;
        name = std.fmt.bufPrint(out[base_len..], "-{d}", .{suffix + 1}) catch return out[0..base_len];
        name = out[0 .. base_len + name.len];
    }
}

// ---------------------------------------------------------------------------------------------
// The column, drawn as the Android Termarchy's sessions sidebar: JetBrains Mono, herdr's colors
// (Catppuccin Mocha), a state mark before each session, the spaces' headings folding with a
// click, the browser's tabs among them, then "New session" and "Settings".

/// The lines, painted top to bottom.
const Line = union(enum) {
    server,
    /// "Ecrã do PC" (`rdp.zig`).
    desktop,
    heading: usize, // the first session of the space, for its name
    session: usize,
    tab: usize,
    notice: []const u8,
    gap,
    new_session,
    settings,
};

/// The lines: the server; its sessions in the order skiff lists them, sessions without a space
/// first, then each space under its heading, in the order the spaces first appear (folded
/// spaces show only the heading); the browser's tabs; "New session" a little apart, and
/// "Settings". Call with the lock.
fn lines(tab_count: usize, out: []Line) usize {
    var count: usize = 0;
    out[count] = .server;
    count += 1;
    if (shared.server.len == 0) return count;
    out[count] = .desktop;
    count += 1;
    count += sessionLines(out[count..]);
    for (0..tab_count) |index| {
        if (count + 3 >= out.len) break;
        out[count] = .{ .tab = index };
        count += 1;
    }
    out[count] = .gap;
    count += 1;
    if (!shared.no_skiff and shared.parsed != null) {
        out[count] = .new_session;
        count += 1;
    }
    out[count] = .settings;
    count += 1;
    return count;
}

fn sessionLines(out: []Line) usize {
    if (shared.no_skiff or out.len < 8) return 0;
    const snapshot = if (shared.parsed) |p| p.value else {
        out[0] = .{ .notice = connectionNotice() };
        return 1;
    };
    const room = out.len - 4;
    var count: usize = 0;
    for (snapshot.sessions, 0..) |session, index| {
        if (session.space != null) continue;
        if (count == room) return count;
        out[count] = .{ .session = index };
        count += 1;
    }
    var seen: [64][]const u8 = undefined;
    var seen_len: usize = 0;
    for (snapshot.sessions, 0..) |first, first_index| {
        const space = first.space orelse continue;
        var known = false;
        for (seen[0..seen_len]) |s| {
            if (std.mem.eql(u8, s, space)) known = true;
        }
        if (known or seen_len == seen.len) continue;
        seen[seen_len] = space;
        seen_len += 1;
        if (count == room) return count;
        out[count] = .{ .heading = first_index };
        count += 1;
        if (folded(snapshot, space)) continue;
        for (snapshot.sessions, 0..) |session, index| {
            const own = session.space orelse continue;
            if (!std.mem.eql(u8, own, space)) continue;
            if (count == room) return count;
            out[count] = .{ .session = index };
            count += 1;
        }
    }
    return count;
}

/// Why there is no list yet: the connection's failure, as libssh tells it, or that it is coming.
/// Call with the lock.
var notice_buf: [256]u8 = undefined;
fn connectionNotice() []const u8 {
    const connection = shared.connection orelse return "Connecting…";
    const now = connection.status(&notice_buf);
    return switch (now.state) {
        .failed => if (now.problem.len > 0) now.problem else "Could not connect.",
        .connecting => "Connecting…",
        .ready => "Connecting to skiff…",
    };
}

fn folded(snapshot: Snapshot, space: []const u8) bool {
    for (snapshot.collapsed) |name| {
        if (std.mem.eql(u8, name, space)) return true;
    }
    return false;
}

/// The column's width, a line's height and the paddings at 96 dpi, as the Android sidebar's
/// dp: a line is 12 + 18 (the mark) + 6 + the text + 12 wide and 6 + text + 6 high.
const column_width_96 = 220;
const line_height_96 = 30;
const heading_height_96 = 30;
const gap_height_96 = 8;
const top_pad_96 = 4;
const start_pad_96 = 12;
const mark_width_96 = 18;
const mark_gap_96 = 6;
const end_pad_96 = 12;

/// herdr's Catppuccin Mocha, as COLORREF.
const panel_color: u32 = rgb(0x18, 0x18, 0x25);
const focused_row_color: u32 = rgb(0x31, 0x32, 0x44);
const text_color: u32 = rgb(0xcd, 0xd6, 0xf4);
const unknown_color: u32 = rgb(0x6c, 0x70, 0x86);
const working_color: u32 = rgb(0xf9, 0xe2, 0xaf);
const blocked_color: u32 = rgb(0xf3, 0x8b, 0xa8);
const done_color: u32 = rgb(0x94, 0xe2, 0xd5);

fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

const working_frames = [_][]const u8{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// A session's mark and its color, from skiff's state: working spins, asking is a dot, ready a
/// check; idle has none.
fn stateMark(state: []const u8) ?struct { text: []const u8, color: u32 } {
    if (std.mem.eql(u8, state, "working")) {
        const frame: usize = @intCast((sys.GetTickCount64() / 100) % working_frames.len);
        return .{ .text = working_frames[frame], .color = working_color };
    }
    if (std.mem.eql(u8, state, "asking")) return .{ .text = "●", .color = blocked_color };
    if (std.mem.eql(u8, state, "ready")) return .{ .text = "✓", .color = done_color };
    return null;
}

fn lineHeight(column: HWND, line: Line) i32 {
    return switch (line) {
        .heading => scaled(column, heading_height_96),
        .gap => scaled(column, gap_height_96),
        .server, .desktop, .session, .tab, .notice, .new_session, .settings => scaled(column, line_height_96),
    };
}

fn hoverable(line: Line) bool {
    return switch (line) {
        .server, .desktop, .session, .tab, .new_session, .settings, .heading => true,
        .notice, .gap => false,
    };
}

/// The fonts at a dpi: the text's (JetBrains Mono, embedded in the app, 14 px and 11 px for
/// the headings), the marks' (Segoe UI Symbol: braille, the check, the dot, the triangles) and
/// the icons' (Segoe MDL2 Assets: the globe, the gear).
const Fonts = struct {
    dpi: u32 = 0,
    text: ?*anyopaque = null,
    heading: ?*anyopaque = null,
    mark: ?*anyopaque = null,
    icon: ?*anyopaque = null,
};

var fonts: Fonts = .{};
var font_registered = false;

fn fontsFor(column: HWND) *const Fonts {
    const dpi = sys.GetDpiForWindow(column);
    if (fonts.dpi == dpi and fonts.text != null) return &fonts;
    if (!font_registered) {
        font_registered = true;
        var count: u32 = 0;
        _ = sys.AddFontMemResourceEx(@constCast(font_embedded.regular.ptr), @intCast(font_embedded.regular.len), null, &count);
    }
    for ([_]?*anyopaque{ fonts.text, fonts.heading, fonts.mark, fonts.icon }) |old| {
        if (old) |font| _ = sys.DeleteObject(font);
    }
    fonts = .{
        .dpi = dpi,
        .text = makeFont(column, 14, std.unicode.utf8ToUtf16LeStringLiteral("JetBrains Mono")),
        .heading = makeFont(column, 11, std.unicode.utf8ToUtf16LeStringLiteral("JetBrains Mono")),
        .mark = makeFont(column, 15, std.unicode.utf8ToUtf16LeStringLiteral("Segoe UI Symbol")),
        .icon = makeFont(column, 13, std.unicode.utf8ToUtf16LeStringLiteral("Segoe MDL2 Assets")),
    };
    return &fonts;
}

fn makeFont(column: HWND, px_96: i32, face: [*:0]const u16) ?*anyopaque {
    return sys.CreateFontW(-scaled(column, px_96), 0, 0, 0, c.FW_NORMAL, 0, 0, 0, c.DEFAULT_CHARSET, 0, 0, c.CLEARTYPE_QUALITY, 0, face);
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

const spinner_timer: usize = 0x7e51;

fn draw(column: HWND, hdc: win32.HDC, client: RECT) void {
    gdi.fillSolidRect(hdc, client, panel_color);
    _ = sys.SetBkMode(hdc, c.TRANSPARENT);
    const f = fontsFor(column);
    const previous_font = sys.SelectObject(hdc, f.text);
    defer _ = sys.SelectObject(hdc, previous_font);

    lock();
    defer unlock();
    const pages = browser.lockTabs();
    defer browser.unlockTabs();
    var buf: [256]Line = undefined;
    const count = lines(pages.len, &buf);
    const start = scaled(column, start_pad_96);
    const mark_width = scaled(column, mark_width_96);
    const text_left = start + mark_width + scaled(column, mark_gap_96);
    const text_right = client.right - scaled(column, end_pad_96);
    const hovered = if (hover_column == column) hover_line else null;
    var spinning = false;
    var y: i32 = scaled(column, top_pad_96);
    for (buf[0..count], 0..) |line, index| {
        const height = lineHeight(column, line);
        const row: RECT = .{ .left = 0, .top = y, .right = client.right, .bottom = y + height };
        if (hoverable(line) and hovered == index) gdi.fillSolidRect(hdc, row, focused_row_color);
        var mark_rect: RECT = .{ .left = start, .top = y, .right = start + mark_width, .bottom = y + height };
        var text_rect: RECT = .{ .left = text_left, .top = y, .right = text_right, .bottom = y + height };
        switch (line) {
            .server => {
                const server = shared.server.get();
                drawIn(hdc, f.icon, "\u{E774}", &mark_rect, unknown_color, true);
                if (server.len == 0) drawIn(hdc, f.text, "Connect to a server…", &text_rect, unknown_color, false) else drawIn(hdc, f.text, server, &text_rect, text_color, false);
            },
            .desktop => {
                // O monitor do Segoe MDL2 Assets.
                drawIn(hdc, f.icon, "\u{E7F4}", &mark_rect, unknown_color, true);
                drawIn(hdc, f.text, rdp.label, &text_rect, text_color, false);
            },
            .heading => |at| {
                const snapshot = shared.parsed.?.value;
                const space = snapshot.sessions[at].space.?;
                // As the Android heading: 16 from the edge, 12 above and 4 below, 11 px.
                var arrow: RECT = .{ .left = scaled(column, 16), .top = y + scaled(column, 12), .right = scaled(column, 16) + scaled(column, 12), .bottom = row.bottom - scaled(column, 4) };
                drawIn(hdc, f.mark, if (folded(snapshot, space)) "▸" else "▾", &arrow, unknown_color, false);
                var name: RECT = .{ .left = arrow.right + scaled(column, 4), .top = arrow.top, .right = text_right, .bottom = arrow.bottom };
                drawIn(hdc, f.heading, space, &name, unknown_color, false);
            },
            .session => |at| {
                const session = shared.parsed.?.value.sessions[at];
                if (stateMark(session.state)) |mark| {
                    drawIn(hdc, f.mark, mark.text, &mark_rect, mark.color, true);
                    if (std.mem.eql(u8, session.state, "working")) spinning = true;
                }
                drawIn(hdc, f.text, session.title orelse session.name, &text_rect, text_color, false);
            },
            .tab => |at| {
                const page = pages[at];
                drawIn(hdc, f.icon, "\u{E774}", &mark_rect, unknown_color, true);
                drawIn(hdc, f.text, if (page.title.len > 0) page.title else page.url, &text_rect, text_color, false);
            },
            .notice => |text| drawIn(hdc, f.text, text, &text_rect, unknown_color, false),
            .gap => {},
            .new_session => {
                drawIn(hdc, f.text, "+", &mark_rect, unknown_color, true);
                if (new_edit == null or new_edit_column != column) drawIn(hdc, f.text, "New session", &text_rect, unknown_color, false);
            },
            .settings => {
                drawIn(hdc, f.icon, "\u{E713}", &mark_rect, unknown_color, true);
                drawIn(hdc, f.text, "Settings", &text_rect, unknown_color, false);
            },
        }
        y += height;
        if (y > client.bottom) break;
    }
    if (shared.server.len > 0 and !shared.no_skiff and !shared.live and shared.parsed != null) {
        const row = scaled(column, line_height_96);
        var rect: RECT = .{ .left = start, .top = client.bottom - row, .right = text_right, .bottom = client.bottom };
        drawIn(hdc, f.text, "skiff: reconnecting…", &rect, unknown_color, false);
    }
    // The working spinner turns every 100 ms while a session works.
    if (spinning) _ = sys.SetTimer(column, spinner_timer, 100, null) else _ = sys.KillTimer(column, spinner_timer);
}

/// `text` in `rect` with `font`, vertically centred, cut with "…" when too long.
fn drawIn(hdc: win32.HDC, font: ?*anyopaque, text: []const u8, rect: *RECT, color: u32, centred: bool) void {
    _ = sys.SelectObject(hdc, font);
    _ = sys.SetTextColor(hdc, color);
    var wide: [512:0]u16 = undefined;
    const len = std.unicode.utf8ToUtf16Le(wide[0 .. wide.len - 1], text) catch return;
    wide[len] = 0;
    const align_flag: u32 = if (centred) c.DT_CENTER else 0;
    gdi.drawTextWz(hdc, wide[0..len :0], rect, c.DT_SINGLELINE | c.DT_VCENTER | c.DT_END_ELLIPSIS | c.DT_NOPREFIX | align_flag);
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

/// Which painted line is at `y` in `column`; call with the lock and the tabs held.
fn lineAt(column: HWND, y: i32, tab_count: usize) ?usize {
    var buf: [256]Line = undefined;
    const count = lines(tab_count, &buf);
    var top: i32 = scaled(column, top_pad_96);
    for (buf[0..count], 0..) |line, index| {
        const height = lineHeight(column, line);
        if (y >= top and y < top + height) return index;
        top += height;
    }
    return null;
}

/// Where line `index` starts in `column`; call with the lock and the tabs held.
fn lineTop(column: HWND, index: usize, tab_count: usize) i32 {
    var buf: [256]Line = undefined;
    const count = lines(tab_count, &buf);
    var top: i32 = scaled(column, top_pad_96);
    for (buf[0..@min(index, count)]) |line| top += lineHeight(column, line);
    return top;
}

const OpenTab = struct { id: [64]u8, id_len: usize, title: [256]u8, title_len: usize };
const Fold = struct { script: [300]u8, len: usize };

/// What a click asks for, decided under the locks and done without them: a menu, a new window
/// or an edit field runs messages, whose painting takes the locks.
const Action = union(enum) {
    none,
    choose_server,
    desktop,
    open_session,
    open_tab: OpenTab,
    fold: Fold,
    new_session: i32,
    settings,
};

fn click(column: HWND, y: i32) void {
    switch (decide(column, y)) {
        .none => {},
        .choose_server => pickServer(column),
        .desktop => {
            // A janela da coluna abre-o (ou traz para a frente o que já está aberto): é ela que
            // sabe a configuração (`rdp.open`).
            const parent = sys.GetParent(column) orelse return;
            _ = sys.PostMessageW(parent, c.WM_TERMARCHY_DESKTOP, 0, 0);
        },
        .open_session => {
            const parent = sys.GetParent(column) orelse return;
            _ = sys.PostMessageW(parent, c.WM_TERMARCHY_SKIFF_OPEN, 0, 0);
        },
        .open_tab => |tab| browser.open(.{ .id = tab.id[0..tab.id_len], .title = tab.title[0..tab.title_len] }),
        .fold => |fold| runRemote(fold.script[0..fold.len]),
        .new_session => |top| startNewSession(column, top),
        .settings => {
            const parent = sys.GetParent(column) orelse return;
            _ = sys.PostMessageW(parent, c.WM_TERMARCHY_SETTINGS, 0, 0);
        },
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
        .desktop => return .desktop,
        .notice, .gap => return .none,
        .settings => return .settings,
        .new_session => return .{ .new_session = lineTop(column, index, pages.len) },
        .heading => |at| {
            const snapshot = shared.parsed.?.value;
            const space = snapshot.sessions[at].space.?;
            const alloc = std.heap.page_allocator;
            const quoted = shellQuote(alloc, space) catch return .none;
            defer alloc.free(quoted);
            var fold: Fold = undefined;
            const script = std.fmt.bufPrint(&fold.script, "skiff {s} {s}", .{ if (folded(snapshot, space)) "expand" else "collapse", quoted }) catch return .none;
            fold.len = script.len;
            return .{ .fold = fold };
        },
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
            shared.pending_title_len = 0;
            shared.pending_new = false;
            return .open_session;
        },
    }
}

// ---------------------------------------------------------------------------------------------
// "New session": its title is typed in the line itself; Enter opens it, Esc or a click
// elsewhere gives up.

var new_edit: ?HWND = null;
var new_edit_column: ?HWND = null;
var new_edit_proc: isize = 0;
var edit_brush: ?*anyopaque = null;

fn startNewSession(column: HWND, top: i32) void {
    endNewSession();
    var client: RECT = undefined;
    _ = sys.GetClientRect(column, &client);
    const left = scaled(column, start_pad_96 + mark_width_96 + mark_gap_96);
    const height = scaled(column, line_height_96);
    const pad = scaled(column, 5);
    const edit = sys.CreateWindowExW(0, std.unicode.utf8ToUtf16LeStringLiteral("EDIT"), std.unicode.utf8ToUtf16LeStringLiteral(""), c.WS_CHILD | c.WS_VISIBLE | c.ES_AUTOHSCROLL, left, top + pad, client.right - left - scaled(column, end_pad_96), height - 2 * pad, column, null, sys.GetModuleHandleW(null), null) orelse return;
    _ = sys.SendMessageW(edit, c.WM_SETFONT, @intFromPtr(fontsFor(column).text), 1);
    new_edit_proc = sys.SetWindowLongPtrW(edit, c.GWLP_WNDPROC, @bitCast(@intFromPtr(&newEditProc)));
    new_edit = edit;
    new_edit_column = column;
    _ = sys.InvalidateRect(column, null, 0);
    _ = sys.SetFocus(edit);
}

fn endNewSession() void {
    const edit = new_edit orelse return;
    const column = new_edit_column;
    new_edit = null;
    new_edit_column = null;
    _ = sys.DestroyWindow(edit);
    if (column) |col| _ = sys.InvalidateRect(col, null, 0);
}

fn newEditProc(hwnd: HWND, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT {
    switch (msg) {
        c.WM_KEYDOWN => {
            if (wParam == c.VK_RETURN) {
                var wide: [256]u16 = undefined;
                const len: usize = @intCast(@max(sys.GetWindowTextW(hwnd, &wide, wide.len), 0));
                var title_buf: [768]u8 = undefined;
                const title_len = std.unicode.utf16LeToUtf8(&title_buf, wide[0..len]) catch 0;
                const column = new_edit_column;
                endNewSession();
                if (column) |col| newSession(col, std.mem.trim(u8, title_buf[0..title_len], " \t"));
                return 0;
            }
            if (wParam == c.VK_ESCAPE) {
                endNewSession();
                return 0;
            }
        },
        // Enter and Esc as characters would beep.
        c.WM_CHAR => if (wParam == '\r' or wParam == 0x1b) return 0,
        c.WM_KILLFOCUS => {
            if (new_edit_column) |col| _ = sys.PostMessageW(col, c.WM_TERMARCHY_SKIFF_EDIT_END, 0, 0);
        },
        else => {},
    }
    return sys.CallWindowProcW(@ptrFromInt(@as(usize, @bitCast(new_edit_proc))), hwnd, msg, wParam, lParam);
}

/// Opens a new session called `title` in a new tab of the column's window: its name made from
/// the title, as on Android, and the title kept by skiff.
fn newSession(column: HWND, title: []const u8) void {
    if (title.len == 0) return;
    lock();
    const taken: []const Session = if (shared.parsed) |p| p.value.sessions else &.{};
    var name_buf: [128]u8 = undefined;
    const name = sessionName(title, taken, &name_buf);
    @memcpy(shared.pending_open[0..name.len], name);
    shared.pending_len = name.len;
    const title_len = @min(title.len, shared.pending_title.len);
    @memcpy(shared.pending_title[0..title_len], title[0..title_len]);
    shared.pending_title_len = title_len;
    shared.pending_new = true;
    unlock();
    const parent = sys.GetParent(column) orelse return;
    _ = sys.PostMessageW(parent, c.WM_TERMARCHY_SKIFF_OPEN, 0, 0);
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
    var point: win32.POINT = .{ .x = scaled(column, start_pad_96), .y = scaled(column, top_pad_96 + line_height_96) };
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
        c.WM_TIMER => {
            if (wParam == spinner_timer) _ = sys.InvalidateRect(hwnd, null, 0);
            return 0;
        },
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
        c.WM_CTLCOLOREDIT => {
            const hdc: win32.HDC = @ptrFromInt(wParam);
            _ = sys.SetTextColor(hdc, text_color);
            _ = sys.SetBkColor(hdc, focused_row_color);
            if (edit_brush == null) edit_brush = sys.CreateSolidBrush(focused_row_color);
            return @bitCast(@intFromPtr(edit_brush));
        },
        c.WM_TERMARCHY_SKIFF_EDIT_END => {
            endNewSession();
            return 0;
        },
        c.WM_DESTROY => {
            if (new_edit_column == hwnd) endNewSession();
            _ = sys.KillTimer(hwnd, spinner_timer);
            forgetColumn(hwnd);
            return 0;
        },
        else => return sys.DefWindowProcW(hwnd, msg, wParam, lParam),
    }
}

/// Opens, in a new tab of `host`, the session its column asked for: `skiff open <name>` in the
/// login shell (`remoteCommand`), and for a new session `skiff forget` and `skiff rename` first,
/// as the Android Termarchy does, in a terminal channel of the server's one connection; as an
/// SSH profile (no shell integration, home as its directory).
pub fn openPending(host: *Host) void {
    var name_buf: [128]u8 = undefined;
    var title_buf: [256]u8 = undefined;
    lock();
    const len = shared.pending_len;
    @memcpy(name_buf[0..len], shared.pending_open[0..len]);
    const title_len = shared.pending_title_len;
    @memcpy(title_buf[0..title_len], shared.pending_title[0..title_len]);
    const is_new = shared.pending_new;
    shared.pending_len = 0;
    shared.pending_title_len = 0;
    shared.pending_new = false;
    const current = shared.server;
    unlock();
    if (len == 0 or current.len == 0) return;
    const name = name_buf[0..len];
    const title = title_buf[0..title_len];

    const alloc = std.heap.page_allocator;
    // A session already in a tab whose program still runs goes to the front instead of opening twice.
    const key = std.fmt.allocPrintSentinel(alloc, "skiff:{s}:{s}", .{ current.get(), name }, 0) catch return;
    defer alloc.free(key);
    for (host.app.registry.windows.items) |surface| {
        const existing = surface.launch_profile_key orelse continue;
        if (!std.mem.eql(u8, existing, key) or surface.programEnded()) continue;
        if (Host.findTabForSurface(surface) == null) continue;
        host.app.activateSurface(surface);
        return;
    }
    const quoted_name = shellQuote(alloc, name) catch return;
    defer alloc.free(quoted_name);
    const quoted_title = shellQuote(alloc, title) catch return;
    defer alloc.free(quoted_title);
    const script = if (is_new)
        std.fmt.allocPrint(alloc, "skiff forget {s}; skiff rename {s} {s}; exec skiff open {s}", .{ quoted_name, quoted_name, quoted_title, quoted_name }) catch return
    else
        std.fmt.allocPrint(alloc, "exec skiff open {s}", .{quoted_name}) catch return;
    defer alloc.free(script);
    const command = remoteCommand(alloc, script) catch return;
    defer alloc.free(command);
    // The tab's process relays its console to a pipe the app joins to a channel of the
    // server's one connection (attach.zig): `termarchy.com +attach <pipe>`.
    const connection = currentConnection() orelse return;
    const pipe = attach.serve(alloc, connection, command) catch |err| {
        log.warn("skiff session tab not served err={}", .{err});
        return;
    };
    defer alloc.free(pipe);
    const dir = std.process.executableDirPathAlloc(global.io(), alloc) catch return;
    defer alloc.free(dir);
    const relay = std.fs.path.joinZ(alloc, &.{ dir, "termarchy.com" }) catch return;
    defer alloc.free(relay);
    const argv = [_][:0]const u8{ relay, "+attach", pipe };
    const profile: windows_shell.Profile = .{
        .kind = .ssh,
        .key = key,
        .label = if (is_new and title.len > 0) title else name,
        .command = .{ .direct = &argv },
    };
    const source = host.activeSurface() orelse return;
    const surface = host.app.createProfileSurface(.{ .surface = source.core() }, &profile, .tab) catch |err| {
        log.warn("skiff session did not open err={}", .{err});
        return;
    };
    host.app.activateSurface(surface);
}
