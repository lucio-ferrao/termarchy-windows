//! Termarchy: the server's browser tabs, each in a window of its own.
//!
//! The way to the server's Chromium DevTools port is the server's `LocalForward` in the SSH
//! config, for example `LocalForward 127.0.0.1:19222 127.0.0.1:9222` under its `Host`: a worker
//! keeps `ssh -N <server>` running for it and reads the tabs every 3 s (`/json/list`) at the
//! forward's local end; the skiff column shows them under "Browser". A server with no
//! `LocalForward` has no browser tabs. A click opens the tab in a window that shows its
//! screencast and sends it the mouse, the wheel and the keyboard, as the Android Termarchy's
//! browser windows do. Ctrl+V types this PC's clipboard into the page.

const std = @import("std");
const wuffs = @import("wuffs");
const win32 = @import("../win32.zig");
const c = @import("consts.zig");
const cdp = @import("cdp.zig");
const gdi = @import("gdi.zig");
const global = @import("../../global.zig");
const skiff = @import("skiff.zig");
const sys = @import("sys.zig");
const thread_role = @import("../../sync/thread_role.zig");
const windows_ext = @import("../../os/windows_ext.zig");

const HWND = win32.HWND;
const LPARAM = win32.LPARAM;
const LRESULT = win32.LRESULT;
const PAINTSTRUCT = win32.PAINTSTRUCT;
const RECT = win32.RECT;
const WNDCLASSEXW = win32.WNDCLASSEXW;
const WPARAM = win32.WPARAM;
const HANDLE = std.os.windows.HANDLE;

const log = std.log.scoped(.termarchy_browser);

const background: u32 = 0x00251818; // the column's #181825, as COLORREF
const text_color: u32 = 0x00b29993;

const WS_OVERLAPPEDWINDOW: u32 = 0x00CF0000;
const CS_DBLCLKS: u32 = 0x0008;
const HALFTONE: i32 = 4;
const SRCCOPY: u32 = 0x00CC0020;

const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32,
    biHeight: i32,
    biPlanes: u16 = 1,
    biBitCount: u16 = 32,
    biCompression: u32 = 0, // BI_RGB
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

extern "gdi32" fn StretchDIBits(hdc: win32.HDC, xDest: i32, yDest: i32, DestWidth: i32, DestHeight: i32, xSrc: i32, ySrc: i32, SrcWidth: i32, SrcHeight: i32, lpBits: ?*const anyopaque, lpbmi: *const BITMAPINFOHEADER, iUsage: u32, rop: u32) callconv(.winapi) i32;
extern "gdi32" fn SetStretchBltMode(hdc: win32.HDC, mode: i32) callconv(.winapi) i32;

fn io() std.Io {
    return global.io();
}

// ---------------------------------------------------------------------------------------------
// The tabs, from the tunnel.

/// A local end of the server's `LocalForward`s, as `ip:port` or `[ipv6]:port`.
const Endpoint = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    fn get(self: *const Endpoint) []const u8 {
        return self.buf[0..self.len];
    }
};

const Tabs = struct {
    mutex: std.Io.Mutex = .init,
    parsed: ?std.json.Parsed([]cdp.Page) = null,
    /// The tabs worth showing, pointing into `parsed`.
    shown: std.ArrayList(cdp.Page) = .empty,
    started: bool = false,
    /// The server's `LocalForward`s, local ends, as `ssh -G` gives them.
    forwards: [8]Endpoint = @splat(.{}),
    forward_count: usize = 0,
    /// The forward the browser answered on last; the views connect to it.
    answering: Endpoint = .{},
    /// The running tunnel, to end it when the server changes.
    process: ?HANDLE = null,
    /// The views open now, for their titles.
    views: [16]?*View = @splat(null),
};

var tabs: Tabs = .{};

/// Starts the tunnel to the server's browser and the reading of its tabs, once.
pub fn start() void {
    tabs.mutex.lockUncancelable(io());
    const started = tabs.started;
    tabs.started = true;
    tabs.mutex.unlock(io());
    if (started) return;
    const tunnel = std.Thread.spawn(.{}, tunnelMain, .{}) catch |err| {
        log.warn("browser tunnel did not start err={}", .{err});
        return;
    };
    tunnel.detach();
    const poller = std.Thread.spawn(.{}, pollMain, .{}) catch |err| {
        log.warn("browser tab list did not start err={}", .{err});
        return;
    };
    poller.detach();
}

/// Locks the tabs for reading; `unlockTabs` after. Never take the skiff column's lock inside.
pub fn lockTabs() []const cdp.Page {
    tabs.mutex.lockUncancelable(io());
    return tabs.shown.items;
}

pub fn unlockTabs() void {
    tabs.mutex.unlock(io());
}

/// The server changed (UI thread): the tunnel ends, the tabs go, and so do their windows.
pub fn serverChanged() void {
    var windows: [16]?HWND = @splat(null);
    tabs.mutex.lockUncancelable(io());
    if (tabs.process) |process| _ = sys.TerminateProcess(process, 1);
    tabs.forward_count = 0;
    tabs.answering.len = 0;
    for (tabs.views, 0..) |maybe, index| {
        if (maybe) |view| windows[index] = view.hwnd;
    }
    tabs.mutex.unlock(io());
    _ = keep(null);
    for (windows) |maybe| {
        if (maybe) |hwnd| _ = sys.DestroyWindow(hwnd);
    }
}

/// Keeps a tunnel to the server for as long as it has a `LocalForward`: `ssh -N <server>`,
/// which opens the forwards its SSH config gives it. A forward that already answers (as
/// another Termarchy's tunnel would) needs none. After a tunnel that brought no tabs, the next
/// try waits twice as long, up to 5 minutes, since each may ask for a key's approval.
fn tunnelMain() void {
    const role_scope = thread_role.enter(.{ .worker = "browser-tunnel" });
    defer role_scope.exit();
    const alloc = std.heap.page_allocator;
    var delay: u32 = 10;
    while (true) {
        const now = skiff.currentServer();
        if (now.server.len == 0) {
            skiff.waitUnlessChanged(now.generation, 3600);
            continue;
        }
        const count = discoverForwards(alloc, now.server.get(), now.generation);
        if (count == 0) {
            skiff.waitUnlessChanged(now.generation, 60);
            continue;
        }
        if (anyForwardAnswers(alloc)) {
            skiff.waitUnlessChanged(now.generation, 10);
            continue;
        }
        const had_tabs = runTunnel(alloc, now.server.get(), now.generation);
        delay = if (had_tabs) 10 else @min(delay * 2, 300);
        skiff.waitUnlessChanged(now.generation, delay);
    }
}

/// Reads the server's `LocalForward`s with `ssh -G` (no connection), keeps their local ends,
/// and returns how many there are.
fn discoverForwards(alloc: std.mem.Allocator, server: []const u8, generation: u32) usize {
    const ssh = skiff.sshExecutable(alloc) catch return 0;
    defer alloc.free(ssh);
    var child = windows_ext.spawnChildHoldingInheritLock(io(), .{
        .argv = &.{ ssh, "-G", server },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch return 0;
    var found: [8]Endpoint = @splat(.{});
    var count: usize = 0;
    read: {
        const stdout = child.stdout orelse break :read;
        var buffer: [16 * 1024]u8 = undefined;
        var reader = stdout.readerStreaming(io(), &buffer);
        const output = reader.interface.allocRemaining(alloc, .limited(1 << 20)) catch break :read;
        defer alloc.free(output);
        var it = std.mem.splitScalar(u8, output, '\n');
        while (it.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \r\t");
            const prefix = "localforward ";
            if (!std.ascii.startsWithIgnoreCase(line, prefix)) continue;
            const spec = line[prefix.len..];
            const listen = spec[0 .. std.mem.indexOfScalar(u8, spec, ' ') orelse spec.len];
            if (count == found.len) break;
            if (cdp.forwardEndpoint(listen, &found[count].buf)) |text| {
                found[count].len = text.len;
                count += 1;
            }
        }
    }
    _ = child.wait(io()) catch {};
    // The skiff lock is never taken inside the tabs' (the column's painting takes them the
    // other way round).
    if (skiff.serverChanged(generation)) return 0;
    tabs.mutex.lockUncancelable(io());
    defer tabs.mutex.unlock(io());
    tabs.forwards = found;
    tabs.forward_count = count;
    return count;
}

fn forwardsNow() struct { list: [8]Endpoint, count: usize } {
    tabs.mutex.lockUncancelable(io());
    defer tabs.mutex.unlock(io());
    return .{ .list = tabs.forwards, .count = tabs.forward_count };
}

fn anyForwardAnswers(alloc: std.mem.Allocator) bool {
    const now = forwardsNow();
    for (now.list[0..now.count]) |endpoint| {
        const parsed = cdp.listTargets(alloc, io(), endpoint.get()) catch continue;
        parsed.deinit();
        return true;
    }
    return false;
}

/// Runs `ssh -N <server>` until it ends; whether the browser answered meanwhile.
fn runTunnel(alloc: std.mem.Allocator, server: []const u8, generation: u32) bool {
    const ssh = skiff.sshExecutable(alloc) catch return false;
    defer alloc.free(ssh);
    var child = windows_ext.spawnChildHoldingInheritLock(io(), .{
        .argv = &.{ ssh, "-N", "-T", "-o", "BatchMode=yes", "-o", "ExitOnForwardFailure=yes", "-o", "ServerAliveInterval=30", server },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .create_no_window = true,
    }) catch |err| {
        log.warn("browser tunnel ssh did not start err={}", .{err});
        return false;
    };
    const changed = skiff.serverChanged(generation);
    tabs.mutex.lockUncancelable(io());
    if (changed) _ = sys.TerminateProcess(child.id.?, 1) else tabs.process = child.id;
    tabs.answering.len = 0;
    tabs.mutex.unlock(io());
    _ = child.wait(io()) catch {};
    tabs.mutex.lockUncancelable(io());
    defer tabs.mutex.unlock(io());
    tabs.process = null;
    return tabs.answering.len > 0;
}

/// Reads the tabs every 3 s from the first forward that answers; on a change, keeps them,
/// retitles the open views and repaints the columns.
fn pollMain() void {
    const role_scope = thread_role.enter(.{ .worker = "browser-tabs" });
    defer role_scope.exit();
    const alloc = std.heap.page_allocator;
    while (true) {
        const now = forwardsNow();
        var parsed: ?std.json.Parsed([]cdp.Page) = null;
        for (now.list[0..now.count]) |endpoint| {
            parsed = cdp.listTargets(alloc, io(), endpoint.get()) catch continue;
            tabs.mutex.lockUncancelable(io());
            tabs.answering = endpoint;
            tabs.mutex.unlock(io());
            break;
        }
        if (keep(parsed)) skiff.repaintColumns();
        std.Io.sleep(io(), .fromSeconds(3), .awake) catch {};
    }
}

/// The endpoint the views connect to: the forward the browser answered on last.
fn answeringEndpoint() Endpoint {
    tabs.mutex.lockUncancelable(io());
    defer tabs.mutex.unlock(io());
    return tabs.answering;
}

/// Keeps a new list (null: none, no tunnel); whether what is shown changed.
fn keep(parsed: ?std.json.Parsed([]cdp.Page)) bool {
    var fresh: std.ArrayList(cdp.Page) = .empty;
    if (parsed) |p| for (p.value) |page| {
        if (cdp.isTab(page)) fresh.append(std.heap.page_allocator, page) catch {};
    };
    tabs.mutex.lockUncancelable(io());
    defer tabs.mutex.unlock(io());
    var changed = fresh.items.len != tabs.shown.items.len;
    if (!changed) for (fresh.items, tabs.shown.items) |a, b| {
        if (!std.mem.eql(u8, a.id, b.id) or !std.mem.eql(u8, a.title, b.title)) changed = true;
    };
    if (!changed) {
        fresh.deinit(std.heap.page_allocator);
        if (parsed) |p| p.deinit();
        return false;
    }
    tabs.shown.deinit(std.heap.page_allocator);
    if (tabs.parsed) |old| old.deinit();
    tabs.parsed = parsed;
    tabs.shown = fresh;
    for (tabs.views) |maybe| {
        const view = maybe orelse continue;
        for (fresh.items) |page| {
            if (std.mem.eql(u8, page.id, view.id())) view.setTitle(page.title);
        }
    }
    return true;
}

// ---------------------------------------------------------------------------------------------
// A tab's window.

const Frame = struct {
    /// Top-down BGRX rows, `width * 4` bytes each.
    pixels: []u8,
    width: u32,
    height: u32,
    /// The page's viewport in CSS pixels, to map the mouse.
    device_width: f64,
    device_height: f64,
};

const View = struct {
    hwnd: ?HWND = null,
    id_buf: [64]u8 = undefined,
    id_len: usize = 0,
    /// Owned by the UI thread and the worker, freed by the last of them.
    refs: std.atomic.Value(u32) = .init(2),
    closing: std.atomic.Value(bool) = .init(false),

    /// Guards `socket`, `frame` and `title`.
    mutex: std.Io.Mutex = .init,
    socket: ?*cdp.Socket = null,
    frame: ?Frame = null,
    title_buf: [256]u8 = undefined,
    title_len: usize = 0,

    // The UI thread's own.
    fit: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
    device_width: f64 = 0,
    device_height: f64 = 0,
    buttons: u8 = 0,
    click_count: u8 = 1,
    last_x: i32 = -1,
    last_y: i32 = -1,
    high_surrogate: u16 = 0,

    fn id(self: *const View) []const u8 {
        return self.id_buf[0..self.id_len];
    }

    fn lock(self: *View) void {
        self.mutex.lockUncancelable(io());
    }

    fn unlock(self: *View) void {
        self.mutex.unlock(io());
    }

    /// Takes the page's title (any thread) and has the window show it.
    fn setTitle(self: *View, title: []const u8) void {
        self.lock();
        const len = @min(title.len, self.title_buf.len);
        @memcpy(self.title_buf[0..len], title[0..len]);
        self.title_len = len;
        const hwnd = self.hwnd;
        self.unlock();
        if (hwnd) |h| _ = sys.PostMessageW(h, c.WM_TERMARCHY_BROWSER_TITLE, 0, 0);
    }

    fn release(self: *View) void {
        if (self.refs.fetchSub(1, .acq_rel) != 1) return;
        if (self.frame) |f| std.heap.page_allocator.free(f.pixels);
        std.heap.page_allocator.destroy(self);
    }

    /// Calls `method` on the page, if connected; from the UI thread.
    fn call(self: *View, method: []const u8, params: ?[]const u8) void {
        self.lock();
        defer self.unlock();
        const socket = self.socket orelse return;
        _ = socket.call(method, params) catch {};
    }
};

var class_registered = false;
const class_name = std.unicode.utf8ToUtf16LeStringLiteral("termarchy.browser");

/// Opens the tab in its window, or brings its window to the front if it has one. UI thread.
pub fn open(page: cdp.Page) void {
    tabs.mutex.lockUncancelable(io());
    var existing: ?HWND = null;
    var slot: ?usize = null;
    for (tabs.views, 0..) |maybe, index| {
        if (maybe) |view| {
            if (std.mem.eql(u8, view.id(), page.id)) existing = view.hwnd;
        } else if (slot == null) slot = index;
    }
    tabs.mutex.unlock(io());
    if (existing) |hwnd| {
        if (sys.IsIconic(hwnd) != 0) _ = sys.ShowWindow(hwnd, c.SW_RESTORE);
        _ = sys.SetForegroundWindow(hwnd);
        return;
    }
    const at = slot orelse return;
    if (page.id.len > 64) return;

    const view = std.heap.page_allocator.create(View) catch return;
    view.* = .{};
    @memcpy(view.id_buf[0..page.id.len], page.id);
    view.id_len = page.id.len;
    const title_len = @min(page.title.len, view.title_buf.len);
    @memcpy(view.title_buf[0..title_len], page.title[0..title_len]);
    view.title_len = title_len;

    const hinstance = sys.GetModuleHandleW(null);
    if (!class_registered) {
        var wc: WNDCLASSEXW = .{
            .cbSize = @sizeOf(WNDCLASSEXW),
            .style = CS_DBLCLKS,
            .lpfnWndProc = &viewProc,
            .cbClsExtra = 0,
            .cbWndExtra = 0,
            .hInstance = hinstance,
            .hIcon = win32.loadAppIcon(hinstance, false),
            .hCursor = sys.LoadCursorW(null, c.IDC_ARROW),
            .hbrBackground = null,
            .lpszMenuName = null,
            .lpszClassName = class_name,
            .hIconSm = win32.loadAppIcon(hinstance, true),
        };
        if (sys.RegisterClassExW(&wc) == 0) {
            std.heap.page_allocator.destroy(view);
            return;
        }
        class_registered = true;
    }
    var title_w: [257:0]u16 = undefined;
    const title_wlen = std.unicode.utf8ToUtf16Le(title_w[0 .. title_w.len - 1], view.title_buf[0..view.title_len]) catch 0;
    title_w[title_wlen] = 0;
    const hwnd = sys.CreateWindowExW(0, class_name, &title_w, WS_OVERLAPPEDWINDOW, c.CW_USEDEFAULT, c.CW_USEDEFAULT, 1280, 860, null, null, hinstance, view) orelse {
        std.heap.page_allocator.destroy(view);
        return;
    };
    view.hwnd = hwnd;
    tabs.mutex.lockUncancelable(io());
    tabs.views[at] = view;
    tabs.mutex.unlock(io());

    const worker = std.Thread.spawn(.{}, viewMain, .{view}) catch {
        _ = sys.DestroyWindow(hwnd);
        return;
    };
    worker.detach();
    _ = sys.ShowWindow(hwnd, c.SW_SHOW);
    _ = sys.SetForegroundWindow(hwnd);
}

/// Follows the page until its window closes, connecting again 2 s after a connection ends.
fn viewMain(view: *View) void {
    const role_scope = thread_role.enter(.{ .worker = "browser-view" });
    defer role_scope.exit();
    defer view.release();
    const alloc = std.heap.page_allocator;
    var path_buf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/devtools/page/{s}", .{view.id()}) catch return;
    while (!view.closing.load(.acquire)) {
        follow(view, alloc, path) catch |err| log.info("browser view connection ended err={}", .{err});
        if (view.closing.load(.acquire)) break;
        std.Io.sleep(io(), .fromSeconds(2), .awake) catch {};
    }
}

fn follow(view: *View, alloc: std.mem.Allocator, path: []const u8) !void {
    const endpoint = answeringEndpoint();
    if (endpoint.len == 0) return error.NoBrowser;
    const socket = try cdp.Socket.open(alloc, io(), endpoint.get(), path);
    view.lock();
    if (view.closing.load(.acquire)) {
        view.unlock();
        socket.deinit();
        return;
    }
    view.socket = socket;
    view.unlock();
    defer {
        view.lock();
        view.socket = null;
        view.unlock();
        socket.deinit();
    }

    _ = try socket.call("Page.enable", null);
    // A tab behind others is not painted: it comes to the front of the browser's window.
    _ = try socket.call("Page.bringToFront", null);
    try startScreencast(view, socket);
    while (true) {
        const message = try socket.receive();
        const method = cdp.eventMethod(message) orelse continue;
        if (!std.mem.eql(u8, method, "Page.screencastFrame")) continue;
        const parsed = cdp.parseFrame(alloc, message) catch continue;
        defer parsed.deinit();
        var ack_buf: [48]u8 = undefined;
        const ack = std.fmt.bufPrint(&ack_buf, "{{\"sessionId\":{d}}}", .{parsed.value.sessionId}) catch continue;
        defer _ = socket.call("Page.screencastFrameAck", ack) catch {};
        showFrame(view, alloc, parsed.value) catch |err| log.warn("browser frame not shown err={}", .{err});
    }
}

/// Asks for frames as large as the window (the browser scales the page down to them).
fn startScreencast(view: *View, socket: *cdp.Socket) !void {
    var client: RECT = .{ .left = 0, .top = 0, .right = 1280, .bottom = 800 };
    if (view.hwnd) |hwnd| _ = sys.GetClientRect(hwnd, &client);
    var buf: [128]u8 = undefined;
    const params = try std.fmt.bufPrint(&buf, "{{\"format\":\"jpeg\",\"quality\":80,\"maxWidth\":{d},\"maxHeight\":{d}}}", .{ @max(client.right, 64), @max(client.bottom, 64) });
    _ = try socket.call("Page.startScreencast", params);
}

fn showFrame(view: *View, alloc: std.mem.Allocator, frame: cdp.Frame) !void {
    const decoder = std.base64.standard.Decoder;
    const jpeg = try alloc.alloc(u8, try decoder.calcSizeForSlice(frame.data));
    defer alloc.free(jpeg);
    try decoder.decode(jpeg, frame.data);
    const image = try wuffs.jpeg.decode(alloc, jpeg);
    // RGBA to the BGRX a DIB wants.
    var i: usize = 0;
    while (i + 3 < image.data.len) : (i += 4) std.mem.swap(u8, &image.data[i], &image.data[i + 2]);
    view.lock();
    const old = view.frame;
    view.frame = .{
        .pixels = image.data,
        .width = image.width,
        .height = image.height,
        .device_width = if (frame.metadata.deviceWidth > 0) frame.metadata.deviceWidth else @floatFromInt(image.width),
        .device_height = if (frame.metadata.deviceHeight > 0) frame.metadata.deviceHeight else @floatFromInt(image.height),
    };
    const hwnd = view.hwnd;
    view.unlock();
    if (old) |f| alloc.free(f.pixels);
    if (hwnd) |h| _ = sys.InvalidateRect(h, null, 0);
}

fn paint(view: *View, hwnd: HWND) void {
    var ps: PAINTSTRUCT = undefined;
    const hdc = sys.BeginPaint(hwnd, &ps) orelse return;
    defer _ = sys.EndPaint(hwnd, &ps);
    var client: RECT = undefined;
    _ = sys.GetClientRect(hwnd, &client);
    view.lock();
    defer view.unlock();
    const frame = view.frame orelse {
        gdi.fillSolidRect(hdc, client, background);
        _ = sys.SetBkMode(hdc, c.TRANSPARENT);
        _ = sys.SetTextColor(hdc, text_color);
        var rect = client;
        const text: [:0]const u16 = if (view.socket == null) std.unicode.utf8ToUtf16LeStringLiteral("Connecting to the browser…") else std.unicode.utf8ToUtf16LeStringLiteral("Waiting for the page to paint…");
        gdi.drawTextWz(hdc, text, &rect, c.DT_SINGLELINE | c.DT_VCENTER | c.DT_CENTER | c.DT_NOPREFIX);
        return;
    };
    // The frame as large as fits, centred, its proportions kept.
    const cw: f64 = @floatFromInt(@max(client.right, 1));
    const ch: f64 = @floatFromInt(@max(client.bottom, 1));
    const fw: f64 = @floatFromInt(frame.width);
    const fh: f64 = @floatFromInt(frame.height);
    const scale = @min(cw / fw, ch / fh);
    const w: i32 = @intFromFloat(@round(fw * scale));
    const h: i32 = @intFromFloat(@round(fh * scale));
    const left = @divTrunc(client.right - w, 2);
    const top = @divTrunc(client.bottom - h, 2);
    view.fit = .{ .left = left, .top = top, .right = left + w, .bottom = top + h };
    view.device_width = frame.device_width;
    view.device_height = frame.device_height;
    if (top > 0) {
        gdi.fillSolidRect(hdc, .{ .left = 0, .top = 0, .right = client.right, .bottom = top }, background);
        gdi.fillSolidRect(hdc, .{ .left = 0, .top = top + h, .right = client.right, .bottom = client.bottom }, background);
    }
    if (left > 0) {
        gdi.fillSolidRect(hdc, .{ .left = 0, .top = top, .right = left, .bottom = top + h }, background);
        gdi.fillSolidRect(hdc, .{ .left = left + w, .top = top, .right = client.right, .bottom = top + h }, background);
    }
    const info: BITMAPINFOHEADER = .{ .biWidth = @intCast(frame.width), .biHeight = -@as(i32, @intCast(frame.height)) };
    _ = SetStretchBltMode(hdc, HALFTONE);
    _ = StretchDIBits(hdc, left, top, w, h, 0, 0, @intCast(frame.width), @intCast(frame.height), frame.pixels.ptr, &info, 0, SRCCOPY);
}

// ---------------------------------------------------------------------------------------------
// Input.

fn modifiers() u8 {
    var bits: u8 = 0;
    if (sys.GetKeyState(c.VK_MENU) < 0) bits |= 1;
    if (sys.GetKeyState(c.VK_CONTROL) < 0) bits |= 2;
    if (sys.GetKeyState(c.VK_SHIFT) < 0) bits |= 8;
    return bits;
}

/// Where a point of the window is in the page, in its CSS pixels; null outside the frame.
fn pagePoint(view: *const View, x: i32, y: i32) ?[2]f64 {
    const w = view.fit.right - view.fit.left;
    const h = view.fit.bottom - view.fit.top;
    if (w <= 0 or h <= 0) return null;
    const fx = std.math.clamp(@as(f64, @floatFromInt(x - view.fit.left)) / @as(f64, @floatFromInt(w)), 0, 1);
    const fy = std.math.clamp(@as(f64, @floatFromInt(y - view.fit.top)) / @as(f64, @floatFromInt(h)), 0, 1);
    return .{ fx * view.device_width, fy * view.device_height };
}

const Button = enum { none, left, middle, right };

fn buttonBit(button: Button) u8 {
    return switch (button) {
        .none => 0,
        .left => 1,
        .right => 2,
        .middle => 4,
    };
}

fn mouse(view: *View, kind: []const u8, button: Button, x: i32, y: i32, extra: []const u8) void {
    const point = pagePoint(view, x, y) orelse return;
    var buf: [256]u8 = undefined;
    const params = std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"x\":{d:.1},\"y\":{d:.1},\"button\":\"{s}\",\"buttons\":{d},\"clickCount\":{d},\"modifiers\":{d}{s}}}", .{
        kind, point[0], point[1], @tagName(button), view.buttons, view.click_count, modifiers(), extra,
    }) catch return;
    view.call("Input.dispatchMouseEvent", params);
}

fn lparamPoint(lParam: LPARAM) [2]i32 {
    const bits: usize = @bitCast(lParam);
    return .{
        @as(i16, @bitCast(@as(u16, @truncate(bits)))),
        @as(i16, @bitCast(@as(u16, @truncate(bits >> 16)))),
    };
}

fn press(view: *View, hwnd: HWND, button: Button, lParam: LPARAM, count: u8) void {
    const p = lparamPoint(lParam);
    if (view.buttons == 0) _ = sys.SetCapture(hwnd);
    view.buttons |= buttonBit(button);
    view.click_count = count;
    mouse(view, "mousePressed", button, p[0], p[1], "");
}

fn releaseButton(view: *View, button: Button, lParam: LPARAM) void {
    const p = lparamPoint(lParam);
    view.buttons &= ~buttonBit(button);
    if (view.buttons == 0) _ = sys.ReleaseCapture();
    mouse(view, "mouseReleased", button, p[0], p[1], "");
}

/// A key the page needs as a key, not as text: its DOM name and Windows code.
const NamedKey = struct { vk: u32, name: []const u8, text: []const u8 = "" };
const named_keys = [_]NamedKey{
    .{ .vk = 0x08, .name = "Backspace" },
    .{ .vk = 0x09, .name = "Tab" },
    .{ .vk = 0x0D, .name = "Enter", .text = "\\r" },
    .{ .vk = 0x1B, .name = "Escape" },
    .{ .vk = 0x21, .name = "PageUp" },
    .{ .vk = 0x22, .name = "PageDown" },
    .{ .vk = 0x23, .name = "End" },
    .{ .vk = 0x24, .name = "Home" },
    .{ .vk = 0x25, .name = "ArrowLeft" },
    .{ .vk = 0x26, .name = "ArrowUp" },
    .{ .vk = 0x27, .name = "ArrowRight" },
    .{ .vk = 0x28, .name = "ArrowDown" },
    .{ .vk = 0x2E, .name = "Delete" },
    .{ .vk = 0x74, .name = "F5" },
};

fn key(view: *View, kind: []const u8, name: []const u8, code: []const u8, vk: u32, text: []const u8) void {
    var buf: [256]u8 = undefined;
    const params = std.fmt.bufPrint(&buf, "{{\"type\":\"{s}\",\"key\":\"{s}\",\"code\":\"{s}\",\"windowsVirtualKeyCode\":{d},\"modifiers\":{d}{s}{s}{s}}}", .{
        kind,                                 name, code, vk, modifiers(),
        if (text.len > 0) ",\"text\":\"" else "", text, if (text.len > 0) "\"" else "",
    }) catch return;
    view.call("Input.dispatchKeyEvent", params);
}

/// A key down: named keys and Ctrl+letter go to the page as keys (Ctrl+V types this PC's
/// clipboard); whether it was taken, else it becomes text (WM_CHAR).
fn keyDown(view: *View, hwnd: HWND, vk: u32) bool {
    for (named_keys) |named| {
        if (named.vk == vk) {
            key(view, "keyDown", named.name, named.name, vk, named.text);
            return true;
        }
    }
    const ctrl = sys.GetKeyState(c.VK_CONTROL) < 0;
    const alt = sys.GetKeyState(c.VK_MENU) < 0;
    if (ctrl and !alt and vk >= 'A' and vk <= 'Z') {
        if (vk == 'V') {
            pasteClipboard(view, hwnd);
            return true;
        }
        const lower = [1]u8{@intCast(vk - 'A' + 'a')};
        var code_buf: [4]u8 = .{ 'K', 'e', 'y', @intCast(vk) };
        key(view, "keyDown", &lower, &code_buf, vk, "");
        return true;
    }
    return false;
}

fn keyUp(view: *View, vk: u32) void {
    for (named_keys) |named| {
        if (named.vk == vk) return key(view, "keyUp", named.name, named.name, vk, "");
    }
    if (vk >= 'A' and vk <= 'Z' and sys.GetKeyState(c.VK_CONTROL) < 0) {
        const lower = [1]u8{@intCast(vk - 'A' + 'a')};
        var code_buf: [4]u8 = .{ 'K', 'e', 'y', @intCast(vk) };
        key(view, "keyUp", &lower, &code_buf, vk, "");
    }
}

fn insertText(view: *View, text: []const u8) void {
    const params = std.fmt.allocPrint(std.heap.page_allocator, "{{\"text\":{f}}}", .{cdp.jsonString(text)}) catch return;
    defer std.heap.page_allocator.free(params);
    view.call("Input.insertText", params);
}

/// A typed character (UTF-16 unit) as text in the page; control characters are keys' business.
fn typed(view: *View, unit: u16) void {
    if (unit < 0x20 or unit == 0x7f) return;
    if (std.unicode.utf16IsHighSurrogate(unit)) {
        view.high_surrogate = unit;
        return;
    }
    var units: [2]u16 = undefined;
    var len: usize = 0;
    if (std.unicode.utf16IsLowSurrogate(unit)) {
        if (view.high_surrogate == 0) return;
        units[0] = view.high_surrogate;
        units[1] = unit;
        len = 2;
    } else {
        units[0] = unit;
        len = 1;
    }
    view.high_surrogate = 0;
    var utf8: [8]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&utf8, units[0..len]) catch return;
    insertText(view, utf8[0..n]);
}

fn pasteClipboard(view: *View, hwnd: HWND) void {
    if (sys.OpenClipboard(hwnd) == 0) return;
    defer _ = sys.CloseClipboard();
    if (sys.IsClipboardFormatAvailable(c.CF_UNICODETEXT) == 0) return;
    const handle = sys.GetClipboardData(c.CF_UNICODETEXT) orelse return;
    const locked = sys.GlobalLock(handle) orelse return;
    defer _ = sys.GlobalUnlock(handle);
    const count = sys.GlobalSize(handle) / 2;
    const units: [*]const u16 = @ptrCast(@alignCast(locked));
    const block = units[0..count];
    const wide = block[0 .. std.mem.indexOfScalar(u16, block, 0) orelse block.len];
    const alloc = std.heap.page_allocator;
    const text = std.unicode.utf16LeToUtf8Alloc(alloc, wide) catch return;
    defer alloc.free(text);
    // CRLF to LF, as a page's text fields expect.
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    for (text, 0..) |byte, i| {
        if (byte == '\r' and i + 1 < text.len and text[i + 1] == '\n') continue;
        out.append(alloc, byte) catch return;
    }
    insertText(view, out.items);
}

fn viewOf(hwnd: HWND) ?*View {
    const raw = sys.GetWindowLongPtrW(hwnd, c.GWLP_USERDATA);
    if (raw == 0) return null;
    return @ptrFromInt(@as(usize, @bitCast(raw)));
}

fn viewProc(hwnd: HWND, msg: u32, wParam: WPARAM, lParam: LPARAM) callconv(.winapi) LRESULT {
    if (msg == c.WM_NCCREATE) {
        const create: *const sys.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lParam)));
        _ = sys.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, @bitCast(@intFromPtr(create.lpCreateParams)));
        return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
    }
    const view = viewOf(hwnd) orelse return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
    switch (msg) {
        c.WM_PAINT => {
            paint(view, hwnd);
            return 0;
        },
        c.WM_ERASEBKGND => return 1,
        c.WM_SIZE => {
            view.lock();
            const socket = view.socket;
            if (socket) |s| {
                _ = s.call("Page.stopScreencast", null) catch {};
                startScreencast(view, s) catch {};
            }
            view.unlock();
            _ = sys.InvalidateRect(hwnd, null, 0);
            return 0;
        },
        c.WM_LBUTTONDOWN => press(view, hwnd, .left, lParam, 1),
        c.WM_LBUTTONDBLCLK => press(view, hwnd, .left, lParam, 2),
        c.WM_RBUTTONDOWN => press(view, hwnd, .right, lParam, 1),
        c.WM_MBUTTONDOWN => press(view, hwnd, .middle, lParam, 1),
        c.WM_LBUTTONUP => releaseButton(view, .left, lParam),
        c.WM_RBUTTONUP => releaseButton(view, .right, lParam),
        c.WM_MBUTTONUP => releaseButton(view, .middle, lParam),
        c.WM_MOUSEMOVE => {
            const p = lparamPoint(lParam);
            if (p[0] == view.last_x and p[1] == view.last_y) return 0;
            view.last_x = p[0];
            view.last_y = p[1];
            const held: Button = if (view.buttons & 1 != 0) .left else if (view.buttons & 2 != 0) .right else if (view.buttons & 4 != 0) .middle else .none;
            mouse(view, "mouseMoved", held, p[0], p[1], "");
        },
        c.WM_MOUSEWHEEL => {
            var point: win32.POINT = .{ .x = lparamPoint(lParam)[0], .y = lparamPoint(lParam)[1] };
            _ = sys.ScreenToClient(hwnd, &point);
            const delta: i16 = @bitCast(@as(u16, @truncate(wParam >> 16)));
            var extra: [48]u8 = undefined;
            const text = std.fmt.bufPrint(&extra, ",\"deltaX\":0,\"deltaY\":{d}", .{-@as(i32, delta)}) catch return 0;
            mouse(view, "mouseWheel", .none, point.x, point.y, text);
        },
        c.WM_KEYDOWN, c.WM_SYSKEYDOWN => {
            if (keyDown(view, hwnd, @intCast(wParam))) return 0;
            return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
        },
        c.WM_KEYUP, c.WM_SYSKEYUP => {
            keyUp(view, @intCast(wParam));
            return sys.DefWindowProcW(hwnd, msg, wParam, lParam);
        },
        c.WM_CHAR => {
            typed(view, @truncate(wParam));
            return 0;
        },
        c.WM_TERMARCHY_BROWSER_TITLE => {
            var title_w: [257:0]u16 = undefined;
            view.lock();
            const len = std.unicode.utf8ToUtf16Le(title_w[0 .. title_w.len - 1], view.title_buf[0..view.title_len]) catch 0;
            view.unlock();
            title_w[len] = 0;
            _ = sys.SetWindowTextW(hwnd, &title_w);
            return 0;
        },
        c.WM_DESTROY => {
            tabs.mutex.lockUncancelable(io());
            for (&tabs.views) |*slot| {
                if (slot.* == view) slot.* = null;
            }
            tabs.mutex.unlock(io());
            _ = sys.SetWindowLongPtrW(hwnd, c.GWLP_USERDATA, 0);
            view.closing.store(true, .release);
            view.lock();
            view.hwnd = null;
            if (view.socket) |s| s.shutdown();
            view.unlock();
            view.release();
            return 0;
        },
        else => return sys.DefWindowProcW(hwnd, msg, wParam, lParam),
    }
    return 0;
}
